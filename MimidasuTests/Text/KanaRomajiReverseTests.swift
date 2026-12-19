@testable import Mimidasu
import Testing

/// The romaji → kana direction the dictionary search queries with: both
/// spellings of the sibilants, sokuon, moraic `n`, the long-vowel ambiguity
/// that cannot be resolved from the letters alone, and the trailing-consonant
/// promise an IME makes (`mak` → まか…まこ).
@Suite("KanaRomaji reverse", Tier2Trait())
struct KanaRomajiReverseTests {

    // MARK: Syllables

    @Test("converts the plain rows, both directions of the sibilant split", arguments: [
        ("makeru", "まける"), ("akeru", "あける"), ("syasin", "しゃしん"),
        ("shasin", "しゃしん"), ("tsuki", "つき"), ("tuki", "つき"),
        ("zyaku", "じゃく"), ("jaku", "じゃく"), ("tya", "ちゃ"),
        ("cha", "ちゃ"),
        // The foreign and legacy spellings the forward path emits. `kana` is
        // hiragana — the katakana mirror is the caller's candidate, not the
        // converter's claim.
        ("fasuto", "ふぁすと"), ("vyu", "ゔゅ"), ("shi", "し"),
        ("wo", "を"), ("wi", "うぃ"), ("ye", "いぇ"),
        ("tsa", "つぁ"), ("kwa", "くぁ"),
        // The three-mora y-row: ya, yu, and yo each land on their own kana
        // (yoroshiku is the query that caught yo missing from the table).
        ("yama", "やま"), ("yuki", "ゆき"), ("yoji", "よじ"),
        ("yoroshiku", "よろしく")
    ])
    func plainRows(romaji: String, kana: String) {
        let conversion = KanaRomaji.convert(romaji)

        #expect(conversion?.kana == kana)
        #expect(conversion?.fullyConsumed == true)
    }

    @Test("reads the w-row's wa back, completing the line the extras only borrow")
    func waRow() throws {
        // The forward table emits わ "wa" — the romaji printed under a
        // transcript token (wakaru) must convert back or the search box goes
        // deaf to it. wi/we/wo stay in the extras; わ is the row itself.
        #expect(KanaRomaji.convert("wa")?.kana == "わ")
        let wakaru = try #require(KanaRomaji.convert("wakaru"))
        #expect(wakaru.kana == "わかる")
        #expect(wakaru.fullyConsumed)
        #expect(wakaru.trailingOnset == nil)
        #expect(KanaRomaji.convert("kawa")?.kana == "かわ")
    }

    @Test("folds the case at the boundary, so MAKERU reaches the same rows")
    func foldsCase() throws {
        let conversion = try #require(KanaRomaji.convert("MAKERU"))

        #expect(conversion.kana == "まける")
        #expect(conversion.fullyConsumed)
        #expect(conversion.trailingOnset == nil)
    }

    // MARK: Sokuon

    @Test("geminates a doubled consonant, and the digraph geminates that double nothing", arguments: [
        ("kitte", "きって"), ("sakka", "さっか"),
        // `tch` and `ssh` geminate without any doubled letter.
        ("matcha", "まっちゃ"),
        // `issyo` is いっしょ; the long reading is `issyou`.
        ("issyo", "いっしょ"), ("issyou", "いっしょう")
    ])
    func sokuon(romaji: String, kana: String) {
        let conversion = KanaRomaji.convert(romaji)

        #expect(conversion?.kana == kana)
        #expect(conversion?.fullyConsumed == true)
    }

    @Test("reads the apostrophe the forward path prints for a stranded sokuon")
    func strandedSokuonApostrophe() throws {
        // A copied display string converts whole: the apostrophe stands for
        // the っ the forward path could not geminate.
        let a = try #require(KanaRomaji.convert("a'"))
        #expect(a.kana == "あっ")
        #expect(a.fullyConsumed)
        #expect(a.trailingOnset == nil)
        #expect(a.variants.isEmpty)

        #expect(KanaRomaji.convert("o'")?.kana == "おっ")
        #expect(KanaRomaji.convert("che'")?.kana == "ちぇっ")
        #expect(KanaRomaji.convert("'")?.kana == "っ")
        #expect(KanaRomaji.convert("'a")?.kana == "っあ")
    }

