@testable import Mimidasu
import Testing

// MARK: - Live lexical overrides

/// The approved lexical entries against the real IPADIC tokenizer: each written
/// form reaches its table reading as one surface segment. The context rows pin
/// current tokenizer baselines for demoted homographs and other deferred
/// candidates. Several pin known-wrong readings, so they guard against
/// accidental changes rather than asserting correctness.
@Suite("ReadingAnnotator lexical overrides corpus", .enabled(if: LiveDictionaryRuntime.isAvailable), Tier3Trait())
struct ReadingAnnotatorLexicalLiveTests {

    private static let annotator = ReadingAnnotator(tokenize: { text in
        LiveDictionaryRuntime.engine?.tokenize(text)
    })

    private func segments(_ text: String) throws -> [ReadingSegment] {
        try #require(Self.annotator.segments(for: text))
    }

    @Test("real tokenizer emits the approved lexical reading for the bare surface",
          arguments: approvedLexicalEntries)
    func approvedLexicalSurfaceReading(_ entry: LexicalSurfaceEntry) throws {
        let segments = try segments(entry.surface)

        #expect(describe(segments) == [[entry.surface, entry.romaji, entry.furigana]])
    }

    @Test("real tokenizer applies the matcha spelling rule through sokuon merges",
          arguments: [
              ("抹茶", "matcha", "まっちゃ"),
              ("待っちゃ", "maccha", "まっちゃ"),
              ("舞っちゃ", "maccha", "まっちゃ")
          ])
    func writtenMatchaRealTokenizer(
        surface: String, romaji: String, furigana: String
    ) throws {
        let segments = try segments(surface)

        #expect(describe(segments) == [[surface, romaji, furigana]])
    }

    @Test("context controls remain at the current tokenizer baselines",
          arguments: [
              ("今日は休みだ", "きょうはやすみだ"),
              ("度に応じて", "どにおうじて"),
              ("羊肉を食べる", "ひつじにくをたべる"),
              ("右上腹部", "みぎじょうふくぶ"),
              ("大店立地法", "だいみせりっちほう"),
              ("浅漬け物", "あさづけぶつ"),
              ("数日を経る", "すうにちをへる"),
              ("漂泊者の子守歌", "ひょうはくしゃのこもりか"),
              ("米粒体", "べいつぶたい"),
              ("オレンジ色の憎い奴", "オレンジしょくのにくいやつ"),
              ("楕円形のマーク", "だえんがたのマーク"),
              ("大西洋さん", "おおにしひろしさん"),
              ("高品質な製品", "こうひんしつなせいひん"),
              ("巳年後", "みねんご"),
              ("愛小羊", "あいしょうひつじ"),
              ("口籠もる", "くちかごもる"),
              ("令和時代", "りょうわじだい"),
              ("中中辞典", "ちゅうちゅうじてん")
          ])
    func deferredContextBaselineReading(text: String, displayed: String) throws {
        let segments = try segments(text)
        let actual = segments.map { segment in segment.furigana ?? segment.surface }.joined()

        #expect(actual == displayed)
    }
}
