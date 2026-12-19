@testable import Mimidasu
import Testing

// MARK: - Surface/reading alignment

@Suite("ReadingAlignment", Tier2Trait())
struct ReadingAlignmentTests {

    private func runs(surface: String, reading: String) -> [ReadingAlignment.Run]? {
        ReadingAlignment.runs(surface: surface, reading: reading)
    }

    // MARK: walking readings

    @Test("splits a conjugated token into consumed stem and matched okurigana (見た/みた)")
    func conjugatedToken() {
        #expect(runs(surface: "見た", reading: "みた") == [
            ReadingAlignment.Run(surface: "見", kana: "み"),
            ReadingAlignment.Run(surface: "た", kana: "た")
        ])
    }

    @Test("kanji stems consume the reading up to the okurigana anchor (食べ/たべ)")
    func stemConsumesPrefix() {
        #expect(runs(surface: "食べ", reading: "たべ") == [
            ReadingAlignment.Run(surface: "食", kana: "た"),
            ReadingAlignment.Run(surface: "べ", kana: "べ")
        ])
    }

    @Test("pure-kanji surfaces consume the whole reading (学校/がっこう)")
    func pureKanjiSurface() {
        #expect(runs(surface: "学校", reading: "がっこう") == [
            ReadingAlignment.Run(surface: "学校", kana: "がっこう")
        ])
    }

    @Test("leading okurigana must match the reading's head (お母さん/おかあさん)")
    func leadingOkurigana() {
        #expect(runs(surface: "お母さん", reading: "おかあさん") == [
            ReadingAlignment.Run(surface: "お", kana: "お"),
            ReadingAlignment.Run(surface: "母", kana: "かあ"),
            ReadingAlignment.Run(surface: "さん", kana: "さん")
        ])
    }

    @Test("a kanji before the first anchor consumes the prefix (母さん/かあさん)")
    func kanjiBeforeFirstAnchor() {
        #expect(runs(surface: "母さん", reading: "かあさん") == [
            ReadingAlignment.Run(surface: "母", kana: "かあ"),
            ReadingAlignment.Run(surface: "さん", kana: "さん")
        ])
    }

    @Test("katakana surfaces fold onto the hiragana reading (ゲーム版/げーむばん)")
    func katakanaFolding() {
        #expect(runs(surface: "ゲーム版", reading: "げーむばん") == [
            ReadingAlignment.Run(surface: "ゲーム", kana: "げーむ"),
            ReadingAlignment.Run(surface: "版", kana: "ばん")
        ])
    }

    @Test("halfwidth katakana surfaces fold onto the hiragana reading (多ｶｲ/おおかい)")
    func halfwidthFolding() {
        #expect(runs(surface: "多ｶｲ", reading: "おおかい") == [
            ReadingAlignment.Run(surface: "多", kana: "おお"),
            ReadingAlignment.Run(surface: "カイ", kana: "かい")
        ])
    }

    @Test(
        "halfwidth voiced kana and the long-vowel mark compose before folding",
        arguments: [
            ("多ｶﾞｲ", "おおがい", [
                ReadingAlignment.Run(surface: "多", kana: "おお"),
                ReadingAlignment.Run(surface: "ガイ", kana: "がい")
            ]),
            ("多ｹｰﾀｲ", "おおけーたい", [
                ReadingAlignment.Run(surface: "多", kana: "おお"),
                ReadingAlignment.Run(surface: "ケータイ", kana: "けーたい")
            ])
        ]
    )
    func halfwidthComposition(surface: String, reading: String, expected: [ReadingAlignment.Run]) {
        #expect(runs(surface: surface, reading: reading) == expected)
    }

    @Test("repeated surface kana resolve left to right (食べて/たべて)")
    func repeatedKana() {
        #expect(runs(surface: "食べて", reading: "たべて") == [
            ReadingAlignment.Run(surface: "食", kana: "た"),
            ReadingAlignment.Run(surface: "べて", kana: "べて")
        ])
    }

    @Test("consecutive kanji share one consumed run (時々/ときどき)")
    func consecutiveKanji() {
        #expect(runs(surface: "時々", reading: "ときどき") == [
            ReadingAlignment.Run(surface: "時々", kana: "ときどき")
        ])
    }

    @Test(
        "a kanji anchor dead-ending on its first reading occurrence retries later ones",
        arguments: [
            ("歌う", "うたう", [
                ReadingAlignment.Run(surface: "歌", kana: "うた"),
                ReadingAlignment.Run(surface: "う", kana: "う")
            ]),
            ("可愛い", "かわいい", [
                ReadingAlignment.Run(surface: "可愛", kana: "かわい"),
                ReadingAlignment.Run(surface: "い", kana: "い")
            ]),
            ("聞き", "きき", [
                ReadingAlignment.Run(surface: "聞", kana: "き"),
                ReadingAlignment.Run(surface: "き", kana: "き")
            ]),
            ("最も", "もっとも", [
                ReadingAlignment.Run(surface: "最", kana: "もっと"),
                ReadingAlignment.Run(surface: "も", kana: "も")
            ]),
            ("短かっ", "みじかかっ", [
                ReadingAlignment.Run(surface: "短", kana: "みじか"),
                ReadingAlignment.Run(surface: "かっ", kana: "かっ")
            ]),
            ("刺さ", "ささ", [
                ReadingAlignment.Run(surface: "刺", kana: "さ"),
                ReadingAlignment.Run(surface: "さ", kana: "さ")
            ]),
            ("寒サ", "さむさ", [
                ReadingAlignment.Run(surface: "寒", kana: "さむ"),
                ReadingAlignment.Run(surface: "サ", kana: "さ")
            ])
        ]
    )
    func anchorRetriesLaterOccurrences(
        surface: String, reading: String, expected: [ReadingAlignment.Run]
    ) {
        #expect(runs(surface: surface, reading: reading) == expected)
    }

    // MARK: non-walking readings

    @Test("dictionary-form readings that overshoot the surface fail (見た/みる)")
    func dictionaryFormOvershoot() {
        #expect(runs(surface: "見た", reading: "みる") == nil)
    }

    @Test("leftover reading kana fail (食べた/たべ)")
    func leftoverReading() {
        #expect(runs(surface: "食べた", reading: "たべ") == nil)
    }

    @Test("a mismatched surface kana fails (かな/かん)")
    func mismatchedKana() {
        #expect(runs(surface: "かな", reading: "かん") == nil)
    }

    @Test("a reading containing kanji fails (漢/漢字)")
    func kanjiInReading() {
        #expect(runs(surface: "漢", reading: "漢字") == nil)
    }

    @Test("a surface containing Latin fails (AB/えーびー)")
    func latinInSurface() {
        #expect(runs(surface: "AB", reading: "えーびー") == nil)
    }

    @Test("empty surfaces and readings fail", arguments: [("", "み"), ("見", "")])
    func emptySide(surface: String, reading: String) {
        #expect(runs(surface: surface, reading: reading) == nil)
    }

    // MARK: kana folding

    @Test("folds katakana onto hiragana, passing the long-vowel mark through",
          arguments: [
              ("ゲーム", "げーむ"),
              ("カタカナ", "かたかな"),
              ("ヴァイオリン", "ゔぁいおりん")
          ])
    func foldsKatakana(input: String, expected: String) {
        #expect(ReadingAlignment.foldedKana(input) == expected)
    }

    @Test("composes decomposed voicing marks before folding", arguments: [
        ("か\u{3099}", "が"),
        ("カ\u{3099}", "が")
    ])
    func composesDecomposedVoicing(input: String, expected: String) {
        #expect(ReadingAlignment.foldedKana(input) == expected)
    }

    @Test("folds halfwidth katakana through the same compatibility path", arguments: [
        ("ｱｲｳｴｵ", "あいうえお"),
        ("ｶﾞ", "が"),
        ("ﾊﾟ", "ぱ"),
        ("ｦ", "を"),
        ("ｰ", "ー"),
        ("ﾊﾟｲﾅｯﾌﾟﾙ", "ぱいなっぷる"),
        ("パイナップル", "ぱいなっぷる")
    ])
    func foldsHalfwidthKatakana(input: String, expected: String) {
        #expect(ReadingAlignment.foldedKana(input) == expected)
    }

    @Test("passes non-kana scalars through unchanged", arguments: [
        ("A漢!", "A漢!"),
        ("", "")
    ])
    func passesNonKanaThrough(input: String, expected: String) {
        #expect(ReadingAlignment.foldedKana(input) == expected)
    }

    @Test("folds a katakana surface to the same kana as its aligned reading")
    func foldsAgreeWithRuns() throws {
        let runs = try #require(ReadingAlignment.runs(surface: "ゲーム", reading: "げーむ"))

        #expect(ReadingAlignment.foldedKana("ゲーム") == runs.map(\.kana).joined())
    }
}
