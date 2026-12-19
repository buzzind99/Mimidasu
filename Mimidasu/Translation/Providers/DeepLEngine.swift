import Foundation

/// DeepL API engine. Host auto-detects from the key: a `:fx` suffix is the
/// free tier (`api-free.deepl.com`), anything else is Pro (`api.deepl.com`).
/// Key travels in the `Authorization: DeepL-Auth-Key` header. Batch `text[]`
/// with the fixed `JA` source and the selected target's uppercase DeepL code.
struct DeepLEngine: TranslationEngine {
    let preferredBatchSize = 32

    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?

    private let client: BatchTranslateClient
    private let targetLang: String

    static let proEndpoint = URL(string: "https://api.deepl.com/v2/translate")!
    static let freeEndpoint = URL(string: "https://api-free.deepl.com/v2/translate")!

    /// `:fx` suffix marks a free-tier key.
    static func isFreeTier(_ key: String) -> Bool {
        key.hasSuffix(":fx")
    }

    static func endpoint(for key: String) -> URL {
        isFreeTier(key) ? freeEndpoint : proEndpoint
    }

    init(
        apiKey: String,
        target: TargetLanguage = .english,
        transport: HTTPTranslationTransport? = nil,
        ladder: TransientRetryLadder = TransientRetryLadder()
    ) {
        // A nil code would mean a language DeepL can't serve; every picker
        // catalog entry carries one, so this is a wiring bug, not a
        // user-reachable state.
        guard let deeplCode = target.deeplCode else {
            preconditionFailure("DeepL has no target code for \(target.code)")
        }
        targetLang = deeplCode
        client = BatchTranslateClient(
            endpoint: Self.endpoint(for: apiKey),
            headers: ["Authorization": "DeepL-Auth-Key \(apiKey)"],
            transport: transport,
            ladder: ladder
        )
    }

    func translate(_ texts: [String]) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let data = try await client.send(
            DeepLRequestBody(
                text: texts, sourceLang: TargetLanguage.japaneseCode.uppercased(),
                targetLang: targetLang
            ),
            classify: Self.classify,
            onRetry: onRetry,
            onRateLimit: onRateLimit
        )
        return try Self.decode(data, expectedCount: texts.count)
    }

    static func classify(_ status: Int, _ body: Data) -> TranslationEngineError? {
        TranslationEngineError.statusError(
            status, invalidKeyStatuses: [403], quotaStatuses: [456]
        )
    }

    private static func decode(_ data: Data, expectedCount: Int) throws -> [String] {
        try BatchTranslateClient.decodeTexts(
            data, expectedCount: expectedCount, as: DeepLTranslateResponse.self
        ) { response in response.translations.map(\.text) }
    }
}

private struct DeepLRequestBody: Encodable {
    let text: [String]
    let sourceLang: String
    let targetLang: String

    enum CodingKeys: String, CodingKey {
        case text
        case sourceLang = "source_lang"
        case targetLang = "target_lang"
    }
}

private struct DeepLTranslateResponse: Decodable {
    struct Item: Decodable {
        let text: String
    }

    let translations: [Item]
}
