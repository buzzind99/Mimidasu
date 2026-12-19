import Foundation
@testable import Mimidasu
import Testing

/// Tests the two batch HTTP engines (`DeepLEngine`, `GoogleTranslateEngine`)
/// against a scripted transport: tier auto-detection, request shape,
/// response parsing, error mapping, and HTML-entity unescaping. No network.
@Suite("BatchEngineMatrix", Tier2Trait())
struct BatchEngineMatrixTests {

    // MARK: - Helpers

    private static func deepLOk(_ json: String) -> @Sendable () throws -> (Data, HTTPURLResponse) {
        {
            (
                Data(json.utf8),
                HTTPURLResponse(
                    url: DeepLEngine.proEndpoint, statusCode: 200,
                    httpVersion: nil, headerFields: nil
                )!
            )
        }
    }

    private static func googleOk(_ json: String) -> @Sendable () throws -> (Data, HTTPURLResponse) {
        {
            (
                Data(json.utf8),
                HTTPURLResponse(
                    url: GoogleTranslateEngine.endpoint, statusCode: 200,
                    httpVersion: nil, headerFields: nil
                )!
            )
        }
    }

    private func makeDeepLEngine(
        script: ScriptedRequestRecorder, apiKey: String = "deepl-key-1234", target: TargetLanguage = .english
    ) -> DeepLEngine {
        let transport = script.transport()
        return DeepLEngine(
            apiKey: apiKey,
            target: target,
            transport: transport,
            ladder: TransientRetryLadder(sleep: { _ in })
        )
    }

    private func makeGoogleEngine(
        script: ScriptedRequestRecorder, target: TargetLanguage = .english
    ) -> GoogleTranslateEngine {
        let transport = script.transport()
        return GoogleTranslateEngine(
            apiKey: "google-key-1234",
            target: target,
            transport: transport,
            ladder: TransientRetryLadder(sleep: { _ in })
        )
    }

    private struct GoogleRequestBody: Decodable {
        let q: [String]
        let format: String
        let source: String
        let target: String
    }

    // MARK: - DeepL tier auto-detection

    @Test("a :fx key suffix selects the free host, otherwise Pro")
    func hostAutoDetection() {
        #expect(DeepLEngine.endpoint(for: "abc123:fx") == DeepLEngine.freeEndpoint)
        #expect(DeepLEngine.endpoint(for: "abc123") == DeepLEngine.proEndpoint)
        #expect(DeepLEngine.isFreeTier("abc123:fx"))
        #expect(!DeepLEngine.isFreeTier("abc123"))
    }

    // MARK: - DeepL request shape