    @Test("reads the rest of the apostrophes the forward path prints", arguments: [
        // Mid-word: the apostrophe stands where a sokuon stranded before a
        // vowel (まっいいか) and before ん (びゅっん).
        ("ma'iika", "まっいいか"), ("byu'n", "びゅっん"),
        ("me'ccha", "めっっちゃ"), ("a''", "あっっ"),
        // The moraic-n marker still wins after n: man'in stays まんいん.
        ("man'in", "まんいん")
    ])
    func strandedSokuonApostropheRows(romaji: String, kana: String) {
        #expect(KanaRomaji.convert(romaji)?.kana == kana)
    }

    @Test("the forward path's stranded-sokuon display strings read back")
    func strandedSokuonRoundTrip() throws {
        for kana in [
            "あっ", "おっ", "はっ", "きゃっ", "あーっ", "はっはっ", "まっいいか", "びゅっん"
        ] {
            let romaji = try #require(KanaRomaji.romaji(fromKana: kana))
            let conversion = try #require(KanaRomaji.convert(romaji))
            #expect(conversion.fullyConsumed, "\(romaji)")
            #expect(conversion.kana == kana || conversion.variants.contains(kana), "\(romaji)")
        }
    }

    @Test("keeps a Latin contraction's apostrophe as punctuation",
          arguments: [
              ("you're", "よう"), ("you've", "よう"), ("we're", "うぇ"),
              ("we've", "うぇ"), ("I've", "い"), ("o'clock", "お")
          ])
    func latinContractionApostrophe(romaji: String, kana: String) throws {
        // The forward path never prints these apostrophes, so they stay
        // leftover and the English query keeps its gloss path instead of
        // becoming a fully consumed kana prefix query.
        let conversion = try #require(KanaRomaji.convert(romaji))

        #expect(conversion.kana == kana)
        #expect(conversion.fullyConsumed == false)
        #expect(conversion.trailingOnset == nil)
    }

    @Test("rejects the apostrophe shapes the forward path never prints", arguments: [
        // A leading apostrophe before a single consonant is punctuation.
        ("'cause", nil as String?),
        // `tch` is a typed Hepburn convention; the forward path prints a
        // doubled consonant (cch), so an apostrophe before it is not the
        // converter's marker.
        ("a'tcha", "あ"),
        // An `n` that starts a な行 mora is not the moraic ん the forward path
        // prints as `n`.
        ("a'na", "あ")
    ])
    func apostropheShapesForwardNeverPrints(romaji: String, kana: String?) {
        #expect(KanaRomaji.convert(romaji)?.kana == kana)
    }

    @Test("records the display strings the copied-display promise does not cover", arguments: [
        // ん+っ prints "n'", and the n-apostrophe is the moraic-n marker: the
        // string reads back as ん and reaches its entry through the prefix scan.
        ("byun'", "びゅん"), ("gin'", "ぎん"),
        // Small ぁ/ぃ flatten in the forward path before the sokuon, so only
        // the full-size vowel can be rebuilt.
        ("yarii'", "やりいっ"), ("haa'", "はあっ")
    ])
    func apostropheResiduals(romaji: String, kana: String) {
        #expect(KanaRomaji.convert(romaji)?.kana == kana)
    }

    // MARK: Moraic n

    @Test("resolves n by what can follow it")
    func moraicN() {
        #expect(KanaRomaji.convert("man")?.kana == "まん")
        #expect(KanaRomaji.convert("mana")?.kana == "まな")
        #expect(KanaRomaji.convert("manna")?.kana == "まんな")
        #expect(KanaRomaji.convert("man'in")?.kana == "まんいん")
        #expect(KanaRomaji.convert("kanpai")?.kana == "かんぱい")
        #expect(KanaRomaji.convert("hon")?.kana == "ほん")
    }

    // MARK: Long vowels

