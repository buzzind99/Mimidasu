import Foundation
@testable import Mimidasu
import Synchronization

/// The one echo `TranslationEngine` for the test suites: prefixes every
/// input (or transforms it through the handler), records each batch, fails
/// or engine-cancels on scripted inputs, and can park every call on a gate
/// closure. Defaults reproduce the queue suites' fixture (`EN:`, batch 16).
class EchoTranslationEngine: TranslationEngine, @unchecked Sendable {
    let preferredBatchSize: Int
    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?

    private struct State {
        var batches: [[String]] = []
        var failing: Set<String> = []
        var cancelling: Set<String> = []
    }

    private let state = Mutex(State())
    private let prefix: String
    private let handler: (@Sendable ([String]) async throws -> [String])?
    private let transform: (@Sendable (String) async throws -> String)?
    private let park: (@Sendable () async -> Void)?

    init(
        prefix: String = "EN:",
        batchSize: Int = 16,
        failing: Set<String> = [],
        cancelling: Set<String> = [],
        handler: (@Sendable ([String]) async throws -> [String])? = nil,
        transform: (@Sendable (String) async throws -> String)? = nil,
        park: (@Sendable () async -> Void)? = nil
    ) {
        preferredBatchSize = batchSize
        self.prefix = prefix
        self.handler = handler
        self.transform = transform
        self.park = park
        state.withLock { current in
            current.failing = failing
            current.cancelling = cancelling
        }
    }

    var recordedBatches: [[String]] {
        state.withLock { current in current.batches }
    }

    /// Inputs that throw instead of translating.
    func fail(on texts: Set<String>) {
        state.withLock { current in current.failing.formUnion(texts) }
    }

    /// Inputs whose call throws `CancellationError` without the task being
    /// cancelled.
    func cancel(on texts: Set<String>) {
        state.withLock { current in current.cancelling.formUnion(texts) }
    }

    func clearFailures() {
        state.withLock { current in
            current.failing.removeAll()
            current.cancelling.removeAll()
        }
    }

    func translate(_ texts: [String]) async throws -> [String] {
        state.withLock { current in current.batches.append(texts) }
        if let park {
            await park()
        }
        try Task.checkCancellation()
        let (failing, cancelling) = state.withLock { current in
            (current.failing, current.cancelling)
        }
        if texts.contains(where: { text in cancelling.contains(text) }) {
            throw CancellationError()
        }
        if texts.contains(where: { text in failing.contains(text) }) {
            throw TranslationEngineError.serverError(500)
        }
        if let handler {
            return try await handler(texts)
        }
        if let transform {
            var output: [String] = []
            for text in texts {
                try await output.append(transform(text))
            }
            return output
        }
        return texts.map { text in "\(prefix)\(text)" }
    }
}

/// The queue suites' echo fixture under its established name.
typealias QueueEchoEngine = EchoTranslationEngine

/// Lane fixture: prefixes every input with "JA:", batch 4.
final class LaneEchoEngine: EchoTranslationEngine {
    init() {
        super.init(prefix: "JA:", batchSize: 4)
    }
}

/// Archive-job fixture: `"T:<text>"`, one sentence per call, parking each
/// call on a counting-permit gate until released.
final class ScriptedArchiveEngine: EchoTranslationEngine {
    init(gate: CountingGate? = nil) {
        if let gate {
            super.init(prefix: "T:", batchSize: 1, park: { await gate.acquire() })
        } else {
            super.init(prefix: "T:", batchSize: 1, park: nil)
        }
    }
}

/// Archive-job fixture: `"T:<text>"`, one sentence per call, parking each
/// call on a one-shot async gate until released.
final class ScriptedEngine: EchoTranslationEngine {
    init(gate: AsyncGate? = nil) {
        if let gate {
            super.init(prefix: "T:", batchSize: 1, park: { await gate.wait() })
        } else {
            super.init(prefix: "T:", batchSize: 1, park: nil)
        }
    }
}

/// The one gated `TranslationEngine`: `translate` parks on an async gate
/// until released, so a test can hold a flight mid-air and prove a second
/// click does not start a competing one and that a late landing is dropped.
/// `closeGate()` re-arms the gate so the next flight parks again. A released
/// flight can throw instead of translating: `failsOnRelease` for the network
/// failure, `releaseError` for an injected error of the test's choosing;
/// `firesRetryOnEntry` reports one retry progress on entry, before parking.
class GatedTranslationEngine: TranslationEngine, @unchecked Sendable {
    let preferredBatchSize: Int
    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?

    private let prefix: String
    private let failsOnRelease: Bool
    private let releaseError: (any Error)?
    private let firesRetryOnEntry: Bool
    private let gate = AsyncGate()
    private let state = Mutex(GatedState())

    private struct GatedState {
        var batches: [[String]] = []
        var completions = 0
        var entered = 0
    }

    init(
        prefix: String = "EN:",
        batchSize: Int = 16,
        failsOnRelease: Bool = false,
        releaseError: (any Error)? = nil,
        firesRetryOnEntry: Bool = false
    ) {
        preferredBatchSize = batchSize
        self.prefix = prefix
        self.failsOnRelease = failsOnRelease
        self.releaseError = releaseError
        self.firesRetryOnEntry = firesRetryOnEntry
    }

    var recordedBatches: [[String]] {
        state.withLock { current in current.batches }
    }

