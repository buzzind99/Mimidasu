import Synchronization

/// The live session's one archive writer: the ordered, off-main FIFO that
/// lands sentence appends, translation upserts, and the pause bookkeeping,
/// plus the session-scoped facts those writes are gated on — the recording
/// row id, the write window, and the first-loss latch.
///
/// The live path must never run SQLite on the main actor, but its writes have
/// to land in one exact order: the first sentence's append creates the
/// `recording` row, and the pause sync and translation upserts that follow
/// only have a row to write to because that append ran first. One
/// `AsyncStream` of commands consumed by a single detached task is the
/// simplest mechanism that guarantees it — `yield` is a non-blocking call
/// from the main actor, the consumer handles commands in submission order,
/// and no task is spawned per sentence. The `.drain` command carries a
/// continuation, so a caller can await "everything enqueued before this point
/// has landed" without a second synchronization primitive.
///
/// The module owns the recording row id, the write window, and the failure
/// latch in one `Mutex`-guarded value shared by the main-actor producers and
/// the detached consumer: the first successful append resolves the row, later
/// commands write against it, and the first lost write latches the session
/// and reports once. A latched session cannot keep writing into a row whose
/// earlier writes are gone. The failure callback is invoked on the main actor
/// from inside the command loop, which is what lets `drain()` promise that
/// the caller observes the latch (and the one warning it carries) before it
/// resumes.
///
/// The end-of-session ordering also lives here: `finish` closes the window
/// before its first drain, so everything the session accepted is already
/// queued ahead of the barrier while a straggler is refused; after the drain
/// it forgets the row, so a later command has nothing to write, and hands the
/// row to the caller's one finalize step. The projection refresh and the
/// toast policy stay with the composition — this module is the lane, never
/// the session lifecycle.
///
/// The live upsert writes straight through `ArchiveStore`: a `recording` row
/// is never listed in the archive window and is never the open summary, so
/// `ArchiveProjection` holds no cached copy of it to refresh. Archive-mode and
/// bulk-run writes keep going through `AppModel.writeBackTranslation`, whose
/// projection refresh is real.
final class LiveRecording: Sendable {
    /// What a finished session leaves the composition to do with the finalize
    /// step. `finish` always owns the close/drain/forget ordering; the caller
    /// owns the row's final write, its projection refresh, and every warning.
    enum Finish: Equatable {
        /// No recording row exists: an empty session (or a session whose only
        /// appends were refused) has nothing to finalize.
        case noRow
        /// The row was created and the caller's finalize step landed it.
        case finalized
        /// A write before the finalize was already lost, so the row is left
        /// for the launch sweep and the latch already reported the loss.
        case abandoned
        /// The caller's finalize write itself was lost. The latch is not set
        /// yet — the composition decides the copy and latches it.
        case finalizeLost
    }

