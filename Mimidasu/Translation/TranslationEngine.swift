import Foundation

/// Progress report fired by an engine while it retries a failed request.
/// Drives the footer copy ("External translation failed, N retries left").
struct RetryProgress: Equatable, Sendable {
    /// Where in the failure ladder the retry sits.
    enum Stage: Equatable, Sendable {
        /// The whole batch is being retried after a transient failure.
        case batchRetry
    }

    let stage: Stage
    /// Attempts remaining before the engine gives up.
    let attemptsLeft: Int
}

/// Engine error taxonomy — one language for every provider. Transport layers
/// map HTTP failures onto these cases; the queue and `AppModel` map them onto
/// user-facing status copy.
enum TranslationEngineError: Error, Equatable, Sendable {
    case invalidKey
    case quotaExceeded
    case rateLimited
    case serverError(Int)
    case badResponse(String)
    case network
    case cancelled
    /// The provider rejected the model or the fast-mode reasoning fields.
    /// Non-transient: the ladder must not spend retries on it, and the Apple
    /// fallback must not latch until the compatible retry also fails.
    case invalidConfiguration(String)
}

extension TranslationEngineError {
    /// The one rejected-configuration message: a provider refused the model
    /// or its fast-mode reasoning fields. Shared by every client that can
    /// surface `.invalidConfiguration` so the copy cannot drift per client.
    static let rejectedConfigurationMessage =
        "The provider rejected the model or its fast-mode settings."

    /// Decodes `data` as `type` and applies `transform`, mapping any
    /// decode failure onto `.badResponse`. A `TranslationEngineError`
    /// thrown by `transform` itself passes through untouched.
    static func decodeOrBadResponse<Response: Decodable, Value>(
        _ type: Response.Type,
        from data: Data,
        transform: (Response) throws -> Value
    ) throws -> Value {
        do {
            let decoded = try JSONDecoder().decode(type, from: data)
            return try transform(decoded)
        } catch let error as TranslationEngineError {
            throw error
        } catch {
            throw TranslationEngineError.badResponse("Unparseable response body")
        }
    }

    /// The shared HTTP-status spine: 2xx is success, every other status is
    /// checked against the caller's status sets (invalid key, quota, rate
    /// limited, rejected configuration) and otherwise falls through to a
    /// server error carrying the status. Per-provider sets keep each
    /// provider's exact mapping while the spine lives in one place.
    static func statusError(
        _ status: Int,
        invalidKeyStatuses: Set<Int> = [401],
        quotaStatuses: Set<Int> = [402],
        rateLimitedStatuses: Set<Int> = [429],
        configurationStatuses: Set<Int> = []
    ) -> TranslationEngineError? {
        guard !(200 ... 299).contains(status) else { return nil }
        if invalidKeyStatuses.contains(status) {
            return .invalidKey
        }
        if quotaStatuses.contains(status) {
            return .quotaExceeded
        }
        if rateLimitedStatuses.contains(status) {
            return .rateLimited
        }
        if configurationStatuses.contains(status) {
            return .invalidConfiguration(rejectedConfigurationMessage)
        }
        return .serverError(status)
    }

    /// Batch-count mismatch copy, shared by the batch clients and the
    /// queue's own count guard so both surfaces word it identically.
    static func expectedTranslationsMessage(expected: Int, got: Int) -> String {
        "Expected \(expected) translations, got \(got)"
    }
}

/// A batch translation engine behind `TranslationQueue` — the seam that lets
/// Apple on-device and every cloud provider slot in behind one worker loop.
/// Conformers must be safe to call from any task. The live queue and the
/// re-translate lane serialize calls, but the archive bulk job may call LLM
/// engines concurrently (bounded); on-device Apple engines must never be
/// called concurrently and are only driven serially, as are Google/DeepL
/// engines in the archive job.
protocol TranslationEngine: Sendable {
    /// Upper bound on how many sentences the queue batches into one
    /// `translate` call (long batches degrade small LLMs; cloud APIs cap
    /// request size).
    var preferredBatchSize: Int { get }

    /// Optional retry-progress hook, wired to the UI by the engine owner.
    /// Never fired on-device; cloud engines fire it per retry attempt.
    var onRetry: (@Sendable (RetryProgress) -> Void)? { get set }

    /// Optional rate-limit hook, wired by the engine owner. Fired when a
    /// provider rate-limits a request; never fired on-device.
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)? { get set }

    /// Whether a `.badResponse` from this engine is transient. Mirrors each
    /// engine's ladder config (`TransientRetryLadder.retriesBadResponse`):
    /// LLM/chat-completions engines produce nondeterministic output that
    /// usually improves on re-ask (`true`), while fixed-contract APIs
    /// (Google, DeepL) never retry it (`false` — the default). Apple never
    /// surfaces engine errors. Resolves the `.badResponse` severity
    /// ambiguity where the error identity is known (`TranslationQueue`).
    var transientBadResponse: Bool { get }

    /// Translates the given texts 1:1, preserving order. Throws
    /// `TranslationEngineError` on failure, or `CancellationError` when the
    /// calling task is cancelled.
    func translate(_ texts: [String]) async throws -> [String]
}

/// Fixed-contract default: only LLM/chat-completions engines override.
extension TranslationEngine {
    var transientBadResponse: Bool {
        false
    }
}
