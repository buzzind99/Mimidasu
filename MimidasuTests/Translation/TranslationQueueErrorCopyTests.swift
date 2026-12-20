import Foundation
@testable import Mimidasu
import Testing
@preconcurrency import Translation

/// Locks the `.unavailable` status copy `TranslationQueue` renders: the
/// provider-specific copy for every engine-error taxonomy case, the
/// Translation-framework path, and the unknown-error fallback. Split from
/// `TranslationQueueTests` to keep both type bodies small.
@MainActor
@Suite("TranslationQueue error copy", Tier2Trait())
struct TranslationQueueErrorCopyTests {

    // MARK: - Helpers

    /// Engine that throws the scripted error on every call.
    private final class ThrowingEngine: TranslationEngine, @unchecked Sendable {
        let preferredBatchSize = 16
        var onRetry: (@Sendable (RetryProgress) -> Void)?
        var onRateLimit: (@Sendable (TimeInterval?) -> Void)?
        /// Overridden to `true` for the LLM-engine severity tests.
        var transientBadResponse = false

        private let handler: @Sendable () throws -> [String]

        init(handler: @escaping @Sendable () throws -> [String]) {
            self.handler = handler
        }

        func translate(_ texts: [String]) async throws -> [String] {
            try handler()
        }
    }

    /// Runs the queue against a throwing engine and returns the rendered
    /// `.unavailable` message + severity.
    private func unavailableOutcome(
        engine: TranslationEngine, targetLangCode: String = "en"
    ) async -> (message: String, severity: TranslationFailureSeverity)? {
        let queue = TranslationQueue()
        queue.targetLangCode = targetLangCode
        queue.setHandlers(result: { _, _ in }, status: { _ in })
        queue.enqueue(Sentence(index: 0, startS: 0, endS: 1, lang: "ja", text: "テスト"))
        let worker = Task { await queue.run(with: engine) }
        #expect(
            await pollUntil(timeout: resultTimeout) { isUnavailable(queue.status) },
            "the engine failure publishes .unavailable"
        )
        worker.cancel()

