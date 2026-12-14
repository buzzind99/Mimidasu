import Foundation
@testable import Mimidasu

/// Thread-safe ordered call log for the session doubles: records names from
/// the main actor and detached work alike.
final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ name: String) {
        lock.withLock { entries.append(name) }
    }

    var names: [String] {
        lock.withLock { entries }
    }

    /// True when `needle` appears as a subsequence of the recorded names.
    func contains(inOrder needle: [String]) -> Bool {
        var index = 0
        for entry in names where index < needle.count {
            if entry == needle[index] {
                index += 1
            }
        }
        return index == needle.count
    }
}

/// Thread-safe collector for sentences emitted by a controller.
final class SentenceSink: @unchecked Sendable {
    private let lock = NSLock()
    private var sentences: [Sentence] = []

    func record(_ sentence: Sentence) {
        lock.withLock { sentences.append(sentence) }
    }

    var all: [Sentence] {
        lock.withLock { sentences }
    }
}

/// The one scripted `ASREngine` for the session suites: poll/finish/flush
/// event scripts, acquisition errors, optional call logging, and sync parks
/// for the flush/finish handoffs. Every knob defaults to the silent,
/// always-ready behavior; a suite passes only the knobs it scripts.
final class ScriptedASREngine: ASREngine, @unchecked Sendable {
    let isMock: Bool
    var onEngineError: ((String) -> Void)?
    var processedSamples = 0

    /// Set by a race test: `flushUtterance` parks until `open()`.
    var flushPark: SyncPark?
    /// Set by a race test: `finish` parks until `open()`.
    var finishPark: SyncPark?

    private struct State {
        var pollQueue: [ASREvent]
        var finishEvents: [ASREvent]
        var flushEvents: [ASREvent]
        var prepareError: ASREngineError?
        var pushedChunks: [[Float]] = []
        var pushedTotal = 0
        var flushCount = 0
        var finishCount = 0
    }

    private let log: CallLog?
    private let openStreamError: ASREngineError?
    private let finishConsumes: Bool
    private let logPrepare: Bool
    private let logOpenStream: Bool
    private let logFinish: Bool
    private let logFlush: Bool
    private let logPoll: Bool
    private let lock = NSLock()
    private var state: State

    init(
        log: CallLog? = nil,
        poll: [ASREvent] = [],
        finish: [ASREvent] = [],
        finishConsumes: Bool = false,
        flush: [ASREvent] = [],
        prepareError: ASREngineError? = nil,
        openStreamError: ASREngineError? = nil,
        isMock: Bool = true,
        logPrepare: Bool = true,
        logOpenStream: Bool = true,
        logFinish: Bool = true,
        logFlush: Bool = true,
        logPoll: Bool = false
    ) {
        self.log = log
        self.openStreamError = openStreamError
        self.finishConsumes = finishConsumes
        self.logPrepare = logPrepare
        self.logOpenStream = logOpenStream
        self.logFinish = logFinish
        self.logFlush = logFlush
        self.logPoll = logPoll
        self.isMock = isMock
        state = State(pollQueue: poll, finishEvents: finish, flushEvents: flush, prepareError: prepareError)
    }

    /// Appends one more poll event; the poll tick picks it up on its next
    /// fire — the deterministic way to place a sentence in a chosen session.
    func enqueue(_ event: ASREvent) {
        lock.withLock { state.pollQueue.append(event) }
    }

    func clearPrepareError() {
        lock.withLock { state.prepareError = nil }
    }

    func prepare() throws(ASREngineError) {
        if logPrepare {
            log?.record("engine.prepare")
        }
        let error = lock.withLock { state.prepareError }
        if let error {
            throw error
        }
    }

    func openStream() throws(ASREngineError) {
        if logOpenStream {
            log?.record("engine.openStream")
        }
        if let openStreamError {
            throw openStreamError
        }
    }

    func push(_ samples: [Float]) {
        lock.withLock {
            state.pushedChunks.append(samples)
            state.pushedTotal += samples.count
        }
    }

    var pushedSamples: Int {
        lock.withLock { state.pushedTotal }
    }

