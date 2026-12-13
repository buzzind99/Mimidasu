import Foundation

/// OpenAI-compatible chat-completions core shared by OpenRouter, OpenAI,
/// Moonshot, Z.ai, DeepSeek, xAI, OpenCode Go, and OpenCode Console. The
/// provider supplies an endpoint, headers, a model, and the reasoning options;
/// this client owns only the request envelope and error mapping — the shared
/// completion flow owns the retry ladder and the one-shot compatible fallback
/// when a provider rejects the fast-mode fields.
struct ChatCompletionsClient: LLMChatClientScaffolding {
    /// Everything that varies between OpenAI-compatible providers.
    struct Config: Sendable {
        let endpoint: URL
        let headers: [String: String]
        let model: String
        let options: LLMRequestOptions
        let treatClientErrorsAsConfiguration: Bool

        init(
            endpoint: URL,
            headers: [String: String],
            model: String,
            options: LLMRequestOptions = LLMRequestOptions(),
            treatClientErrorsAsConfiguration: Bool = false
        ) {
            self.endpoint = endpoint
            self.headers = headers
            self.model = model
            self.options = options
            self.treatClientErrorsAsConfiguration = treatClientErrorsAsConfiguration
        }
    }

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
        config.treatClientErrorsAsConfiguration ? Self.classifyLLM : Self.classify
    }

    func makeLLMRequest(
        _ messages: [LLMChatMessage], options: LLMRequestOptions
    ) throws -> URLRequest {
        try HTTPTranslationTransport.postJSON(
            endpoint: config.endpoint,
            headers: config.headers,
            body: ChatCompletionsRequestBody(
                model: config.model,
                messages: messages,
                options: options
            )
        )
    }

    func extractLLMText(_ data: Data) throws -> String {
        try Self.content(of: data)
    }

    // MARK: - Response decoding

    /// Extracts the assistant message content from the chat-completions
    /// envelope before the shared lenient parse runs.
    static func content(of data: Data) throws -> String {
        try TranslationEngineError.decodeOrBadResponse(
            ChatCompletionsResponse.self, from: data
        ) { response in
            guard !response.choices.isEmpty else {
                throw TranslationEngineError.badResponse("Response contained no choices")
            }
            guard let content = response.choices[0].message.content else {
                throw TranslationEngineError.badResponse(
                    "Response contained no message content"
                )
            }
            return content
        }
    }

    // MARK: - Error mapping

    /// Error mapping shared by every OpenAI-compatible variant: 401 invalid
    /// key, 402 quota, 429 rate limit, everything else a server error.
    /// OpenRouter keeps this mapping unchanged.
    static func classify(_ status: Int, _ body: Data) -> TranslationEngineError? {
        TranslationEngineError.statusError(status)
    }

    /// Mapping for the OpenAI-compatible providers that surface a rejected
    /// model or fast-mode field as a client error.
    static func classifyLLM(_ status: Int, _ body: Data) -> TranslationEngineError? {
        TranslationEngineError.statusError(
            status, configurationStatuses: [400, 404, 422]
        )
    }
}

private struct ChatCompletionsRequestBody: Encodable {
    let model: String
    let messages: [LLMChatMessage]
    let reasoningEffort: String?
    let thinking: LLMRequestOptions.Thinking?
    let outputConfig: LLMRequestOptions.OutputConfig?
    let maxTokens: Int?

    init(model: String, messages: [LLMChatMessage], options: LLMRequestOptions) {
        self.model = model
        self.messages = messages
        reasoningEffort = options.reasoningEffort
        thinking = options.thinking
        outputConfig = options.outputConfig
        maxTokens = options.maxTokens
    }

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case reasoningEffort = "reasoning_effort"
        case thinking
        case outputConfig = "output_config"
        case maxTokens = "max_tokens"
    }
}

private struct ChatCompletionsMessage: Decodable {
    let content: String?
}

private struct ChatCompletionsChoice: Decodable {
    let message: ChatCompletionsMessage
}

private struct ChatCompletionsResponse: Decodable {
    let choices: [ChatCompletionsChoice]
}
