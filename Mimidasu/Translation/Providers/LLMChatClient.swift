import Foundation

/// One chat message on the provider-independent LLM seam.
struct LLMChatMessage: Codable, Sendable, Equatable {
    let role: String
    let content: String
}

/// A translated reply plus whether the request had to drop its fast-mode
/// fields for this provider+model (the compatible fallback).
struct LLMReply: Sendable, Equatable {
    let text: String
    let usedCompatibleMode: Bool
}

/// The seam the generic LLM engine sees: a client transports messages,
/// applies the provider's response decoding, and returns the parsed reply.
/// Parsing runs inside the client's retry ladder so malformed LLM output
/// consumes the transient budget like any other bad response.
protocol LLMChatClient: Sendable {
    func complete(
        _ messages: [LLMChatMessage],
        compatibleMode: Bool,
        onRetry: (@Sendable (RetryProgress) -> Void)?,
        onRateLimit: (@Sendable (TimeInterval?) -> Void)?
    ) async throws -> LLMReply
}

extension LLMChatClient {
    /// Convenience for callers with no rate-limit hook to pass: forwards
    /// with an explicit nil so the requirement itself needs no default
    /// (a protocol requirement cannot declare one).
    func complete(
        _ messages: [LLMChatMessage],
        compatibleMode: Bool,
        onRetry: (@Sendable (RetryProgress) -> Void)?
    ) async throws -> LLMReply {
        try await complete(
            messages,
            compatibleMode: compatibleMode,
            onRetry: onRetry,
            onRateLimit: nil
        )
    }
}

/// A chat client whose envelope differs per provider (request shape,
/// reply extraction, status classification) but whose completion flow is
/// the shared one below: a compatible-mode field strip up front, one
/// field-free retry when the provider rejects the reasoning fields, and
/// the retry ladder around transport + decode + parse. Conformers supply
/// only the envelope hooks; the flow lives here once.
protocol LLMChatClientScaffolding: LLMChatClient {
    /// The provider's reasoning options for this client.
    var llmOptions: LLMRequestOptions { get }
    /// The transport the ladder sends through.
    var llmTransport: HTTPTranslationTransport { get }
    /// The retry ladder wrapping each attempt.
    var llmLadder: TransientRetryLadder { get }
    /// Builds the provider-shaped request for `messages` + `options`.
    func makeLLMRequest(_ messages: [LLMChatMessage], options: LLMRequestOptions) throws -> URLRequest
    /// Extracts the reply text from a successful response body.
    func extractLLMText(_ data: Data) throws -> String
    /// Maps a non-2xx status into the engine taxonomy.
    var llmClassifier: @Sendable (Int, Data) -> TranslationEngineError? { get }
}

extension LLMChatClientScaffolding {
    /// One chat completion with the provider's fast-mode posture, parsed
    /// leniently inside the retry ladder. A rejection of the reasoning
    /// fields is retried once without them; the reply reports the downgrade
    /// so the engine can remember it.
    func complete(
        _ messages: [LLMChatMessage],
        compatibleMode: Bool,
        onRetry: (@Sendable (RetryProgress) -> Void)?,
        onRateLimit: (@Sendable (TimeInterval?) -> Void)?
    ) async throws -> LLMReply {
        let effectiveOptions = compatibleMode
            ? llmOptions.withoutReasoningFields
            : llmOptions
        do {
            let text = try await perform(
                messages: messages, options: effectiveOptions,
                onRetry: onRetry, onRateLimit: onRateLimit
            )
            return LLMReply(text: text, usedCompatibleMode: false)
        } catch let error as TranslationEngineError {
            guard case .invalidConfiguration = error,
                  !compatibleMode,
                  llmOptions.hasReasoningFields
            else { throw error }
            do {
                let text = try await perform(
                    messages: messages,
                    options: llmOptions.withoutReasoningFields,
                    onRetry: onRetry,
                    onRateLimit: onRateLimit
                )
                return LLMReply(text: text, usedCompatibleMode: true)
            } catch let retryError as TranslationEngineError {
                if case .invalidConfiguration = retryError {
                    throw TranslationEngineError.invalidConfiguration(
                        TranslationEngineError.rejectedConfigurationMessage
                    )
                }
                throw retryError
            }
        }
    }

    /// One request whose body decode and reply parse both run *inside* the
    /// ladder, so malformed LLM output shares the transient budget with the
    /// transport round-trip.
    func perform(
        messages: [LLMChatMessage],
        options: LLMRequestOptions,
        onRetry: (@Sendable (RetryProgress) -> Void)?,
        onRateLimit: (@Sendable (TimeInterval?) -> Void)?
    ) async throws -> String {
        let request = try makeLLMRequest(messages, options: options)
        do {
            return try await llmLadder.run({
                let data = try await llmTransport.send(request, classify: llmClassifier)
                return try LLMTranslationPrompt.parse(extractLLMText(data))
            }, onRetry: onRetry, onRateLimit: onRateLimit)
        } catch let failure as HTTPTranslationTransport.Failure {
            throw failure.engineError
        }
    }
}
