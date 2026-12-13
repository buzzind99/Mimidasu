import Foundation

/// Anthropic's native Messages API: the system prompt travels in its own
/// top-level field, `max_tokens` is always required, and reasoning fields are
/// sent only for the models the policy knows. A model that rejects those
/// fields is retried once without them, outside the transient ladder.
struct AnthropicMessagesClient: LLMChatClientScaffolding {
    /// Everything that varies per provider call.
    struct Config: Sendable {
        let endpoint: URL
        let apiKey: String
        let model: String
        let options: LLMRequestOptions
        /// Extra request headers the provider's gateway expects, applied after
        /// the standard Messages headers. Empty when the gateway asks for none.
        var headers: [String: String] = [:]
    }

    private static let apiVersion = "2023-06-01"

    private let config: Config
    private let transport: HTTPTranslationTransport
    private let ladder: TransientRetryLadder

    init(
        config: Config,
        transport: HTTPTranslationTransport? = nil,
        ladder: TransientRetryLadder = TransientRetryLadder(retriesBadResponse: true)
    ) {
        self.config = config
        self.transport = transport ?? HTTPTranslationTransport(timeout: TranslationTimeouts.llm)
        self.ladder = ladder
    }

    // MARK: - LLM seam

    var llmOptions: LLMRequestOptions {
        config.options
    }

    var llmTransport: HTTPTranslationTransport {
        transport
    }

    var llmLadder: TransientRetryLadder {
        ladder
    }

    var llmClassifier: @Sendable (Int, Data) -> TranslationEngineError? {
        Self.classify
    }

    func makeLLMRequest(
        _ messages: [LLMChatMessage], options: LLMRequestOptions
    ) throws -> URLRequest {
        var headers = [
            "x-api-key": config.apiKey,
            "anthropic-version": Self.apiVersion
        ]
        for (name, value) in config.headers {
            // Extras win over the standard headers, case-insensitively:
            // drop any standard header this extra re-spells so the winner
            // is deterministic rather than dictionary-order dependent.
            for existing in Array(headers.keys)
                where existing.caseInsensitiveCompare(name) == .orderedSame
            {
                headers.removeValue(forKey: existing)
            }
            headers[name] = value
        }
        return try HTTPTranslationTransport.postJSON(
            endpoint: config.endpoint,
            headers: headers,
            body: MessagesRequestBody(
                model: config.model, messages: messages, options: options
            )
        )
    }

    func extractLLMText(_ data: Data) throws -> String {
        try Self.text(of: data)
    }

    // MARK: - Response decoding

    /// Concatenates the text blocks of the response envelope, ignoring
    /// thinking blocks. The caller runs the shared lenient parse on the
    /// result.
    static func text(of data: Data) throws -> String {
        try TranslationEngineError.decodeOrBadResponse(
            MessagesResponse.self, from: data
        ) { response in
            let text = (response.content ?? []).compactMap { block in
                block.type == "text" ? block.text : nil
            }.joined()
            guard !text.isEmpty else {
                throw TranslationEngineError.badResponse("Response contained no text")
            }
            return text
        }
    }

    // MARK: - Error mapping

    /// Maps an Anthropic error envelope into the engine taxonomy. The
    /// provider's `error.type` wins when recognizable; the HTTP status is the
    /// fallback. The provider's message is never surfaced.
    static func classify(_ status: Int, _ body: Data) -> TranslationEngineError? {
        guard !(200 ... 299).contains(status) else { return nil }
        if let error = classify(errorType: errorType(in: body)) {
            return error
        }
        return classify(status: status)
    }

    private static func classify(errorType: String?) -> TranslationEngineError? {
        switch errorType {
        case "authentication_error", "permission_error": .invalidKey
        case "billing_error": .quotaExceeded
        case "rate_limit_error": .rateLimited
        case "invalid_request_error", "not_found_error":
            .invalidConfiguration(TranslationEngineError.rejectedConfigurationMessage)
        case "overloaded_error": .serverError(529)
        default: nil
        }
    }

    private static func classify(status: Int) -> TranslationEngineError? {
        TranslationEngineError.statusError(
            status,
            invalidKeyStatuses: [401, 403],
            configurationStatuses: [400, 404, 422]
        )
    }

    private static func errorType(in body: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: body) else {
            return nil
        }
        return envelope.error?.type
    }
}

private struct ErrorEnvelope: Decodable {
    let error: ErrorDetail?

    struct ErrorDetail: Decodable {
        let type: String?
    }
}

private struct MessagesResponse: Decodable {
    let content: [ContentBlock]?

    struct ContentBlock: Decodable {
        let type: String?
        let text: String?
    }
}

private struct MessagesRequestBody: Encodable {
    let model: String
    let system: String?
    let messages: [LLMChatMessage]
    let thinking: LLMRequestOptions.Thinking?
    let outputConfig: LLMRequestOptions.OutputConfig?
    let maxTokens: Int

    init(model: String, messages: [LLMChatMessage], options: LLMRequestOptions) {
        self.model = model
        let joinedSystem = messages
            .filter { message in message.role == "system" }
            .map(\.content)
            .joined(separator: "\n\n")
        system = joinedSystem.isEmpty ? nil : joinedSystem
        self.messages = messages.filter { message in message.role != "system" }
        thinking = options.thinking
        outputConfig = options.outputConfig
        maxTokens = options.maxTokens ?? LLMRequestOptions.anthropicDefaultMaxTokens
    }

    enum CodingKeys: String, CodingKey {
        case model
        case system
        case messages
        case thinking
        case outputConfig = "output_config"
        case maxTokens = "max_tokens"
    }
}