    /// Flights that entered `translate`, lifetime — the deterministic
    /// "the flight started" observable. Counted here rather than read
    /// from the gate, whose entered count resets on re-arm; lifetime
    /// reads stay comparable with `completions`/`recordedBatches`.
    var enteredCount: Int {
        state.withLock { current in current.entered }
    }

    var isEntered: Bool {
        enteredCount > 0
    }

    /// Flights that entered, parked, and returned.
    var completions: Int {
        state.withLock { current in current.completions }
    }

    /// Releases every parked `translate`, and lets any that arrives later
    /// through.
    func openGate() {
        gate.open()
    }

    /// Re-arms the gate so the *next* `translate` parks again — lets a test
    /// release one flight and then hold the next one.
    func closeGate() {
        gate.close()
    }

    func translate(_ texts: [String]) async throws -> [String] {
        state.withLock { current in
            current.batches.append(texts)
            current.entered += 1
        }
        if firesRetryOnEntry {
            onRetry?(RetryProgress(stage: .batchRetry, attemptsLeft: 2))
        }
        await gate.wait()
        state.withLock { current in current.completions += 1 }
        if let releaseError {
            throw releaseError
        }
        if failsOnRelease {
            throw TranslationEngineError.network
        }
        return texts.map { text in "\(prefix)\(text)" }
    }
}

/// Lane fixture under its established name: `"JA:"`, batch 4.
final class LaneGatedEngine: GatedTranslationEngine {
    init() {
        super.init(prefix: "JA:", batchSize: 4)
    }
}

/// Per-text scripted outcome for `PeakTrackingEngine`.
enum PeakScriptedOutcome: Sendable {
    case success
    case empty
    case throwError(TranslationEngineError)
    case throwCancellation
    case throwForeign
}

/// A foreign (non-taxonomy) error, for outcomes no engine error case covers.
struct PeakForeignError: Error {}

/// Engine double that parks each call on a counting gate and records
/// in-flight concurrency, so pooled-job tests can prove overlap bounds.
final class PeakTrackingEngine: TranslationEngine, @unchecked Sendable {
    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?
    let preferredBatchSize = 1

    private struct State {
        var current = 0
        var peak = 0
        var entered = 0
        var completions = 0
        var batches: [[String]] = []
        var hookValueByText: [String: TimeInterval?] = [:]
        var hookFiresByText: [String: Int] = [:]
        var outcomeByText: [String: PeakScriptedOutcome] = [:]
    }

    private let gate: CountingGate
    private let prefix: String
    private let state = Mutex(State())

    init(gate: CountingGate, prefix: String = "P:") {
        self.gate = gate
        self.prefix = prefix
    }

    /// Scripts one text. The hook value is stored as `.some(hookValue)` so
    /// firing with a nil value stays encodable via `hookFires > 0`.
    func script(
        text: String, outcome: PeakScriptedOutcome = .success,
        hookValue: TimeInterval? = nil, hookFires: Int = 0
    ) {
        state.withLock { current in
            current.outcomeByText[text] = outcome
            current.hookValueByText[text] = .some(hookValue)
            current.hookFiresByText[text] = hookFires
        }
    }

    func clearScripts() {
        state.withLock { current in
            current.outcomeByText.removeAll()
            current.hookValueByText.removeAll()
            current.hookFiresByText.removeAll()
        }
    }

    var peakInFlight: Int {
        state.withLock { current in current.peak }
    }

    var currentInFlight: Int {
        state.withLock { current in current.current }
    }

    var completionsCount: Int {
        state.withLock { current in current.completions }
    }

    var enteredCount: Int {
        state.withLock { current in current.entered }
    }

    var recordedBatches: [[String]] {
        state.withLock { current in current.batches }
    }

    func translate(_ texts: [String]) async throws -> [String] {
        state.withLock { current in
            current.current += 1
            current.peak = max(current.peak, current.current)
            current.entered += 1
            current.batches.append(texts)
        }
        // The gate itself never throws, so cancellation releases a parked
        // acquire and lets `checkCancellation` surface the cancellation here.
        do {
            await withTaskCancellationHandler {
                await gate.acquire()
            } onCancel: {
                gate.release()
            }
            try Task.checkCancellation()
        } catch {
            state.withLock { current in
                current.current -= 1
                current.completions += 1
            }
            throw error
        }
        let text = texts.first ?? ""
        let scriptedHook = state.withLock { current -> (Int, TimeInterval?) in
            let storedValue = current.hookValueByText[text]
            let value = storedValue.flatMap { innerValue in innerValue }
            return (current.hookFiresByText[text] ?? 0, value)
        }
        let (fires, hookValue) = scriptedHook
        // The hook fires before the outcome resolves so a rate-limit notice
        // and a terminal throw stay separate events.
        if fires > 0 {
            for _ in 0 ..< fires {
                onRateLimit?(hookValue)
            }
        }
        let outcome = state.withLock { current in
            current.outcomeByText[text] ?? .success
        }
        state.withLock { current in
            current.current -= 1
            current.completions += 1
        }
        switch outcome {
        case .success:
            return texts.map { text in "\(prefix)\(text)" }
        case .empty:
            return [""]
        case let .throwError(error):
            throw error
        case .throwCancellation:
            throw CancellationError()
        case .throwForeign:
            throw PeakForeignError()
        }
    }
}
