import Foundation
import Translation

/// The one owner of the user-facing copy for unavailable translations and
/// engine failures: the re-translate lane's toasts, the bulk archive job's
/// refusal, and the queue's failure card all read their strings here so the
/// surfaces cannot drift. The queue's long-form failure copy
/// (`describe`) is the full spelling; the short retry-progress line
/// (`retryCopy`) is the footer's.
enum TranslationFailureCopy {
    /// Shared user-facing copy for engine failures — the queue's failure
    /// card and the re-translate lane's failure toast must not drift.
    static func describe(_ error: TranslationEngineError) -> String {
        switch error {
        case .invalidKey:
            "Invalid API key. Check the key in Settings, then reconnect."
        case .quotaExceeded:
            "The provider's API quota is exhausted. Retry later or switch provider."
        case .rateLimited:
            "The provider is rate limiting requests. Retry shortly."
        case let .serverError(code):
            "Provider server error (\(code)). Retry shortly."
        case let .badResponse(detail):
            "The provider returned an unexpected response: \(detail)"
        case let .invalidConfiguration(detail):
            detail
        case .network:
            "Network error reaching the provider. Check the connection, then reconnect."
        case .cancelled:
            "Translation was cancelled."
        }
    }

    static func describe(_ error: Error, targetLangCode: String) -> String {
        switch error {
        case let engineError as TranslationEngineError:
            return describe(engineError)
        case let translationError as TranslationError:
            if #available(macOS 26.0, *) {
                switch translationError {
                case TranslationError.notInstalled:
                    return "The ja→\(targetLangCode) translation pack is not installed. Allow the download "
                        + "prompt (or install it in System Settings), then reconnect."
                default:
                    break
                }
            }
            return translationError.errorDescription ?? "Translation failed."
        default:
            return "Translation failed: \(error.localizedDescription)"
        }
    }

    /// Classifies a failure for the toast system. `.invalidKey`,
    /// `.quotaExceeded`, and `.invalidConfiguration` are fixed-contract
    /// permanent; `.badResponse` follows
    /// the engine (`transientBadResponse` — LLM output may improve on
    /// re-ask, a fixed-contract API never does); everything the ladder
    /// treats as retryable is transient. Note: "transient" here means a
    /// yellow toast, not "still retrying" — by the time an LLM
    /// `.badResponse` reaches `.unavailable`, its own ladder already
    /// exhausted its retries.
    static func severity(
        of error: Error, engine: any TranslationEngine
    ) -> TranslationFailureSeverity {
        switch TransientRetryLadder.engineError(of: error) {
        case .invalidKey, .quotaExceeded, .invalidConfiguration:
            .permanent
        case .badResponse:
            engine.transientBadResponse ? .transient : .permanent
        case .rateLimited, .serverError, .network, .cancelled:
            .transient
        }
    }

    /// The footer line while an external engine retries a transient failure.
    static func retryCopy(attemptsLeft: Int) -> String {
        "External translation failed, \(attemptsLeft) retries left"
    }
}

/// The unavailable-retry strings shared by the re-translate lane and the
/// bulk archive job: the refusal to fly at all (no engine attached, engine
/// build failed, dedicated session still starting) and the empty-result
/// detail both surfaces throw.
enum TranslationUnavailableCopy {
    static let noEngineAttached = "No translation engine attached — try again in a moment."

    static let emptyTranslationResult = "Expected 1 non-empty translation, got 0"

    static func engineBuildFailed(providerName: String) -> String {
        "Couldn't build a \(providerName) engine — try again in a moment."
    }

    static func sessionStillStarting(engineName: String) -> String {
        "\(engineName) session is still starting — try again in a moment."
    }
}