    @Test("reads the macrons and circumflexes real IMEs accept", arguments: [
        ("tōkyō", "とうきょう", "とおきょう"),
        ("tôkyô", "とうきょう", nil as String?),
        ("kū", "くう", nil as String?),
        ("kû", "くう", nil as String?)
    ])
    func macronAndCircumflex(romaji: String, kana: String, variant: String?) throws {
        let conversion = try #require(KanaRomaji.convert(romaji))

        #expect(conversion.kana == kana)
        if let variant {
            #expect(conversion.variants.contains(variant))
        }
    }

    /// e takes the mark, so the え of せえ is the one it can stand for; the ee
    /// spelling bridges to ei, so せいふ rides beside the dash form.
    @Test("reads the ā ī ē and â ê î long vowels that used to void the whole query", arguments: [
        ("chīzu", "ちいず", ["ちーず"], true),
        ("chāhan", "ちゃあはん", ["ちゃーはん"], true),
        ("sēfu", "せえふ", ["せーふ", "せいふ"], true),
        ("chîzu", "ちいず", [], nil as Bool?),
        ("sêfu", "せえふ", [], nil as Bool?),
        ("kâ", "かあ", [], nil as Bool?),
        ("ī", "いい", [], nil as Bool?)
    ])
    func aieLongVowels(romaji: String, kana: String, contained: [String], consumed: Bool?) throws {
        let conversion = try #require(KanaRomaji.convert(romaji))

        #expect(conversion.kana == kana)
        if let consumed {
            #expect(conversion.fullyConsumed == consumed)
        }
        for variant in contained {
            #expect(conversion.variants.contains(variant), "\(romaji)")
        }
    }

