@testable import Mimidasu
import Testing

// MARK: - Surfaces

@Suite("ReadingAnnotator surfaces", Tier2Trait())
struct ReadingAnnotatorSurfaceTests {

    @Test("surfaces concatenate back to the input across mixed tokens")
    func concatenateBack() throws {
        let text = "600回、桜ですA B𠮷"
        let annotator = makeAnnotator(tokens(
            ["600", "回", "、", "桜", "です", "A", " ", "B", "𠮷"],
            readings: [nil, "かい", nil, "さくら", "です", nil, nil, nil, nil]
        ))

        let segments = try #require(annotator.segments(for: text))

        #expect(segments.map(\.surface).joined() == text)
    }

    @Test("emits a plain run for spans the runtime doesn't cover")
    func gapBecomesPlainRun() throws {
        let text = "あXい"
        let annotator = makeAnnotator([
            token("あ", start: 0, reading: "あ"),
            token("い", start: 2, reading: "い")
        ])

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [["あ", "a", nil], ["X", "X", nil], ["い", "i", nil]])
    }

    @Test("trims surrounding whitespace before segmenting")
    func trimsPadding() throws {
        let annotator = makeAnnotator([token("桜", start: 0, reading: "さくら")])

        let segments = try #require(annotator.segments(for: " 桜 "))

        #expect(segments.map(\.surface).joined() == "桜")
    }

    @Test("clamps a token whose end runs past the input")
    func clampsOverlongTokenEnd() throws {
        let annotator = ReadingAnnotator(tokenize: { _ in
            [DictionaryToken(text: "桜", start: 0, end: 5, reading: "さくら")]
        })

        let segments = try #require(annotator.segments(for: "桜"))

        #expect(describe(segments) == [["桜", "sakura", "さくら"]])
    }

    @Test("clamps an out-of-range gap span past the input")
    func clampsOverlongGapSpan() throws {
        let annotator = ReadingAnnotator(tokenize: { _ in
            [
                DictionaryToken(text: "2", start: 0, end: 1, reading: nil),
                DictionaryToken(text: "", start: 5, end: 6, reading: nil)
            ]
        })

        let segments = try #require(annotator.segments(for: "2 "))

        #expect(segments.map(\.surface).joined() == "2")
    }

    // MARK: - Reverted homograph overrides

    /// Context-dependent homographs stay out of the override table: the
    /// tokenizer's reading is right for a modern sense the fused cardinal
    /// matches (literal 四段ロケット, numeric 八百万, Noh 四拍子) or is one of
    /// two attested readings, so the tokens keep what they produced.
    @Test("leaves reverted numeral homographs on the tokenizer reading (四段 → yondan, 八百万 → hachihyakuman)",
          arguments: [
              (["四", "段"], ["よん", "だん"], "四段", "yondan", "よんだん"),
              (["八", "百", "万"], ["はち", "ひゃく", "まん"], "八百万", "hachihyakuman", "はちひゃくまん"),
              (["四拍子"], ["しびょうし"], "四拍子", "shibyoushi", "しびょうし"),
              (["八", "目"], ["はち", "もく"], "八目", "hachimoku", "はちもく"),
              (["八", "手"], ["はち", "て"], "八手", "hatte", "はって")
          ])
    func revertedNumeralHomographsKeepTheTokenizerReading(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("leaves reverted literary and count homographs on the tokenizer reading (三返り → sankaeri, 二文字 → nimoji)",
          arguments: [
              (["一人天下"], ["ひとりでんか"], "一人天下", "hitoridenka", "ひとりでんか"),
              (["三", "返り"], ["さん", "かえり"], "三返り", "sankaeri", "さんかえり"),
              (["二", "十", "路"], ["に", "じゅう", "ろ"], "二十路", "nijuuro", "にじゅうろ"),
              (["九", "十", "路"], ["きゅう", "じゅう", "ろ"], "九十路", "kyuujuuro", "きゅうじゅうろ"),
              (["二", "文字"], ["に", "もじ"], "二文字", "nimoji", "にもじ")
          ])
    func revertedLiteraryAndCountHomographsKeepTheTokenizerReading(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }
}