    var allPushedChunks: [[Float]] {
        lock.withLock { state.pushedChunks }
    }

    var flushCount: Int {
        lock.withLock { state.flushCount }
    }

    var finishCount: Int {
        lock.withLock { state.finishCount }
    }

    func poll() -> ASREvent? {
        if logPoll {
            log?.record("engine.poll")
        }
        return lock.withLock {
            guard !state.pollQueue.isEmpty else { return nil }
            return state.pollQueue.removeFirst()
        }
    }

    func finish() -> [ASREvent] {
        if logFinish {
            log?.record("engine.finish")
        }
        lock.withLock { state.finishCount += 1 }
        finishPark?.park()
        return lock.withLock {
            let events = state.finishEvents
            if finishConsumes {
                state.finishEvents = []
            }
            return events
        }
    }

    func flushUtterance() -> [ASREvent] {
        if logFlush {
            log?.record("engine.flushUtterance")
        }
        lock.withLock { state.flushCount += 1 }
        flushPark?.park()
        return lock.withLock { state.flushEvents }
    }
}

/// The one scripted `AudioCapturing` for the session suites: start/resume
/// errors (a restart error overrides on later starts), async and permit
/// gates on the transitions, and optional call logging — under the
/// capture's `name`, numbered when `numberStarts` is set.
final class ScriptedCapture: AudioCapturing, @unchecked Sendable {
    var onChunk: ((AudioChunk) -> Void)?
    var onIOError: ((CaptureError) -> Void)?

    private let log: CallLog?
    private let name: String
    private let startError: (any Error)?
    private let restartStartError: (any Error)?
    private let numberStarts: Bool
    private let resumeError: (any Error)?
    /// Set by a race test after init: `start()` parks until `open()`.
    var startGate: AsyncGate?
    private let startPermitGate: CountingGate?
    private let pauseGate: CountingGate?
    private let resumeGate: CountingGate?
    private let logReturned: Bool

    private let lock = NSLock()
    private var starts = 0
    private var startedValue = false
    private var stoppedValue = false

    init(
        log: CallLog? = nil,
        name: String = "capture",
        startError: (any Error)? = nil,
        restartStartError: (any Error)? = nil,
        numberStarts: Bool = false,
        resumeError: (any Error)? = nil,
        startGate: AsyncGate? = nil,
        startPermitGate: CountingGate? = nil,
        pauseGate: CountingGate? = nil,
        resumeGate: CountingGate? = nil,
        logReturned: Bool = false
    ) {
        self.log = log
        self.name = name
        self.startError = startError
        self.restartStartError = restartStartError
        self.numberStarts = numberStarts
        self.resumeError = resumeError
        self.startGate = startGate
        self.startPermitGate = startPermitGate
        self.pauseGate = pauseGate
        self.resumeGate = resumeGate
        self.logReturned = logReturned
    }

    var started: Bool {
        lock.withLock { startedValue }
    }

    var stopped: Bool {
        lock.withLock { stoppedValue }
    }

    func start() async throws {
        // The first start is `begin()`'s; later starts are restarts.
        let attempt = lock.withLock { starts += 1; return starts }
        if numberStarts {
            log?.record("\(name).start#\(attempt)")
        } else {
            log?.record("\(name).start")
        }
        if let startGate {
            await startGate.wait()
        }
        if let startPermitGate {
            await startPermitGate.acquire()
        }
        if attempt > 1, let restartStartError {
            throw restartStartError
        }
        if let startError {
            throw startError
        }
        lock.withLock { startedValue = true }
        if logReturned {
            log?.record("\(name).startReturned")
        }
    }

    func stop() {
        lock.withLock { stoppedValue = true }
        log?.record("\(name).stop")
    }

    func pause() async {
        log?.record("\(name).pause")
        if let pauseGate {
            await pauseGate.acquire()
        }
        if logReturned {
            log?.record("\(name).pauseReturned")
        }
    }

    func resume() async throws {
        log?.record("\(name).resume")
        if let resumeGate {
            await resumeGate.acquire()
        }
        if let resumeError {
            throw resumeError
        }
        if logReturned {
            log?.record("\(name).resumeReturned")
        }
    }
}