    @Test("keeps both readings of an ambiguous long o, whichever way it is typed")
    func longVowelVariants() throws {
        let wapuro = try #require(KanaRomaji.convert("toukyou"))
        #expect(wapuro.kana == "とうきょう")
        // One rewrite per occurrence: `tookyou` reads both long vowels as お,
        // `toukyoo` only the second one. Neither is knowable from the letters.
        // Each reading also offers the ー forms its runs hide, so every
        // subset of {と+う→とー, きょ+う→きょー} rides along.
        #expect(wapuro.variants == [
            "とうきょお", "とうきょー", "とおきょう", "とおきょー",
            "とーきょう", "とーきょお", "とーきょー"
        ])
        let hepburn = try #require(KanaRomaji.convert("tookyou"))
        #expect(hepburn.kana == "とおきょう")
        #expect(hepburn.variants == [
            "とうきょう", "とうきょー", "とおきょお", "とおきょー",
            "とーきょう", "とーきょお", "とーきょー"
        ])
        // No `o`-row long vowel, so no alternate reading to test.
        let none = try #require(KanaRomaji.convert("man"))
        #expect(none.variants.isEmpty)
        // A spelling carrying both an `oo` and an `ou` offers both rewrites;
        // the ones that resolve to the same kana collapse.
        let both = try #require(KanaRomaji.convert("oou"))
        #expect(Set(both.variants).count == both.variants.count)
        #expect(!both.variants.contains(both.kana))
    }

    /// Hepburn `ee` and wapuro `ei` are the same long e, and neither
    /// reading can win: the word is せんせい (先生), セーフ is せえふ.
    @Test("keeps both readings of an ambiguous long e, whichever way it is typed", arguments: [
        ("sensee", "せんせえ", "せんせい"), ("sensei", "せんせい", "せんせえ")
    ])
    func longEBothReadings(romaji: String, kana: String, otherReading: String) throws {
        let conversion = try #require(KanaRomaji.convert(romaji))

        #expect(conversion.kana == kana)
        #expect(conversion.fullyConsumed)
        #expect(conversion.variants.contains(otherReading))
    }

    // MARK: Loanword digraphs

    @Test("reads the loanword digraphs whose plain keys belong to wapuro",
          arguments: [
              ("ti", "ち", "てぃ"),
              ("di", "ぢ", "でぃ"),
              ("tu", "つ", "とぅ"),
              ("du", "づ", "どぅ"),
              ("tyu", "ちゅ", "てゅ"),
              ("dyu", "ぢゅ", "でゅ"),
              ("wo", "を", "うぉ")
          ])
    func loanwordDigraphVariants(romaji: String, plain: String, loanword: String) throws {
        // The plain reading stays primary — wapuro input keeps its exact
        // answer — and the loanword reading the forward path also spells
        // rides in as a variant.
        let conversion = try #require(KanaRomaji.convert(romaji))
        #expect(conversion.kana == plain, "\(romaji)")
        #expect(conversion.variants == [loanword], "\(romaji)")
    }

    @Test("reaches the loanword spellings the transcript itself prints")
    func loanwordFlagships() throws {
        // The romaji the annotator prints under アイデンティティ must
        // convert back to a reading that mirrors onto it.
        let identity = try #require(KanaRomaji.convert("aidentiti"))
        #expect(identity.kana == "あいでんちち")
        #expect(identity.variants == ["あいでんてぃてぃ"])
        #expect(identity.fullyConsumed)

        let wookason = try #require(KanaRomaji.convert("wookason"))
        // The loanword reading rides in beside the long-vowel alternate the
        // oo↔ou machinery already offered (`wo` + `ou` → をうかそん), and the
        // loanword form's own run hides うぉーかそん (うぉーかそん mirrors to
        // ウォーカソン).
        #expect(wookason.kana == "をおかそん")
        // The loanword reading runs over the long-o alternate too, so the
        // alternate's うぉうかそん joins the set.
        #expect(wookason.variants == ["うぉうかそん", "うぉおかそん", "うぉーかそん", "をうかそん"])
    }

    @Test("keeps the wapuro reading primary where a loanword key lands", arguments: [
        ("tuki", "つき", "とぅき"), ("hati", "はち", "はてぃ"), ("duku", "づく", "どぅく")
    ])
    func wapuroStaysPrimary(romaji: String, plain: String, loanword: String) {
        let conversion = KanaRomaji.convert(romaji)

        #expect(conversion?.kana == plain)
        #expect(conversion?.variants == [loanword])
    }

    /// The geminate consumes its doubled consonant before the table sees
    /// "ti"; `n` resolves to ん before "t", which starts no な行 mora.
    /// No loanword key lands for makeru, so nothing new is offered there.
    @Test("carries the loanword pass through sokuon and moraic n", arguments: [
        ("chotti", "ちょっち", ["ちょってぃ"]), ("konti", "こんち", ["こんてぃ"]),
        ("makeru", "まける", [])
    ])
    func loanwordScannerInterplay(romaji: String, kana: String, variants: [String]) {
        let conversion = KanaRomaji.convert(romaji)

        #expect(conversion?.kana == kana)
        #expect(conversion?.variants == variants)
    }

    // MARK: Prolonged-sound mark

    @Test("hides the ー readings the forward path spells by repeating a vowel")
    func prolongedSoundVariants() throws {
        // Every subset of the two runs: each mark alone and both together.
        // The primary keeps its wapuro ち reading; the loanword reading rides
        // the variants and offers its own dash forms beside them.
        let paatii = try #require(KanaRomaji.convert("paatii"))
        #expect(paatii.kana == "ぱあちい")
        #expect(paatii.variants == [
            "ぱあちー", "ぱあてぃい", "ぱあてぃー",
            "ぱーちい", "ぱーちー", "ぱーてぃい", "ぱーてぃー"
        ])
        #expect(KanaRomaji.convert("keeki")?.variants == ["けいき", "けーき"])
        #expect(KanaRomaji.convert("koohii")?.variants.contains("こーひー") == true)
        // The ぢゅ reading of the ju spelling rides the variants with its own dash form.
        #expect(KanaRomaji.convert("juusu")?.variants == ["じゅーす", "ぢゅうす", "ぢゅーす"])
        #expect(KanaRomaji.convert("uchiagepaatii")?.variants.contains("うちあげぱーてぃー") == true)
    }

    /// e takes え and い, o takes お and う; a, i, and u take their own
    /// vowel alone. A digraph is one mora: the small kana names its vowel.
    /// っ and ん never prolong. Neither do を (no row vowel — the reason
    /// wookason never offers をーかそん even though the forward path prints
    /// `woo` for をお) or the small vowel kana.
    @Test("rewrites only the successors each mora's mark can stand for", arguments: [
        ("けい", ["けー"]), ("こお", ["こー"]), ("こう", ["こー"]),
        ("あい", []), ("ちゅう", ["ちゅー"]),
        ("きょう", ["きょー"]), ("てぃい", ["てぃー"]),
        ("まんう", []), ("うっう", []), ("をお", []), ("ぁ", [])
    ])
    func prolongedSuccessorDiscipline(kana: String, expected: [String]) {
        #expect(KanaRomaji.prolongedSoundVariants(of: kana) == expected)
    }

    @Test("more than four prolonged runs offer singles plus the full set only")
    func prolongedRunCap() {
        #expect(KanaRomaji.prolongedSoundVariants(of: "おおおおおお").count == 6)
    }

    // MARK: Script-switch probes

    @Test("issues both script directions at every position past the first")
    func scriptSwitchProbes() {
        #expect(KanaRomaji.scriptSwitchProbes(of: "たべる") == ["たベ", "タべ", "たべル", "タベる"])
        // The dash form's probes align with the marked reading: the mark is
        // script-neutral, so the mirrored head carries the ー across.
        #expect(KanaRomaji.scriptSwitchProbes(of: "あぱーとあらし").contains("アパートあ"))
        #expect(KanaRomaji.scriptSwitchProbes(of: "こーひー").contains("コーヒー"))
        // A mixed reading is reached from its own hiragana spelling's form:
        // hiragana head, katakana at the switch.
        #expect(KanaRomaji.scriptSwitchProbes(of: "うべふろんてぃあだいがく").contains("うべフ"))
    }

    /// All-katakana readings are already covered by the whole-string
    /// mirror; a mixed head matches nothing; one scalar has no position
    /// past the first.
    @Test("kanji-bearing, katakana, and too-short forms issue nothing", arguments: [
        "アパート", "負ける", "か", ""
    ])
    func scriptSwitchGuards(kana: String) {
        #expect(KanaRomaji.scriptSwitchProbes(of: kana).isEmpty)
    }

    // MARK: IME rows

    @Test("reads the c row the Japanese IMEs spell, with ci and ce as し and せ", arguments: [
        ("ca", "か"), ("ci", "し"), ("cu", "く"),
        ("ce", "せ"), ("co", "こ"),
        // The digraph still wins over the bare consonant: chi is ち, not c + hi.
        ("chi", "ち"), ("koca", "こか"), ("ice", "いせ")
    ])
    func cRow(romaji: String, kana: String) {
        let conversion = KanaRomaji.convert(romaji)

        #expect(conversion?.kana == kana)
        #expect(conversion?.fullyConsumed == true)
    }

    @Test("reads the l row as the small vowel kana", arguments: [
        ("la", "ぁ"), ("li", "ぃ"), ("lu", "ぅ"), ("le", "ぇ"), ("lo", "ぉ")
    ])
    func lRow(romaji: String, kana: String) {
        #expect(KanaRomaji.convert(romaji)?.kana == kana)
    }

    @Test("a lone small vowel offers nothing beside itself")
    func lRowStandaloneHasNoVariants() {
        #expect(KanaRomaji.convert("la")?.variants.isEmpty == true)
    }

    @Test("reads the x small kana, with xu as ぅ and the y-digraphs as small ゃゅょ", arguments: [
        ("xa", "ぁ"), ("xi", "ぃ"), ("xu", "ぅ"),
        ("xe", "ぇ"), ("xo", "ぉ"), ("xya", "ゃ"),
        ("xyu", "ゅ"), ("xyo", "ょ")
    ])
    func xSmallKana(romaji: String, kana: String) {
        #expect(KanaRomaji.convert(romaji)?.kana == kana)
    }
}

