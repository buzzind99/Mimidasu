@testable import Mimidasu
import Testing

// MARK: - Lexical surface overrides

/// The lexical entries reach the shared whole-surface annotation path: a
/// token carrying the written form takes the table reading even when the
/// tokenizer supplies another one. The guards pin the homographs kept out
/// of that table, where context rather than the standalone form decides.
@Suite("ReadingAnnotator lexical surface overrides", Tier2Trait())
struct ReadingAnnotatorLexicalOverridesTests {

    @Test("applies the approved lexical reading to the whole tokenized surface",
          arguments: approvedLexicalEntries)
    func approvedLexicalSurfaceReading(_ entry: LexicalSurfaceEntry) throws {
        let annotator = makeAnnotator(tokens([entry.surface], readings: ["もとのよみ"]))

        let segments = try #require(annotator.segments(for: entry.surface))

        #expect(describe(segments) == [[entry.surface, entry.romaji, entry.furigana]])
    }

    /// These alternate and context-dependent readings were left out of the
    /// table: a whole-surface key would override the right reading in some
    /// of the senses or compounds listed with each guard.
    @Test("leaves demoted lexical homographs on the tokenizer reading",
          arguments: [
              "羊肉", "源氏", "右上", "右下", "邸内", "両眼", "牛丼",
              "各各", "長い間", "私文書", "中中", "小羊", "年後", "大店",
              "楕円形", "米粒", "オレンジ色", "漬け物", "数日", "子守歌", "籠もる"
          ])
    func demotedLexicalHomographKeepsTokenizerReading(surface: String) throws {
        let annotator = makeAnnotator(tokens([surface], readings: ["もとのよみ"]))

        let segments = try #require(annotator.segments(for: surface))

        #expect(describe(segments) == [[surface, "motonoyomi", "もとのよみ"]])
    }

    @Test("qualifies the matcha romaji by the written word, not the reading alone")
    func matchaRomajiRequiresTheWrittenWord() throws {
        let matcha = makeAnnotator([token("抹茶", start: 0, reading: "まっちゃ")])
        let maccha = makeAnnotator([token("待っちゃ", start: 0, reading: "まっちゃ")])
        let kanaOnly = makeAnnotator([token("まっちゃ", start: 0, reading: "まっちゃ")])

        let matchaSegments = try #require(matcha.segments(for: "抹茶"))
        let macchaSegments = try #require(maccha.segments(for: "待っちゃ"))
        let kanaOnlySegments = try #require(kanaOnly.segments(for: "まっちゃ"))

        #expect(matchaSegments.map(\.romaji) == ["matcha"])
        #expect(macchaSegments.map(\.romaji) == ["maccha"])
        #expect(kanaOnlySegments.map(\.romaji) == ["maccha"])
    }
}
