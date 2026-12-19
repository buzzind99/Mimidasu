@testable import Mimidasu
import Testing

/// Tests the transcript gutter's shared width: every row measures the
/// transcript's widest timestamp, so the sentence column moves as one when the
/// clock gains a digit and stays put while it does not.
@Suite("Transcript gutter", Tier2Trait())
struct TranscriptGutterTests {

    // MARK: - Helpers

    private func entries(_ startSeconds: [Double]) -> [SessionEntry] {
        startSeconds.enumerated().map { offset, startS in
            SessionEntry(
                sentence: Sentence(
                    index: offset,
                    startS: startS,
                    endS: startS + 1,
                    lang: "ja",
                    text: "テスト"
                )
            )
        }
    }

    // MARK: - widestTimestamp

    @Test("an empty transcript keeps the short template")
    func emptyTranscriptKeepsTheShortTemplate() {
        #expect(TranscriptGutter.template(for: []) == "00:00")
    }

    @Test("a single row is its own template")
    func singleRowIsItsOwnTemplate() {
        #expect(TranscriptGutter.template(for: entries([42])) == "00:42")
        #expect(TranscriptGutter.template(for: entries([3601])) == "01:00:01")
    }

    @Test("a transcript under the hour keeps the short template")
    func transcriptUnderTheHourKeepsTheShortTemplate() {
        let transcript = entries([0, 42, 3599])

        #expect(TranscriptGutter.template(for: transcript).count == 5)
    }

    @Test("one hour-long row sets the template for the whole transcript")
    func hourRowSetsTheTemplateForTheWholeTranscript() {
        let transcript = entries([0, 42, 3601])

        #expect(TranscriptGutter.template(for: transcript) == "01:00:01")
    }

    @Test("the template grows again at 100 and 1000 hours")
    func templateGrowsAtHundredsAndThousandsOfHours() {
        #expect(TranscriptGutter.template(for: entries([3600, 360_000])) == "100:00:00")
        #expect(
            TranscriptGutter.template(for: entries([360_000, 3_600_000]))
                == "1000:00:00"
        )
    }
}