        guard case let .unavailable(message, severity) = queue.status else {
            Issue.record("expected .unavailable, got \(queue.status)")
            return nil
        }
        return (message, severity)
    }

    private func isUnavailable(_ status: TranslationStatus) -> Bool {
        if case .unavailable = status {
            return true
        }
        return false
    }

    // MARK: - Engine error taxonomy

    /// The `.unavailable` message renders the provider-specific copy for
    /// every engine error the queue can surface, classified into the
    /// transient/permanent toast severities (fixed-contract `.badResponse`,
    /// `.invalidKey`, and `.quotaExceeded` are permanent; everything the
    /// retry ladder treats as retryable is transient). A thrown
    /// `TranslationEngineError.cancelled` is not a `CancellationError`, so it
    /// renders `.unavailable` like any other engine error.
    @Test("engine errors render their copy with the toast severity", arguments: [
        (
            TranslationEngineError.invalidKey,
            "Invalid API key. Check the key in Settings, then reconnect.", TranslationFailureSeverity.permanent
        ),
        (
            TranslationEngineError.quotaExceeded,
            "The provider's API quota is exhausted. Retry later or switch provider.",
            TranslationFailureSeverity.permanent
        ),
        (
            TranslationEngineError.rateLimited,
            "The provider is rate limiting requests. Retry shortly.", TranslationFailureSeverity.transient
        ),
        (
            TranslationEngineError.serverError(503),
            "Provider server error (503). Retry shortly.", TranslationFailureSeverity.transient
        ),
        (
            TranslationEngineError.badResponse("nope"),
            "The provider returned an unexpected response: nope", TranslationFailureSeverity.permanent
        ),
        (
            TranslationEngineError.invalidConfiguration("The model does not support this request"),
            "The model does not support this request", TranslationFailureSeverity.permanent
        ),
        (
            TranslationEngineError.network,
            "Network error reaching the provider. Check the connection, then reconnect.",
            TranslationFailureSeverity.transient
        ),
        (
            TranslationEngineError.cancelled,
            "Translation was cancelled.", TranslationFailureSeverity.transient
        )
    ])
    func engineErrorCopy(
        error: TranslationEngineError, expected: String, severity: TranslationFailureSeverity
    ) async {
        let engine = ThrowingEngine(handler: { throw error })

        let outcome = await unavailableOutcome(engine: engine)

        #expect(outcome?.message == expected)
        #expect(outcome?.severity == severity)
    }

    /// `.badResponse` follows the engine: from an LLM/chat-completions
    /// engine (`transientBadResponse == true`) it classifies transient —
    /// its own ladder already exhausted its retries, "transient" here means
    /// a yellow toast, not "still retrying".
    @Test("an LLM engine's badResponse classifies as transient")
    func llmBadResponseClassifiesTransient() async {
        let engine = ThrowingEngine(handler: {
            throw TranslationEngineError.badResponse("rambled")
        })
        engine.transientBadResponse = true

        let outcome = await unavailableOutcome(engine: engine)

        #expect(outcome?.severity == .transient)
    }

    /// The fixed-contract engines never retry a bad response.
    @Test("fixed-contract engines keep badResponse permanent")
    func fixedContractEnginesKeepBadResponsePermanent() {
        #expect(!GoogleTranslateEngine(apiKey: "k").transientBadResponse)
        #expect(!DeepLEngine(apiKey: "k").transientBadResponse)
    }

    // MARK: - Translation framework errors

    /// A `TranslationError` from the on-device engine renders its localized
    /// description (the notInstalled special case is gated below).
    @Test("a Translation framework error renders its localized description")
    func translationFrameworkErrorRendersCopy() async {
        let engine = ThrowingEngine(handler: { throw TranslationError.nothingToTranslate })

        let outcome = await unavailableOutcome(engine: engine)

        #expect(
            outcome?.message == TranslationError.nothingToTranslate.errorDescription ?? "Translation failed."
        )
    }

    /// macOS 26 added the notInstalled special case with install guidance.
    @Test("a missing translation pack renders the install guidance")
    func notInstalledRendersInstallCopy() async throws {
        guard #available(macOS 26.0, *) else { try Test.cancel("TranslationError.notInstalled requires macOS 26") }
        let engine = ThrowingEngine(handler: { throw TranslationError.notInstalled })

        let outcome = await unavailableOutcome(engine: engine)

        #expect(
            outcome?.message == "The ja→en translation pack is not installed. Allow the download "
                + "prompt (or install it in System Settings), then reconnect."
        )
    }

    /// The install guidance names the configured target pair, not a fixed
    /// ja→en: a session targeting French must not be told to install the
    /// English pack.
    @Test("a missing translation pack names the configured target")
    func notInstalledRendersInstallCopyForConfiguredTarget() async throws {
        guard #available(macOS 26.0, *) else { try Test.cancel("TranslationError.notInstalled requires macOS 26") }
        let engine = ThrowingEngine(handler: { throw TranslationError.notInstalled })

        let outcome = await unavailableOutcome(engine: engine, targetLangCode: "fr")

        #expect(
            outcome?.message == "The ja→fr translation pack is not installed. Allow the download "
                + "prompt (or install it in System Settings), then reconnect."
        )
    }

    // MARK: - Unknown errors

    /// Anything unrecognized falls back to the localized description.
    @Test("an unknown error renders the generic copy")
    func unknownErrorRendersGenericCopy() async {
        struct ExplodingError: Error, Sendable {}
        let unknown = ExplodingError()
        let engine = ThrowingEngine(handler: { throw unknown })

        let outcome = await unavailableOutcome(engine: engine)

        #expect(outcome?.message == "Translation failed: \(unknown.localizedDescription)")
    }
}