// MARK: - Onset expansions

extension KanaRomajiReverseTests {

    // What a consonant promise is worth is exactly what the syllable tables
    // can read back, so the onset contract is pinned beside them here.

    @Test("promises a c, l, or x onset the way it promises k")
    func cAndLOnsets() throws {
        let koc = try #require(KanaRomaji.convert("koc"))
        #expect(koc.kana == "こ")
        #expect(koc.fullyConsumed == false)
        #expect(koc.trailingOnset == "c")
        #expect(KanaRomaji.onsetExpansions("c") == ["か", "し", "く", "せ", "こ"])
        #expect(KanaRomaji.onsetExpansions("l") == ["ぁ", "ぃ", "ぅ", "ぇ", "ぉ"])
        // `x` promises the same small vowels as `l`; `xy` the small ゃゅょ.
        #expect(KanaRomaji.onsetExpansions("x") == ["ぁ", "ぃ", "ぅ", "ぇ", "ぉ"])
        #expect(KanaRomaji.onsetExpansions("xy") == ["ゃ", "ゅ", "ょ"])
        let box = try #require(KanaRomaji.convert("box"))
        #expect(box.kana == "ぼ")
        #expect(box.fullyConsumed == false)
        #expect(box.trailingOnset == "x")
        let dol = try #require(KanaRomaji.convert("dol"))
        #expect(dol.kana == "ど")
        #expect(dol.fullyConsumed == false)
        #expect(dol.trailingOnset == "l")
        // A lone consonant converts nothing, c and l included.
        #expect(KanaRomaji.convert("c") == nil)
        #expect(KanaRomaji.convert("l") == nil)
    }