    /// One unit of work, processed in submission order. `drain` is the
    /// ordering barrier.
    private enum Command: Sendable {
        case append(sentence: Sentence, metadata: SessionMetadata)
        case land(translation: SentenceTranslation, index: Int)
        case pause(pausedMS: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// The owner's main-actor observer, set once by `bind`. Main-actor
    /// isolated, so the consumer reaches it only inside its callback hop.
    @MainActor
    private final class HandlerBox {
        var writeFailed: (@MainActor @Sendable () -> Void)?
    }

    /// The session-scoped write facts: the row every write targets, whether
    /// the session still accepts writes, and whether a write was lost. One
    /// value, one owner — the module's whole state.
    private struct State {
        var recordingID: Int64?
        var windowOpen = false
        var failed = false
    }

    /// The one owner of `State`, shared by the main-actor producers, the
    /// detached consumer, and `finish`. A reference box because a `Mutex` is
    /// noncopyable: every side reaches the same lock instead of passing one
    /// around.
    private final class Status: Sendable {
        private let state = Mutex(State())

        var recordingID: Int64? {
            state.withLock { current in current.recordingID }
        }

        var isFailed: Bool {
            state.withLock { current in current.failed }
        }

        /// The producer gate. The consumer never checks the window: a command
        /// accepted while the window was open must still land after the close
        /// (that is exactly what `finish`'s drain promises).
        var acceptsWrites: Bool {
            state.withLock { current in current.windowOpen && !current.failed }
        }

        func begin() {
            state.withLock { current in
                current = State(windowOpen: true)
            }
        }

        func closeWindow() {
            state.withLock { current in
                current.windowOpen = false
            }
        }

        func latch() {
            state.withLock { current in
                current.failed = true
            }
        }

        /// The consumer's read of what one queued command may write.
        var writerView: (failed: Bool, row: Int64?) {
            state.withLock { current in
                (current.failed, current.recordingID)
            }
        }

        func adopt(row: Int64) {
            state.withLock { current in
                if current.recordingID == nil {
                    current.recordingID = row
                }
            }
        }

        /// Forgets the finished session's row while keeping the latch: what
        /// `finish` hands back to the composition.
        var takenRow: (row: Int64?, failed: Bool) {
            state.withLock { current in
                let outcome = (current.recordingID, current.failed)
                current.recordingID = nil
                return outcome
            }
        }
    }

    private let store: ArchiveStore
    private let commands: AsyncStream<Command>.Continuation
    private let status: Status
    private let handlers: HandlerBox
    /// Held so the consumer lives exactly as long as the module: it ends when
    /// the continuation above is released.
    private let writer: Task<Void, Never>

    @MainActor
    init(store: ArchiveStore) {
        self.store = store
        let (stream, commands) = AsyncStream.makeStream(of: Command.self)
        self.commands = commands
        let handlers = HandlerBox()
        self.handlers = handlers
        let status = Status()
        self.status = status
        // `.utility`: archive persistence is background work that only the
        // stop-time drain waits on, never a piece of the live transcript.
        writer = Task.detached(priority: .utility) { [store, status, handlers] in
            await LiveRecording.run(stream: stream, store: store, status: status, handlers: handlers)
        }
    }

    /// Binds the owner's one main-actor observer: the session's first lost
    /// write. Called once, before any command is enqueued.
    @MainActor
    func bind(writeFailed: @escaping @MainActor @Sendable () -> Void) {
        handlers.writeFailed = writeFailed
    }

    // MARK: - Session lifecycle (main actor)

    /// Opens the next session's write window and forgets the previous
    /// session's row and latch.
    ///
    /// Must only be called with the module idle: every path that accepted a
    /// write for the previous session reaches `finish`'s drain before the next
    /// `begin` (a session's start awaits the previous teardown), and the
    /// failed-bring-up paths only close the window without queueing. A
    /// command still in flight across a `begin` would be resolved against the
    /// new session, so this ordering is a caller contract, not an internal
    /// check.
    @MainActor
    func begin() {
        status.begin()
    }

    /// Closes the write window without finalizing: a failed bring-up or a
    /// cancelled start keeps the row (a sentence may already have created it)
    /// but refuses everything the session would enqueue after this point.
    @MainActor
    func closeWindow() {
        status.closeWindow()
    }

    /// The end-of-session sequence: close the window, drain everything it
    /// accepted, forget the row, then run the caller's finalize step. A
    /// straggler enqueued after the close is refused by the window gate, so a
    /// single drain is the whole barrier — no reset command and no second
    /// drain are needed.
    @MainActor
    func finish(finalize: (Int64) -> Bool) async -> Finish {
        closeWindow()
        await drain()
        let outcome = status.takenRow
        guard let row = outcome.row else { return .noRow }
        guard !outcome.failed else { return .abandoned }
        return finalize(row) ? .finalized : .finalizeLost
    }

    /// Latches the session's failure without a write: the composition's
    /// finalize step reports its own lost write here so the latch stays one
    /// fact. Internal so tests can place a latched session without a failed
    /// write; the writer latches itself inside its failure hop.
    func latchFailure() {
        status.latch()
    }

    // MARK: - Producer side (non-blocking, main actor)

    /// Queues one sentence append when the session accepts writes.
    /// `discardableResult` is the acceptance, not the landing: a queued
    /// append lands on the consumer's next command.
    @discardableResult
    @MainActor
    func append(sentence: Sentence, metadata: SessionMetadata) -> Bool {
        guard status.acceptsWrites else { return false }
        commands.yield(.append(sentence: sentence, metadata: metadata))
        return true
    }

    /// Queues one landed translation's upsert when the session accepts
    /// writes. The consumer resolves the row id, so a landing that arrives
    /// before the first append adopts the id is still ordered behind it.
    @discardableResult
    @MainActor
    func land(translation: SentenceTranslation, index: Int) -> Bool {
        guard status.acceptsWrites else { return false }
        commands.yield(.land(translation: translation, index: index))
        return true
    }

    /// Queues the live row's accumulated paused time. Pause bookkeeping stays
    /// best-effort: a lost paused-time write costs a duration estimate, not
    /// the session's rows, so it never latches.
    @discardableResult
    @MainActor
    func pause(pausedMS: Int) -> Bool {
        guard status.acceptsWrites else { return false }
        commands.yield(.pause(pausedMS: pausedMS))
        return true
    }

    /// Awaits every command enqueued before this call; commands enqueued
    /// after it are not covered.
    func drain() async {
        await withCheckedContinuation { continuation in
            commands.yield(.drain(continuation))
        }
    }

    // MARK: - Status (read anywhere)

    /// The row every write targets, or nil before the first append and after
    /// the finalize forgot it. The tests' read surface; no UI observes it.
    var recordingID: Int64? {
        status.recordingID
    }

    /// Whether the session still accepts writes: the window is open and no
    /// write was lost. The tests' read surface — `AppModel` reads only the
    /// latch, and no view observes either.
    var isWritable: Bool {
        status.acceptsWrites
    }

    /// Whether a write was lost this session. One verdict, reported once,
    /// cleared only by the next `begin`.
    var isFailed: Bool {
        status.isFailed
    }

    // MARK: - Consumer side (one detached task)

    private static func run(
        stream: AsyncStream<Command>,
        store: ArchiveStore,
        status: Status,
        handlers: HandlerBox
    ) async {
        for await command in stream {
            switch command {
            case let .append(sentence, metadata):
                await handleAppend(
                    sentence: sentence, metadata: metadata,
                    store: store, status: status, handlers: handlers
                )
            case let .land(translation, index):
                await handleLand(
                    translation: translation, index: index,
                    store: store, status: status, handlers: handlers
                )
            case let .pause(pausedMS):
                handlePause(pausedMS: pausedMS, store: store, status: status)
            case let .drain(continuation):
                continuation.resume()
            }
        }
    }

    private static func handleAppend(
        sentence: Sentence,
        metadata: SessionMetadata,
        store: ArchiveStore,
        status: Status,
        handlers: HandlerBox
    ) async {
        let current = status.writerView
        guard !current.failed else { return }
        guard let resolved = store.append(
            sentence: sentence, sessionID: current.row, metadata: metadata
        ) else {
            await reportFailure(status: status, handlers: handlers)
            return
        }
        // Only the append that created the row changes the id; later appends
        // reuse the one the module already owns.
        guard current.row == nil else { return }
        status.adopt(row: resolved)
    }

    private static func handleLand(
        translation: SentenceTranslation,
        index: Int,
        store: ArchiveStore,
        status: Status,
        handlers: HandlerBox
    ) async {
        let current = status.writerView
        guard !current.failed, let row = current.row else { return }
        guard store.upsert(translation: translation, index: index, session: row) else {
            await reportFailure(status: status, handlers: handlers)
            return
        }
    }

    private static func handlePause(
        pausedMS: Int,
        store: ArchiveStore,
        status: Status
    ) {
        let current = status.writerView
        guard !current.failed, let row = current.row else { return }
        store.syncPaused(session: row, pausedMS: pausedMS)
    }

    /// Main-actor hop for the session's first lost write. The latch and the
    /// observer run in the same hop, so a drained caller never observes the
    /// latch before the warning it carries was delivered.
    private static func reportFailure(status: Status, handlers: HandlerBox) async {
        await MainActor.run {
            status.latch()
            handlers.writeFailed?()
        }
    }
}