    @Test("sends a POST batch request with the DeepL auth header")
    func deeplRequestShape() async throws {
        let script = ScriptedRequestRecorder(response: Self.deepLOk(#"{"translations":[{"text":"hello"}]}"#))
        let engine = makeDeepLEngine(script: script)

        _ = try await engine.translate(["こんにちは"])

        let request = try #require(script.request)
        #expect(request.httpMethod == "POST")
        #expect(request.url == DeepLEngine.proEndpoint)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key deepl-key-1234")
        let body = try #require(script.body)
        let decoded = try JSONDecoder().decode(DeepLRequestBodyFixture.self, from: body)
        #expect(decoded.text == ["こんにちは"])
        #expect(decoded.sourceLang == "JA")
        #expect(decoded.targetLang == "EN")
    }

    @Test("a free-tier key targets the free host")
    func deeplFreeKeyTargetsFreeHost() async throws {
        let script = ScriptedRequestRecorder(response: Self.deepLOk(#"{"translations":[{"text":"hello"}]}"#))
        let engine = makeDeepLEngine(script: script, apiKey: "abc:fx")

        _ = try await engine.translate(["こんにちは"])

        let request = try #require(script.request)
        #expect(request.url == DeepLEngine.freeEndpoint)
    }

    @Test("the body target follows the selected language")
    func deeplTargetFollowsSelection() async throws {
        let script = ScriptedRequestRecorder(response: Self.deepLOk(#"{"translations":[{"text":"สวัสดี"}]}"#))
        let engine = makeDeepLEngine(script: script, target: TargetLanguage(code: "th"))

        _ = try await engine.translate(["こんにちは"])

        let body = try #require(script.body)
        let decoded = try JSONDecoder().decode(DeepLRequestBodyFixture.self, from: body)
        #expect(decoded.sourceLang == "JA")
        #expect(decoded.targetLang == "TH", "the DeepL code is the uppercase catalog entry")
    }

    // MARK: - DeepL response parsing

    @Test("maps translations 1:1")
    func deeplMapsTranslationsOneToOne() async throws {
        let script = ScriptedRequestRecorder(response: Self.deepLOk(
            #"{"translations":[{"text":"hello"},{"text":"world"}]}"#
        ))
        let engine = makeDeepLEngine(script: script)

        let translations = try await engine.translate(["こんにちは", "世界"])

        #expect(translations == ["hello", "world"])
    }

    @Test("a count mismatch surfaces as badResponse")
    func deeplCountMismatchThrows() async {
        let script = ScriptedRequestRecorder(response: Self.deepLOk(#"{"translations":[{"text":"hello"}]}"#))
        let engine = makeDeepLEngine(script: script)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await engine.translate(["こんにちは", "世界"])
        }

        #expect(thrown == .badResponse("Expected 2 translations, got 1"))
    }

    @Test("an unparseable body surfaces as badResponse")
    func deeplUnparseableBodyThrows() async {
        let script = ScriptedRequestRecorder(response: Self.deepLOk("not json"))
        let engine = makeDeepLEngine(script: script)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await engine.translate(["こんにちは"])
        }

        #expect(thrown == .badResponse("Unparseable response body"))
    }

    // MARK: - DeepL error mapping

    @Test("HTTP errors map into the engine taxonomy", arguments: [
        (403, TranslationEngineError.invalidKey),
        (456, TranslationEngineError.quotaExceeded),
        (429, TranslationEngineError.rateLimited),
        (500, TranslationEngineError.serverError(500))
    ])
    func deeplErrorMapping(status: Int, expected: TranslationEngineError) async {
        let script = ScriptedRequestRecorder(response: {
            (
                Data(),
                HTTPURLResponse(
                    url: DeepLEngine.proEndpoint, statusCode: status,
                    httpVersion: nil, headerFields: nil
                )!
            )
        })
        let engine = makeDeepLEngine(script: script)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await engine.translate(["こんにちは"])
        }

        #expect(thrown == expected)
    }

    // MARK: - Google request shape

    @Test("sends a POST batch request with the key in the header")
    func googleRequestShape() async throws {
        let script = ScriptedRequestRecorder(response: Self.googleOk(#"{"data":{"translations":[{"translatedText":"hello"}]}}"#))
        let engine = makeGoogleEngine(script: script)

        _ = try await engine.translate(["こんにちは"])

        let request = try #require(script.request)
        #expect(request.httpMethod == "POST")
        #expect(request.url == GoogleTranslateEngine.endpoint)
        #expect(request.value(forHTTPHeaderField: "X-goog-api-key") == "google-key-1234")
        let body = try #require(script.body)
        let decoded = try JSONDecoder().decode(GoogleRequestBody.self, from: body)
        #expect(decoded.q == ["こんにちは"])
        #expect(decoded.format == "text")
        #expect(decoded.source == "ja")
        #expect(decoded.target == "en")
    }

    @Test("the body target follows the selected language")
    func googleTargetFollowsSelection() async throws {
        let script = ScriptedRequestRecorder(response: Self.googleOk(#"{"data":{"translations":[{"translatedText":"你好"}]}}"#))
        let engine = makeGoogleEngine(script: script, target: TargetLanguage(code: "zh-Hans"))

        _ = try await engine.translate(["こんにちは"])

        let body = try #require(script.body)
        let decoded = try JSONDecoder().decode(GoogleRequestBody.self, from: body)
        #expect(decoded.source == "ja")
        #expect(decoded.target == "zh-CN", "the Chinese variant maps to Google's regional code")
    }

    // MARK: - Google response parsing

    @Test("maps translations 1:1 and unescapes HTML entities")
    func happyPathDecodesAndUnescapes() async throws {
        let script = ScriptedRequestRecorder(response: Self.googleOk(
            #"{"data":{"translations":[{"translatedText":"it&#39;s &lt;b&gt;fine&quot;"}]}}"#
        ))
        let engine = makeGoogleEngine(script: script)

        let translations = try await engine.translate(["こんにちは"])

        #expect(translations == ["it's <b>fine\""])
    }

    @Test("a count mismatch surfaces as badResponse")
    func googleCountMismatchThrows() async {
        let script = ScriptedRequestRecorder(response: Self.googleOk(#"{"data":{"translations":[]}}"#))
        let engine = makeGoogleEngine(script: script)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await engine.translate(["こんにちは"])
        }

        #expect(thrown == .badResponse("Expected 1 translations, got 0"))
    }

    @Test("an unparseable body surfaces as badResponse")
    func googleUnparseableBodyThrows() async {
        let script = ScriptedRequestRecorder(response: Self.googleOk("not json"))
        let engine = makeGoogleEngine(script: script)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await engine.translate(["こんにちは"])
        }

        #expect(thrown == .badResponse("Unparseable response body"))
    }

    // MARK: - Google error mapping

    @Test("HTTP errors map into the engine taxonomy", arguments: [
        (400, TranslationEngineError.invalidKey),
        (403, TranslationEngineError.invalidKey),
        (429, TranslationEngineError.rateLimited),
        (500, TranslationEngineError.serverError(500))
    ])
    func googleErrorMapping(status: Int, expected: TranslationEngineError) async {
        let script = ScriptedRequestRecorder(response: {
            (
                Data(),
                HTTPURLResponse(
                    url: GoogleTranslateEngine.endpoint, statusCode: status,
                    httpVersion: nil, headerFields: nil
                )!
            )
        })
        let engine = makeGoogleEngine(script: script)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await engine.translate(["こんにちは"])
        }

        #expect(thrown == expected)
    }

    // MARK: - HTML entities

    @Test("decodes named, decimal, and hex entities with &amp; last")
    func entityDecoding() {
        #expect(GoogleTranslateEngine.decodingHTMLEntities("a&amp;b") == "a&b")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&#39;") == "'")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&#x27;") == "'")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&lt;x&gt;") == "<x>")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&quot;q&quot;") == "\"q\"")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&amp;#39;") == "&#39;")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("plain text") == "plain text")
    }

    @Test("malformed numeric entities are left untouched")
    func malformedEntitiesUntouched() {
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&#xD800;") == "&#xD800;")
        #expect(GoogleTranslateEngine.decodingHTMLEntities("&#zz;") == "&#zz;")
    }
}

private struct DeepLRequestBodyFixture: Decodable {
    let text: [String]
    let sourceLang: String
    let targetLang: String

    enum CodingKeys: String, CodingKey {
        case text
        case sourceLang = "source_lang"
        case targetLang = "target_lang"
    }
}