    @Test("promises the w row's historical morae and the ゔ y-digraph")
    func wAndVYOnsets() throws {
        // `w` was already a promise, but it answered わ alone: wi, we and wo
        // are real keys — the kana the forward path prints under them — so the
        // typed onset can land any of the four.
        #expect(KanaRomaji.onsetExpansions("w") == ["わ", "ゐ", "ゑ", "を"])
        // `vy` promised nothing at all, although vya/vyu/vyo are keys the
        // forward path prints (ゔゅ → "vyu"), so typing `vy` dropped morae it
        // could name — the same gap the c/l/x rows had.
        #expect(KanaRomaji.onsetExpansions("vy") == ["ゔゃ", "ゔゅ", "ゔょ"])
        let kovy = try #require(KanaRomaji.convert("kovy"))
        #expect(kovy.kana == "こ")
        #expect(kovy.fullyConsumed == false)
        #expect(kovy.trailingOnset == "vy")
    }

    @Test("expands a plain consonant into its row's five morae", arguments: [
        ("k", ["か", "き", "く", "け", "こ"]), ("s", ["さ", "し", "す", "せ", "そ"]),
        ("n", ["な", "に", "ぬ", "ね", "の"]), ("t", ["た", "ち", "つ", "て", "と"]),
        ("y", ["や", "ゆ", "よ"]),
        // Case folds, like the rest of the converter.
        ("K", ["か", "き", "く", "け", "こ"])
    ])
    func plainOnsetExpansions(onset: String, expected: [String]) {
        #expect(KanaRomaji.onsetExpansions(onset) == expected)
    }

    @Test("expands a digraph onset into its digraph set, never the bare kana", arguments: [
        ("sh", ["しゃ", "しゅ", "しぇ", "しょ"]), ("ch", ["ちゃ", "ちゅ", "ちぇ", "ちょ"]),
        ("j", ["じゃ", "じゅ", "じぇ", "じょ"]), ("ky", ["きゃ", "きゅ", "きょ"]),
        ("ts", ["つ", "つぁ", "つぃ", "つぇ", "つぉ"])
    ])
    func digraphOnsetExpansions(onset: String, expected: [String]) {
        #expect(KanaRomaji.onsetExpansions(onset) == expected)
    }

    @Test("carries the sokuon through a geminating expansion", arguments: [
        ("kk", ["っか", "っき", "っく", "っけ", "っこ"]),
        ("tch", ["っちゃ", "っちゅ", "っちぇ", "っちょ"]),
        ("ssh", ["っしゃ", "っしゅ", "っしぇ", "っしょ"]),
        // `nn` is moraic, not a geminate.
        ("nn", []),
        // Neither is an unknown cluster, an empty onset, or a lone consonant.
        ("", []), ("q", [])
    ])
    func sokuonOnsetExpansions(onset: String, expected: [String]) {
        #expect(KanaRomaji.onsetExpansions(onset) == expected)
    }

