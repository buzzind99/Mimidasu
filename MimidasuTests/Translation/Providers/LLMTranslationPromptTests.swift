@testable import Mimidasu
import Testing

/// Covers the shared LLM reply parser's wrapper handling: fences, quotes,
/// language tags, and empty replies.
@Suite("LLMTranslationPrompt", Tier2Trait())
struct LLMTranslationPromptTests {
    @Test("reply wrappers strip to the bare translation", arguments: [
        ("```\nhello\n```", "hello"),
        ("```\nhello there\n```", "hello there"),
        ("```json\nhello\n```", "hello"),
        ("```json hello```", "hello"),
        ("```text hello\nworld```", "hello\nworld"),
        ("```ja\nこんにちは\n```", "こんにちは"),
        ("```Japanese\nこんにちは\n```", "こんにちは"),
        ("```en-US\nhello\n```", "hello"),
        ("```zh-Hans\n你好\n```", "你好"),
        ("```ja こんにちは```", "こんにちは"),
        ("``` ja こんにちは```", "こんにちは"),
        ("``` ja hello\nworld```", "hello\nworld"),
        ("```JSON hello```", "hello"),
        ("```EN\nhello\n```", "hello"),
        ("```Japanese hello```", "Japanese hello"),
        ("```\r\nhello\r\n```", "hello"),
        ("```json\r\nhello\r\n```", "hello"),
        ("```ja\r\nこんにちは\r\n```", "こんにちは"),
        ("```\r\nhello\r\nworld\r\n```", "hello\nworld"),
        ("```hello```", "hello"),
        ("```hello world```", "hello world"),
        ("```hello\nworld```", "hello\nworld"),
        ("```not json", "not json"),
        // "The" is not a language code: the first word is content.
        ("```The cat\nsat```", "The cat\nsat"),
        ("```It is fine```", "It is fine"),
        ("```No way```", "No way"),
        ("```Hi there\nfriend```", "Hi there\nfriend"),
        ("```no way```", "no way"),
        // `it` is Italian's lowercase BCP-47 code, so the shared-line
        // rule accepts it and drops the token.
        ("```it is fine```", "is fine"),
        ("\"```\nhello\n```\"", "hello"),
        ("\u{201C}```json\nhello\n```\u{201D}", "hello"),
        ("````\nhello\n````", "hello"),
        ("````hello````", "hello"),
        ("\"hello\"", "hello"),
        ("\u{201C}hello\u{201D}", "hello"),
        ("\u{300C}hello\u{300D}", "hello"),
        ("hello there", "hello there")
    ])
    func replyWrappersStripToBareTranslation(input: String, expected: String) throws {
        #expect(try LLMTranslationPrompt.parse(input) == expected)
    }

    @Test(
        "tag-only, wrapper-only, and blank replies fail instead of becoming translations",
        arguments: [
            "```json", "```ja", "```json\n", "```ja\n```", "\"\"\"", "```", "", "   ",
            "\"```\n\n```\""
        ]
    )
    func wrapperOnlyReplyThrows(reply: String) {
        #expect(
            throws: TranslationEngineError.badResponse(
                "Model returned an empty translation"
            )
        ) {
            try LLMTranslationPrompt.parse(reply)
        }
    }
}
