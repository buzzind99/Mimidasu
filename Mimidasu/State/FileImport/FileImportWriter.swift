import Synchronization

/// The import run's archive writer: the off-main FIFO that lands sentences
/// into the store while the run decodes, mirroring the live writer's shape.
/// The first landed sentence creates the recording row from the run's
/// bound metadata; the persist-ack counter increments in the consumer turn
/// that lands each sentence, so the run's saved count is readable off-main
/// without a main-actor hop. A lost write latches the writer: the producer
/// observes the latch before its next enqueue and stops instead of decoding
/// into a refusing gate. No pane appends ever happen here — the record
/// first appears when the terminal state opens it from the store.
final class FileImportWriter: Sendable {
    /// One unit of work, processed in submission order. `drain` is the
    /// ordering barrier.
    private enum Command: Sendable {
        case append(sentences: [Sentence])
        case drain(CheckedContinuation<Void, Never>)
    }

    /// The run-scoped write facts: the row every write targets, whether the
    /// run still accepts writes, whether a write was lost, and how many
    /// sentences have durably landed.
    private struct State {
        var rowID: Int64?
        var metadata: SessionMetadata?
        var windowOpen = false
        var failed = false
        var persistedCount = 0
    }

    /// One consumer read of the write facts a queued append may write
    /// against: the failure latch, the row resolved so far, and the run's
    /// bound metadata.
    private struct WriterView: Equatable, Sendable {
        var failed: Bool
        var rowID: Int64?
        var metadata: SessionMetadata?
    }

    /// The one owner of `State`, shared by the producer and the detached
    /// consumer. A reference box because a mutex is noncopyable.
    private final class Status: Sendable {
        private let state = Mutex(State())

        /// The producer gate: accepted writes always land, even after the
        /// window closes; the consumer never checks the window.
        var acceptsWrites: Bool {
            state.withLock { current in current.windowOpen && !current.failed }
        }

        var isFailed: Bool {
            state.withLock { current in current.failed }
        }

        var persistedCount: Int {
            state.withLock { current in current.persistedCount }
        }

        var sessionID: Int64? {
            state.withLock { current in current.rowID }
        }

        func begin(metadata: SessionMetadata) {
            state.withLock { current in
                current = State(metadata: metadata, windowOpen: true)
            }
        }

        func closeWindow() {
            state.withLock { current in current.windowOpen = false }
        }

        /// The consumer's read of what one queued command may write.
        var writerView: WriterView {
            state.withLock { current in
                WriterView(failed: current.failed, rowID: current.rowID, metadata: current.metadata)
            }
        }

        /// Records one durable batch landing and adopts the row when this
        /// batch created it.
        func recordLanding(row resolved: Int64, count: Int) {
            state.withLock { current in
                current.persistedCount += count
                if current.rowID == nil {
                    current.rowID = resolved
                }
            }
        }

        func latchFailure() {
            state.withLock { current in current.failed = true }
        }
    }

    private let appendFn: @Sendable ([Sentence], Int64?, SessionMetadata) -> Int64?
    private let commands: AsyncStream<Command>.Continuation
    private let status = Status()
    /// Held so the consumer lives exactly as long as the writer: it ends
    /// when the command continuation above is released.
    private let consumer: Task<Void, Never>

    /// - Parameter appendFn: the durable landing, injectable so tests can
    ///   drive the failure latch without a faulting store. The default
    ///   writes through the real store.
    init(
        store: ArchiveStore,
        appendFn: (@Sendable ([Sentence], Int64?, SessionMetadata) -> Int64?)? = nil
    ) {
        self.appendFn = appendFn ?? { sentences, sessionID, metadata in
            Self.appendBatch(sentences, sessionID: sessionID, metadata: metadata, store: store)
        }
        let (stream, commands) = AsyncStream.makeStream(of: Command.self)
        self.commands = commands
        let status = status
        let appendFn = self.appendFn
        consumer = Task.detached(priority: .utility) {
            for await command in stream {
                switch command {
                case let .append(sentences):
                    Self.handleBatch(
                        sentences: sentences, appendFn: appendFn, status: status
                    )
                case let .drain(continuation):
                    continuation.resume()
                }
            }
        }
    }

    /// Opens the write window bound to this run's row metadata. Caller
    /// contract: a fresh writer per run, begun before the first append.
    func begin(metadata: SessionMetadata) {
        status.begin(metadata: metadata)
    }

    /// Queues one piece's sentences as a single batch append when the run
    /// accepts writes. The return is the acceptance, not the landing: a
    /// queued batch lands on the consumer's next command.
    @discardableResult
    func append(batch sentences: [Sentence]) -> Bool {
        guard status.acceptsWrites else { return false }
        commands.yield(.append(sentences: sentences))
        return true
    }

    /// Closes the window and awaits every append accepted before the
    /// close. After this returns the persist-ack counter is authoritative.
    func closeAndDrain() async {
        status.closeWindow()
        await withCheckedContinuation { continuation in
            commands.yield(.drain(continuation))
        }
    }

    /// Sentences durably saved so far, readable off-main.
    var persistedCount: Int {
        status.persistedCount
    }

    /// Whether a write was lost this run.
    var isFailed: Bool {
        status.isFailed
    }

    /// The recording row this run created, once its first append landed.
    var sessionID: Int64? {
        status.sessionID
    }

    private static func handleBatch(
        sentences: [Sentence],
        appendFn: @Sendable ([Sentence], Int64?, SessionMetadata) -> Int64?,
        status: Status
    ) {
        let current = status.writerView
        guard !current.failed, let metadata = current.metadata else { return }
        guard let resolved = appendFn(sentences, current.rowID, metadata) else {
            status.latchFailure()
            return
        }
        status.recordLanding(row: resolved, count: sentences.count)
    }

    /// The default batch landing: one store transaction for the whole
    /// batch, all-or-nothing including the lazily created row.
    private static func appendBatch(
        _ sentences: [Sentence], sessionID: Int64?, metadata: SessionMetadata,
        store: ArchiveStore
    ) -> Int64? {
        store.appendBatch(sentences: sentences, sessionID: sessionID, metadata: metadata)
    }
}
