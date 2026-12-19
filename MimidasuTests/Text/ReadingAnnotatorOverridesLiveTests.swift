@testable import Mimidasu
import Testing

// MARK: - Live numeral overrides

/// The numeral overrides against the real IPADIC model: the tokenizer
/// splits each of these into numeral + counter, so the reading is one the
/// fusion manufactures, and the whole-surface table has to correct it.
/// `LiveDictionaryRuntime` backs the suite (prepared dictionary, else the
/// fetched model decompressed once into a temp file).
@Suite("ReadingAnnotator numeral overrides corpus", .enabled(if: LiveDictionaryRuntime.isAvailable), Tier3Trait())
struct ReadingAnnotatorOverridesLiveTests {

    private static let annotator = ReadingAnnotator(tokenize: { text in
        LiveDictionaryRuntime.engine?.tokenize(text)
    })

    private func segments(_ text: String) throws -> [ReadingSegment] {
        try #require(Self.annotator.segments(for: text))
    }

    @Test("reads the bound-form 二 in the compound split across four tokens (一人二役 → hitori futayaku)")
    func boundFormNumeralInCompound() throws {
        let segments = try segments("一人二役")

        #expect(describe(segments) == [
            ["一人", "hitori", "ひとり"], ["二役", "futayaku", "ふたやく"]
        ])
    }
}
