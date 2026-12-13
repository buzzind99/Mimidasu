import Foundation
@testable import Mimidasu

/// Shared session-metadata fixture: the hermetic stand-in every suite seeds
/// stores and panes with, parameterized on the stored target and the start
/// instant suites assert derived timestamps from.
func testMetadata(
    target: String = "en",
    startedAt: TimeInterval = 1_000_000
) -> SessionMetadata {
    SessionMetadata(
        startedAt: Date(timeIntervalSince1970: startedAt),
        sourceLang: "ja",
        targetLang: target,
        model: "test-model",
        chunkMS: 160
    )
}

/// Shared sentence fixture with a parameterized span: suites whose asserted
/// timestamps derive from the span pass their own `startS`/`span` and keep
/// their exact math.
func testSentence(
    _ index: Int,
    text: String = "こんにちは",
    startS: Double = 0,
    span: Double = 1.5
) -> Sentence {
    Sentence(
        index: index, startS: startS, endS: startS + span, lang: "ja", text: text
    )
}