    // MARK: Partial input

    @Test("stops at an unfinished consonant and names it")
    func trailingOnset() throws {
        let mak = try #require(KanaRomaji.convert("mak"))
        #expect(mak.kana == "ま")
        #expect(mak.fullyConsumed == false)
        #expect(mak.trailingOnset == "k")
        #expect(mak.typedScalarCount == 1)

        let mosh = try #require(KanaRomaji.convert("mosh"))
        #expect(mosh.kana == "も")
        #expect(mosh.trailingOnset == "sh")

        // A doubled consonant at the end is one geminate plus a promise: the
        // scanner consumes the pair as っ and stops on the second letter, which
        // is the onset the expansion then reads.
        let makk = try #require(KanaRomaji.convert("makk"))
        #expect(makk.kana == "まっ")
        #expect(makk.trailingOnset == "k")
        #expect(makk.fullyConsumed == false)

        // `n` and `nn` are complete moras — the scan never leaves them over.
        #expect(KanaRomaji.convert("man")?.fullyConsumed == true)
        #expect(KanaRomaji.convert("makun")?.kana == "まくん")
        #expect(KanaRomaji.convert("makun")?.fullyConsumed == true)
    }

    @Test("drops a trailing character that cannot start a mora, keeping the prefix")
    func invalidTrailingCharacter() throws {
        // `q` starts no mora and no onset, so the leftover is noise. (`x`
        // became a legal promise when the small-kana rows moved in — `max`
        // now names an onset.)
        let moq = try #require(KanaRomaji.convert("moq"))

        #expect(moq.kana == "も")
        #expect(moq.trailingOnset == nil)
        #expect(moq.fullyConsumed == false)
    }

    @Test("a leftover that is not a whole onset promises nothing",
          arguments: zip(["best", "test", "ith"], ["べ", "て", "い"]))
    func noTruncatedOnsetPromise(romaji: String, kana: String) throws {
        // The scan still converts what it can — `best` reads べ — but `st` is
        // not an onset, and truncating it to the legal `s` promised さしすせそ
        // to a query that was never romaji. The word is spelled `besuto`, which
        // consumes whole. `th` is the same shape: no key, no onset.
        let partial = try #require(KanaRomaji.convert(romaji))

        #expect(partial.kana == kana)
        #expect(partial.fullyConsumed == false)
        #expect(partial.trailingOnset == nil)
    }

    /// An English spelling is not a romaji stem: `sq` and `th` are not
    /// onsets, so there is no kana to return and no promise to name.
    @Test("converts nothing at all when nothing converts", arguments: [
        "mk", "", "x", "squid", "th"
    ])
    func nothingConverts(romaji: String) {
        #expect(KanaRomaji.convert(romaji) == nil)
    }

    // MARK: Katakana mirror

    @Test("mirrors the paired hiragana range to katakana", arguments: [
        ("まける", "マケル"), ("ゃ", "ャ"), ("ゔ", "ヴ"), ("", "")
    ])
    func katakanaMirror(input: String, expected: String) {
        #expect(KanaRomaji.katakanaMirror(input) == expected)
    }

    /// 0x309B (゛) and 0x309C (゜) sit *inside* the hiragana block but have no
    /// katakana counterpart; a block-wide +0x60 would map them onto ・ (0x30FB)
    /// and turn a decomposed か゛ into garbage the dictionary never stores.
    /// Kanji passes through; the kana around it is still mirrored — which is
    /// why `writingVariants(of:)` only mirrors a pure-kana spelling. The
    /// prolonged-sound mark, the middle dot, and Latin pass through.
    @Test("leaves every scalar outside the paired range untouched", arguments: [
        ("か\u{309B}", "カ\u{309B}"), ("\u{309C}", "゜"), ("負ける", "負ケル"),
        ("コー", "コー"), ("・", "・"), ("a1 ", "a1 ")
    ])
    func mirrorPassthrough(input: String, expected: String) {
        #expect(KanaRomaji.katakanaMirror(input) == expected)
    }
}
