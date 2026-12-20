import Foundation

/// Shared transient-failure retry ladder for cloud engines: by default
/// 2 retries. Fixed-backoff delays (0.5 s → 2 s bases) are
/// full-jittered — uniform in [0, base) — so concurrent clients do not
/// retry in lockstep. A transport-surfaced `Retry-After` is honored as
/// a floor the delay never undercuts (already capped at 60 s by the
/// transport), with up to 5 s of additive jitter on top, so clients
/// told to wait still spread out afterwards without retrying early.
///
/// Non-transient errors (`invalidKey`, `quotaExceeded`, `invalidConfiguration`,
/// `badResponse`, `cancelled`) and exhausted retries rethrow the original
/// error untouched — `CancellationError` in particular must reach
/// `TranslationQueue` so a torn down run lands on `.idle`, not `.unavailable`.
///
/// `.badResponse` is non-transient by default: for fixed-contract APIs
/// (Google, DeepL) a malformed envelope is deterministic and retrying is
/// pointless. LLM engines (chat-completions and Anthropic Messages) opt in
/// via `retriesBadResponse` — LLM output is nondeterministic, and a rambling
/// or empty reply usually fixes itself on re-ask.
struct TransientRetryLadder: Sendable {
    let retries: Int
    let backoffs: [Duration]
    /// Treat `.badResponse` as transient: off for fixed-contract APIs
    /// (a malformed envelope is deterministic there, so retrying is
    /// pointless), on for nondeterministic LLM output (a rambling or
    /// empty reply usually fixes itself on re-ask).
    let retriesBadResponse: Bool
    let sleep: @Sendable (Duration) async throws -> Void
    /// Injectable random source in `0 ..< 1` for jitter (tests pin it);
    /// production draws uniformly so concurrent clients spread retries
    /// instead of stampeding the provider in lockstep.
    let random: @Sendable () -> Double

    /// - Parameters:
    ///   - retries: transient retries after the first attempt (default 2).
    ///   - backoffs: delay before retry *n* (0-based failure index).
    ///   - retriesBadResponse: also retry `.badResponse` (LLM engines only).
    ///   - sleep: injectable for tests (no real waiting).
    ///   - random: injectable for tests (deterministic jitter).
    init(
        retries: Int = 2,
        backoffs: [Duration] = [.milliseconds(500), .seconds(2)],
        retriesBadResponse: Bool = false,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { delay in
            try await Task.sleep(for: delay)
        },
        random: @escaping @Sendable () -> Double = { Double.random(in: 0 ..< 1) }
    ) {
        self.retries = retries
        self.backoffs = backoffs
        self.retriesBadResponse = retriesBadResponse
        self.sleep = sleep
        self.random = random
    }

    /// Runs `operation`, retrying transient failures. `onRetry` fires before
    /// each retry with `attemptsLeft` = retries remaining from that point.
    /// `onRateLimit` fires on every rate-limited attempt — including the
    /// terminal one that is about to be rethrown — so a caller can start a
    /// cooldown even when this run is giving up.
    func run<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T,
        stage: RetryProgress.Stage = .batchRetry,
        onRetry: (@Sendable (RetryProgress) -> Void)? = nil,
        onRateLimit: (@Sendable (TimeInterval?) -> Void)? = nil
    ) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch {
                // Before the retry guard: the terminal rate-limited attempt
                // must still be reported even though it is about to rethrow.
                // Cancellation normalizes to `.cancelled`, so it never fires.
                if case .rateLimited = Self.engineError(of: error) {
                    onRateLimit?(Self.retryAfter(of: error))
                }
                guard attempt < retries, isTransient(error) else { throw error }
                onRetry?(RetryProgress(stage: stage, attemptsLeft: retries - attempt))
                // Full jitter on fixed backoffs; Retry-After is a floor the
                // delay never undercuts, with at most 5 s added on top — so
                // clients that were told to wait still spread out afterwards.
                let delay = if let retryAfter = Self.retryAfter(of: error) {
                    Duration.seconds(retryAfter) + Duration.seconds(min(retryAfter, 5) * random())
                } else {
                    backoffs[min(attempt, backoffs.count - 1)] * random()
                }
                try await sleep(delay)
                attempt += 1
            }
        }
    }

    func isTransient(_ error: Error) -> Bool {
        switch TransientRetryLadder.engineError(of: error) {
        case .rateLimited, .network, .serverError: true
        case .badResponse: retriesBadResponse
        default: false
        }
    }

    /// Normalizes any engine-surface error into the taxonomy (without
    /// consuming `CancellationError`, which passes through as `.cancelled`
    /// only for classification, never as a thrown replacement).
    static func engineError(of error: Error) -> TranslationEngineError {
        switch error {
        case let failure as HTTPTranslationTransport.Failure: failure.engineError
        case let engineError as TranslationEngineError: engineError
        case is CancellationError: .cancelled
        default: .network
        }
    }

    static func retryAfter(of error: Error) -> TimeInterval? {
        (error as? HTTPTranslationTransport.Failure)?.retryAfter
    }
}

/// Short user-facing copy for engine errors — the Settings Test button
/// records it as the persisted `ConnectionTestResult.failure` detail.
extension TranslationEngineError {
    var statusMessage: String {
        switch self {
        case .invalidKey: "Invalid API key"
        case .quotaExceeded: "API quota exceeded"
        case .rateLimited: "Rate limited by the provider"
        case let .serverError(code): "Provider server error (\(code))"
        case let .badResponse(detail): "Unexpected provider response: \(detail)"
        case let .invalidConfiguration(detail): detail
        case .network: "Network error"
        case .cancelled: "Cancelled"
        }
    }
}
