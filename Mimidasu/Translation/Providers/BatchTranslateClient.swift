import Foundation

/// Batch-translation REST client core, factored so Google v2 and DeepL v2 are
/// thin config variants (the same shape `ChatCompletionsClient` provides for
/// chat-completions APIs): each engine supplies the endpoint, auth headers,
/// an `Encodable` request body, and decodes its own response envelope.
struct BatchTranslateClient: Sendable {
    private let endpoint: URL
    private let headers: [String: String]
    private let transport: HTTPTranslationTransport
    private let ladder: TransientRetryLadder

    init(
        endpoint: URL,
        headers: [String: String],
        transport: HTTPTranslationTransport? = nil,
        ladder: TransientRetryLadder = TransientRetryLadder()
    ) {
        self.endpoint = endpoint
        self.headers = headers
        self.transport = transport ?? HTTPTranslationTransport(timeout: TranslationTimeouts.batch)
        self.ladder = ladder
    }

    /// One batch request: JSON POST with the engine's auth headers, run
    /// through the transient-retry ladder; transport failures map into the
    /// engine taxonomy.
    func send(
        _ body: some Encodable & Sendable,
        classify: @escaping @Sendable (_ status: Int, _ body: Data) -> TranslationEngineError?,
        onRetry: (@Sendable (RetryProgress) -> Void)? = nil,
        onRateLimit: (@Sendable (TimeInterval?) -> Void)? = nil
    ) async throws -> Data {
        let request = try HTTPTranslationTransport.postJSON(
            endpoint: endpoint, headers: headers, body: body
        )

        do {
            return try await ladder.run({
                try await transport.send(request, classify: classify)
            }, onRetry: onRetry, onRateLimit: onRateLimit)
        } catch let failure as HTTPTranslationTransport.Failure {
            throw failure.engineError
        }
    }

    /// Decodes a translation batch — `texts(of:)` pulls the strings from the
    /// provider's response envelope — and guards the count; anything
    /// unparseable becomes `.badResponse`.
    static func decodeTexts<Response: Decodable>(
        _ data: Data,
        expectedCount: Int,
        as type: Response.Type,
        texts: (Response) -> [String]
    ) throws -> [String] {
        let decodedTexts = try TranslationEngineError.decodeOrBadResponse(
            type, from: data, transform: texts
        )
        guard decodedTexts.count == expectedCount else {
            throw TranslationEngineError.badResponse(
                TranslationEngineError.expectedTranslationsMessage(
                    expected: expectedCount, got: decodedTexts.count
                )
            )
        }
        return decodedTexts
    }
}
