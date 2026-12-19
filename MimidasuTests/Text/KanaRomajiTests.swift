@testable import Mimidasu
import Testing

/// Tests the kana → wapuro-romaji conversion through the public
/// `KanaRomaji.romaji(fromKana:)` entry point. Expected values are derived
/// from the mapping tables; the legacy-corpus parameterization re-derives
/// the legacy corpus's romaji from its kana readings
/// (`KanaRomaji(legacy kana reading) == legacy romaji`) for the shared
/// counter/date/honorific corpus.
@Suite("Kana → romaji conversion", Tier2Trait())
struct KanaRomajiTests {

    // MARK: - Plain morae

    @Test("maps plain morae to their romaji spellings", arguments: [
        ("さくら", "sakura"),
        ("あいうえお", "aiueo"),
        ("し", "shi"),
        ("ち", "chi"),
        ("つ", "tsu"),
        ("ひと", "hito"),
        ("を", "wo"),
        ("サクラ", "sakura"),
        ("ヴ", "vu")
    ])
    func plainMorae(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    // MARK: - Digraphs

    @Test("maps y-digraphs and foreign forms to their spellings", arguments: [
        ("しゃ", "sha"),
        ("りゃ", "rya"),
        ("ぴょ", "pyo"),
        ("ファ", "fa"),
        ("ヴァ", "va"),
        ("ティ", "ti"),
        ("とぅ", "tu"),
        ("ウォ", "wo"),
        ("クァ", "kwa"),
        ("くぁ", "kwa"),
        ("くぃ", "kwi"),
        ("くぇ", "kwe"),
        ("くぉ", "kwo"),
        ("くゎ", "kwa"),
    ])
    func digraphs(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    @Test("maps the katakana y-digraph twins to the spellings their hiragana rows spell", arguments: [
        ("キャ", "kya"), ("キュ", "kyu"), ("キョ", "kyo"),
        ("ギャ", "gya"), ("ギュ", "gyu"), ("ギョ", "gyo"),
        ("シャ", "sha"), ("シュ", "shu"), ("ショ", "sho"),
        ("ジャ", "ja"), ("ジュ", "ju"), ("ジョ", "jo"),
        ("ヂャ", "ja"), ("ヂュ", "ju"), ("ヂョ", "jo"),
        ("チャ", "cha"), ("チュ", "chu"), ("チョ", "cho"),
        ("ニャ", "nya"), ("ニュ", "nyu"), ("ニョ", "nyo"),
        ("ヒャ", "hya"), ("ヒュ", "hyu"), ("ヒョ", "hyo"),
        ("ミャ", "mya"), ("ミュ", "myu"), ("ミョ", "myo"),
        ("リャ", "rya"), ("リュ", "ryu"), ("リョ", "ryo"),
        ("ビャ", "bya"), ("ビュ", "byu"), ("ビョ", "byo"),
        ("ピャ", "pya"), ("ピュ", "pyu"), ("ピョ", "pyo"),
    ])
    func katakanaYDigraphTwins(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    @Test("maps the voiced-vowel y-digraphs the reverse table already reads", arguments: [
        ("ゔゃ", "vya"), ("ゔゅ", "vyu"), ("ゔょ", "vyo"),
    ])
    func voicedVowelYDigraphs(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    /// Without the twin rows ジュ fell through singles as "jiyu", so the
    /// romaji printed under a katakana reading never converted back.
    @Test("spells the katakana readings whose romaji the search box reads back")
    func katakanaDisplayFlagships() {
        #expect(KanaRomaji.romaji(fromKana: "シャツ") == "shatsu")
        #expect(KanaRomaji.romaji(fromKana: "ジュース") == "juusu")
        #expect(KanaRomaji.romaji(fromKana: "シュワルツェネッガー") == "shuwarutseneggaa")
    }

    // MARK: - Long vowels

    @Test("keeps long vowels mora-by-mora and repeats choonpu vowels", arguments: [
        ("とう", "tou"),
        ("じゅう", "juu"),
        ("おう", "ou"),
        ("コーヒー", "koohii"),
        ("うーん", "uun"),
    ])
    func longVowels(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    /// Defensive: ん can't be prolonged, a glottal stop (stranded っ) can't
    /// be prolonged either, and a leading ー has no previous vowel — all
    /// fail instead of repeating a stale mora.
    @Test("choonpu with no vowel to repeat fails the conversion", arguments: [
        ("まんー", nil as String?),
        ("あっー", nil as String?),
        ("っー", nil as String?),
        ("ー", nil as String?),
    ])
    func choonpuWithoutVowelFails(kana: String, expected: String?) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    // MARK: - Sokuon

    @Test("geminates the following consonant", arguments: [
        ("いっかい", "ikkai"),
        ("ろっぴゃく", "roppyaku"),
        ("めっちゃ", "meccha"),
        ("いっつ", "ittsu"),
        ("はっは", "hahha"),
        ("はっぷん", "happun"),
        ("はっぴき", "happiki"),
        ("スタッフ", "sutaffu"),
        ("やっばい", "yabbai"),
        ("ベッド", "beddo"),
        ("エッジ", "ejji"),
        ("ラッパ", "rappa"),
    ])
    func sokuonGemination(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    /// A stranded sokuon is an unreleased glottal stop, not a spoken "tsu":
    /// it renders as the apostrophe the converter already uses for ん before
    /// a vowel. The apostrophe keeps the あ/あっ distinction, and a following
    /// vowel still converts (っあ → "'a").
    @Test("a stranded sokuon strands as a glottal apostrophe", arguments: [
        ("あっ", "a'"),
        ("アッ", "a'"),
        ("えっ", "e'"),
        ("おっ", "o'"),
        ("うっ", "u'"),
        ("いっ", "i'"),
        ("はっ", "ha'"),
        ("ふっ", "fu'"),
        ("わっ", "wa'"),
        ("きゃっ", "kya'"),
        ("ちっ", "chi'"),
        ("チェッ", "che'"),
        ("あーっ", "aa'"),
        ("はーッ", "haa'"),
        ("はっはっ", "hahha'"),
        ("っ", "'"),
        ("っあ", "'a"),
        ("まっいいか", "ma'iika"),
        ("びゅっん", "byu'n"),
        ("めっっちゃ", "me'ccha"),
    ])
    func strandedSokuonStrands(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    /// A geminating sokuon keeps the doubled onset: the apostrophe branch is
    /// the fallback only, so none of these lose their gemination.
    @Test("a geminating sokuon never takes the apostrophe", arguments: [
        ("いっかい", "ikkai"),
        ("はっぷん", "happun"),
        ("ベッド", "beddo"),
        ("ざっし", "zasshi"),
        ("まっちゃ", "maccha"),
        ("いっつ", "ittsu"),
    ])
    func geminatingSokuonStaysDoubled(kana: String, expected: String) {
        let romaji = KanaRomaji.romaji(fromKana: kana)

        #expect(romaji == expected)
        #expect(romaji?.hasSuffix("'") == false)
    }

    /// No dictionary reading puts っ before a kanji; the unmappable mora that
    /// follows fails the conversion.
    @Test("a sokuon before an unmappable mora fails the conversion")
    func sokuonBeforeUnmappableFails() {
        #expect(KanaRomaji.romaji(fromKana: "あっ漢") == nil)
    }

    @Test("a doubled vowel does not emit a sokuon")
    func doubledVowelIsNotSokuon() {
        #expect(KanaRomaji.romaji(fromKana: "おおきい") == "ookii")
    }

    // MARK: - Moraic n

    @Test("emits plain n before consonants and syllables", arguments: [
        ("さん", "san"),
        ("あんた", "anta"),
        ("かんな", "kanna"),
    ])
    func plainMoraicN(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    @Test("uses an apostrophe before vowels", arguments: [
        ("まんいん", "man'in"),
        ("げんや", "gen'ya"),
    ])
    func apostropheBeforeVowel(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    @Test("writes doubled n before n-initial syllables", arguments: [
        ("あんない", "annai"),
        ("さんにん", "sannin"),
    ])
    func doubledN(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    /// The converter is context-free: は maps to "ha"; the particle
    /// reading ("wa") is the annotator's override.
    @Test("maps は to its historical spelling")
    func haIsContextFree() {
        #expect(KanaRomaji.romaji(fromKana: "こんにちは") == "konnichiha")
    }

    // MARK: - Display romaji

    /// The display entry layers the reading-keyed lexical spellings
    /// over the bare conversion above: greetings spell their fused
    /// particle, 抹茶 spells its established form, and everything else
    /// — a stranded sokuon included — converts as the converter does.
    @Test("display romaji layers lexical spellings over the conversion", arguments: [
        ("こんにちは", "konnichiwa"),
        ("こんばんは", "konbanwa"),
        ("まっちゃ", "matcha"),
        ("あっ", "a'"),
        ("まける", "makeru")
    ])
    func displayRomaji(reading: String, expected: String) {
        #expect(ReadingRomaji.display(reading: reading) == expected)
    }

    @Test("display romaji is nil for an empty reading")
    func displayRomajiEmptyReading() {
        #expect(ReadingRomaji.display(reading: "") == nil)
    }

    // MARK: - Historical voiced kana

    @Test("voices づ and ぢ in words", arguments: [
        ("つづり", "tsuzuri"),
        ("はなぢ", "hanaji"),
    ])
    func historicalVoicing(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    // MARK: - Legacy corpus

    @Test("matches the legacy counter/date/honorific corpus", arguments: [
        ("いっぽん", "ippon"),
        ("はっさい", "hassai"),
        ("よっか", "yokka"),
        ("はたち", "hatachi"),
        ("かあさん", "kaasan"),
        ("おかあさま", "okaasama"),
        ("おかあさん", "okaasan"),
        ("じゅっかい", "jukkai"),
        ("みっか", "mikka"),
        ("いって", "itte"),
        ("ときどき", "tokidoki"),
        ("いっち", "icchi"),
        ("はは", "haha"),
    ])
    func legacyCorpus(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    // MARK: - Unmappable input

    @Test("returns nil for empty, digit, and unmappable input", arguments: [
        ("", nil as String?),
        ("123", nil as String?),
        ("くら3ね", nil as String?),
        ("テスト漢字", nil as String?),
        ("あん漢", nil as String?),
    ])
    func unmappableInput(kana: String, expected: String?) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    // MARK: - Normalization

    @Test("composes decomposed voicing marks before mapping")
    func decomposedVoicingMark() {
        // か + combining voiced sound mark must behave like precomposed が.
        let decomposedGaku = "か\u{3099}く"

        #expect(KanaRomaji.romaji(fromKana: decomposedGaku) == "gaku")
    }

    // MARK: - Halfwidth katakana

    @Test("folds halfwidth katakana onto its fullwidth morae", arguments: [
        ("ｱｲｳｴｵ", "aiueo"),
        ("ｻｸﾗ", "sakura"),
        ("ｶﾞ", "ga"),
        ("ｯﾁ", "cchi"),
        ("ｺｰﾋｰ", "koohii"),
        ("ﾊﾟｲﾅｯﾌﾟﾙ", "painappuru"),
        ("ﾝ", "n"),
    ])
    func halfwidthKana(kana: String, expected: String) {
        #expect(KanaRomaji.romaji(fromKana: kana) == expected)
    }

    // MARK: - Gemination predicate

    @Test("reports whether the reading's first mora can take a sokuon", arguments: [
        ("か", true),
        ("ちゃ", true),
        ("ぱ", true),
        ("ｶ", true), // halfwidth, folded before the check
        ("ﾊﾟ", true),
        ("あ", false),
        ("ｱ", false),
        ("ん", false),
        ("", false),
    ])
    func geminates(kana: String, expected: Bool) {
        #expect(KanaRomaji.geminates(fromKana: kana) == expected)
    }
}
