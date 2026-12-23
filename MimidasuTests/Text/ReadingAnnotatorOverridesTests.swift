@testable import Mimidasu
import Testing

// MARK: - Whole-surface reading overrides

/// The numeral-fusion path reaches the shared annotation pipeline, so the
/// whole-surface overrides apply to a fused segment as they always did to a
/// whole token. The cases up top read surfaces the fusion manufactures
/// (二役 would be にやく), so they fail outright if the fused segments stop
/// consulting the table; the dataset-divergent section pins the same table
/// on plain tokens, and the guards at the bottom pin the counters the table
/// must leave alone.
@Suite("ReadingAnnotator numeral overrides", Tier2Trait())
struct ReadingAnnotatorOverridesTests {

    // MARK: - Whole-surface overrides reached from the fusion path

    @Test("reads a bound-form numeral with its stem, not the cardinal the fusion manufactures (二役 → futayaku)",
          arguments: [
              (["二", "役"], ["に", "やく"], "二役", "futayaku", "ふたやく"),
              (["一", "重"], ["いち", "じゅう"], "一重", "hitoe", "ひとえ"),
              (["八", "重"], ["はち", "じゅう"], "八重", "yae", "やえ"),
              (["五", "重"], ["ご", "じゅう"], "五重", "itsue", "いつえ"),
              (["七", "重"], ["なな", "じゅう"], "七重", "nanae", "ななえ"),
              (["百", "重"], ["ひゃく", "じゅう"], "百重", "momoe", "ももえ"),
              (["千", "重"], ["せん", "じゅう"], "千重", "chie", "ちえ"),
              (["二", "手"], ["に", "て"], "二手", "futate", "ふたて"),
              (["一", "桁"], ["いち", "けた"], "一桁", "hitoketa", "ひとけた"),
              (["二", "桁"], ["に", "けた"], "二桁", "futaketa", "ふたけた"),
              (["一", "揃い"], ["いち", "そろい"], "一揃い", "hitosoroi", "ひとそろい"),
              (["二", "束"], ["に", "たば"], "二束", "futataba", "ふたたば"),
              (["四", "本"], ["よん", "ほん"], "四本", "yonhon", "よんほん"),
              (["一", "粒"], ["いち", "つぶ"], "一粒", "hitotsubu", "ひとつぶ"),
              (["一", "房"], ["いち", "ぼう"], "一房", "hitofusa", "ひとふさ"),
              (["一", "組"], ["いち", "くみ"], "一組", "hitokumi", "ひとくみ"),
              (["一", "棟"], ["いち", "むね"], "一棟", "hitomune", "ひとむね"),
              (["一", "袋"], ["いち", "ふくろ"], "一袋", "hitofukuro", "ひとふくろ"),
              (["一", "箱"], ["いち", "はこ"], "一箱", "hitohako", "ひとはこ"),
              (["二", "組"], ["に", "くみ"], "二組", "futakumi", "ふたくみ"),
              (["二", "粒"], ["に", "つぶ"], "二粒", "futatsubu", "ふたつぶ"),
              (["二", "晩"], ["に", "ばん"], "二晩", "futaban", "ふたばん"),
              (["二", "方"], ["に", "ぽう"], "二方", "futakata", "ふたかた"),
              (["一", "仕事"], ["いち", "しごと"], "一仕事", "hitoshigoto", "ひとしごと"),
              (["一", "働き"], ["いち", "はたらき"], "一働き", "hitohataraki", "ひとはたらき"),
              (["一", "儲け"], ["いち", "もうけ"], "一儲け", "hitomouke", "ひともうけ"),
              (["一", "分別"], ["いち", "ふんべつ"], "一分別", "hitofunbetsu", "ひとふんべつ"),
              (["一", "切り"], ["いち", "ぎり"], "一切り", "hitokiri", "ひときり"),
              (["一", "切れ"], ["いち", "きれ"], "一切れ", "hitokire", "ひときれ"),
              (["一", "吹き"], ["いち", "ふき"], "一吹き", "hitofuki", "ひとふき"),
              (["一", "呼吸"], ["いち", "こきゅう"], "一呼吸", "hitokokyuu", "ひとこきゅう"),
              (["一", "回り"], ["いち", "まわり"], "一回り", "hitomawari", "ひとまわり"),
              (["一", "晩"], ["いち", "ばん"], "一晩", "hitoban", "ひとばん"),
              (["一", "太刀"], ["いち", "たち"], "一太刀", "hitotachi", "ひとたち"),
              (["一", "家族"], ["いち", "かぞく"], "一家族", "hitokazoku", "ひとかぞく"),
              (["一", "寝入り"], ["いち", "ねいり"], "一寝入り", "hitoneiri", "ひとねいり"),
              (["一", "工夫"], ["いち", "くふう"], "一工夫", "hitokufuu", "ひとくふう"),
              (["一", "思い"], ["いち", "おもい"], "一思い", "hitoomoi", "ひとおもい"),
              (["一", "悶着"], ["いち", "もんちゃく"], "一悶着", "hitomonchaku", "ひともんちゃく"),
              (["一", "手間"], ["いち", "てま"], "一手間", "hitotema", "ひとてま"),
              (["一", "折り"], ["いち", "おり"], "一折り", "hitoori", "ひとおり"),
              (["一", "括り"], ["いち", "くくり"], "一括り", "hitokukuri", "ひとくくり"),
              (["一", "振り"], ["いち", "ふり"], "一振り", "hitofuri", "ひとふり"),
              (["一", "掴み"], ["いち", "つかみ"], "一掴み", "hitotsukami", "ひとつかみ"),
              (["一", "握り"], ["いち", "にぎり"], "一握り", "hitonigiri", "ひとにぎり"),
              (["一", "渡り"], ["いち", "わたり"], "一渡り", "hitowatari", "ひとわたり"),
              (["一", "溜まり"], ["いち", "たまり"], "一溜まり", "hitotamari", "ひとたまり"),
              (["一", "稼ぎ"], ["いち", "かせぎ"], "一稼ぎ", "hitokasegi", "ひとかせぎ"),
              (["一", "突き"], ["いち", "つき"], "一突き", "hitotsuki", "ひとつき"),
              (["一", "結び"], ["いち", "むすび"], "一結び", "hitomusubi", "ひとむすび"),
              (["一", "続き"], ["いち", "つづき"], "一続き", "hitotsuzuki", "ひとつづき"),
              (["一", "群れ"], ["いち", "むれ"], "一群れ", "hitomure", "ひとむれ"),
              (["一", "芝居"], ["いち", "しばい"], "一芝居", "hitoshibai", "ひとしばい"),
              (["一", "財産"], ["いち", "ざいさん"], "一財産", "hitozaisan", "ひとざいさん"),
              (["一", "踏ん張り"], ["いち", "ふんばり"], "一踏ん張り", "hitofunbari", "ひとふんばり"),
              (["一", "蹴り"], ["いち", "けり"], "一蹴り", "hitokeri", "ひとけり"),
              (["一", "通り"], ["いち", "とおり"], "一通り", "hitotoori", "ひととおり"),
              (["一", "重ね"], ["いち", "かさね"], "一重ね", "hitokasane", "ひとかさね"),
              (["一", "風呂"], ["いち", "ふろ"], "一風呂", "hitofuro", "ひとふろ"),
              (["一飛び"], ["ひとっとび"], "一飛び", "hitotobi", "ひととび"),
              (["一", "飲み"], ["いち", "のみ"], "一飲み", "hitonomi", "ひとのみ"),
              (["七", "五", "三"], ["なな", "ご", "さん"], "七五三", "shichigosan", "しちごさん"),
              (["七転八倒"], ["しちてんはっとう"], "七転八倒", "shichitenbattou", "しちてんばっとう"),
              (["三", "つ折り"], ["さん", "つおり"], "三つ折り", "mitsuori", "みつおり"),
              (["三", "毛"], ["さん", "もう"], "三毛", "mike", "みけ"),
              (["三", "筋"], ["さん", "すじ"], "三筋", "misuji", "みすじ"),
              (["二", "つ折り"], ["に", "つおり"], "二つ折り", "futatsuori", "ふたつおり"),
              (["二", "人組"], ["に", "にんぐみ"], "二人組", "futarigumi", "ふたりぐみ"),
              (["二", "回り"], ["に", "まわり"], "二回り", "futamawari", "ふたまわり"),
              (["二", "昔"], ["に", "むかし"], "二昔", "futamukashi", "ふたむかし"),
              (["二", "結び"], ["に", "むすび"], "二結び", "futamusubi", "ふたむすび"),
              (["二", "通り"], ["に", "とおり"], "二通り", "futatoori", "ふたとおり"),
              (["八", "百", "比丘尼"], ["はち", "ひゃく", "びくに"], "八百比丘尼", "yaobikuni", "やおびくに"),
              (["千", "切る"], ["せん", "きる"], "千切る", "chigiru", "ちぎる"),
              (["千", "切れる"], ["せん", "きれる"], "千切れる", "chigireru", "ちぎれる"),
              (["四", "つ折り"], ["よん", "つおり"], "四つ折り", "yotsuori", "よつおり"),
              (["四", "人組"], ["よん", "にんぐみ"], "四人組", "yoningumi", "よにんぐみ"),
              (["四", "年"], ["よん", "ねん"], "四年", "yonen", "よねん"),
              (["四", "年生"], ["よん", "ねんせい"], "四年生", "yonensei", "よねんせい"),
              (["四", "桁"], ["よん", "けた"], "四桁", "yoketa", "よけた"),
              (["四", "次元"], ["よん", "じげん"], "四次元", "yojigen", "よじげん"),
              (["四", "駆"], ["よん", "か"], "四駆", "yonku", "よんく"),
              (["四", "七", "抜き"], ["よん", "なな", "ぬき"], "四七抜き", "yonanuki", "よなぬき")
          ])
    func boundFormNumerals(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("reads the lexical numeral stems no bare counter takes (七輪 → shichirin, 六社 → rokusha)",
          arguments: [
              (["七", "輪"], ["なな", "りん"], "七輪", "shichirin", "しちりん"),
              (["六", "社"], ["ろく", "しゃ"], "六社", "rokusha", "ろくしゃ")
          ])
    func lexicalNumeralStems(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("reads the N00 hundreds, which are lexical rather than phonological (三百 → sanbyaku)",
          arguments: [
              (["三", "百"], ["さん", "ひゃく"], "三百", "sanbyaku", "さんびゃく"),
              (["六", "百"], ["ろく", "ひゃく"], "六百", "roppyaku", "ろっぴゃく"),
              (["八", "百"], ["はち", "ひゃく"], "八百", "happyaku", "はっぴゃく"),
              (["六", "百", "間"], ["ろく", "ひゃく", "けん"], "六百間", "roppyakken", "ろっぴゃっけん"),
              (["六", "百", "六", "号"], ["ろく", "ひゃく", "ろく", "ごう"], "六百六号",
               "roppyakurokugou", "ろっぴゃくろくごう")
          ])
    func n00Hundreds(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    // MARK: - Forced counters and the 六 exception

    @Test("forces the counter reading where the tokenizer gives the noun (一挺 → icchou, not てい)",
          arguments: [
              (["一", "挺"], ["いち", "てい"], "一挺", "icchou", "いっちょう"),
              (["八", "挺"], ["はち", "てい"], "八挺", "hacchou", "はっちょう"),
              (["一", "束"], ["いち", "たば"], "一束", "issoku", "いっそく"),
              (["一", "握"], ["いち", "にぎ"], "一握", "ichiaku", "いちあく")
          ])
    func forcedCounterReading(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("does not geminate 六 before the し-row (六種 → rokushu, not rosshu)",
          arguments: [
              (["六", "種"], ["ろく", "しゅ"], "六種", "rokushu", "ろくしゅ"),
              (["六", "処"], ["ろく", "しょ"], "六処", "rokusho", "ろくしょ"),
              (["六", "尺"], ["ろく", "しゃく"], "六尺", "rokushaku", "ろくしゃく"),
              (["六", "信"], ["ろく", "しん"], "六信", "rokushin", "ろくしん")
          ])
    func rokuShiRow(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("still geminates 六 before しゅう, which the し-row exception must not swallow (六週 → rosshuu)")
    func rokuShuuStillGeminates() throws {
        let annotator = makeAnnotator(tokens(
            ["六", "週"], readings: ["ろく", "しゅう"]
        ))

        let segments = try #require(annotator.segments(for: "六週"))

        #expect(describe(segments) == [["六週", "rosshuu", "ろっしゅう"]])
    }

    /// 六者 shares its しゃ reading with 六社 but does geminate, so it is the
    /// case that keeps `rokuException`'s list from widening to cover しゃ.
    @Test("geminates 六 before 者 on the しゃ reading 六社 is exempt from (六者 → rossha)")
    func rokuShaStillGeminates() throws {
        let annotator = makeAnnotator(tokens(
            ["六", "者"], readings: ["ろく", "しゃ"]
        ))

        let segments = try #require(annotator.segments(for: "六者"))

        #expect(describe(segments) == [["六者", "rossha", "ろっしゃ"]])
    }

    /// 旬's token reading is the noun しゅん; the counter is じゅん. `じ` is not
    /// a geminable onset, so plain fusion already avoids the っ the sh-row
    /// readings needed a carve-out for.
    @Test("forces the counter reading where the tokenizer gives the noun (六旬 → rokujun, not rosshun)")
    func rokuShunCounterReading() throws {
        let annotator = makeAnnotator(tokens(
            ["六", "旬"], readings: ["ろく", "しゅん"]
        ))

        let segments = try #require(annotator.segments(for: "六旬"))

        #expect(describe(segments) == [["六旬", "rokujun", "ろくじゅん"]])
    }

    /// 十重 is deliberately *not* overridden: とえ is JMDict's only reading, but
    /// it is a non-default one and the bound form is rarer than the compounds
    /// じゅうじゅう (十重禁戒) that a key here would break.
    @Test("leaves 重 on the cardinal reading the compounds need (十重 → juujuu, not toe)")
    func juujuuCompoundIntact() throws {
        let annotator = makeAnnotator(tokens(
            ["十", "重"], readings: ["じゅう", "じゅう"]
        ))

        let segments = try #require(annotator.segments(for: "十重"))

        #expect(describe(segments) == [["十重", "juujuu", "じゅうじゅう"]])
    }

    // MARK: - Override lookup key normalization

    @Test("folds the ASR's spacing out of the override lookup (二 役 → futayaku, not にやく)")
    func overrideSurvivesASRSpacing() throws {
        let annotator = makeAnnotator(spacedTokens(
            ["二", "役"], readings: ["に", "やく"]
        ))

        let segments = try #require(annotator.segments(for: "二 役"))

        #expect(describe(segments) == [["二 役", "futayaku", "ふたやく"]])
    }

    @Test("folds the ASR's digit width out of the override lookup (1桁 → hitoketa, not いっけ)")
    func overrideSurvivesDigitWidth() throws {
        let annotator = makeAnnotator(tokens(
            ["1", "桁"], readings: [nil, "けた"]
        ))

        let segments = try #require(annotator.segments(for: "1桁"))

        #expect(describe(segments) == [["1桁", "hitoketa", "ひとけた"]])
    }

    /// Includes the existing `3毛` → `三毛` fold so the kept 三毛 override's
    /// leading-digit quantity behavior stays explicit.
    @Test("folds leading ASR digits for the added overrides",
          arguments: [
              ("4年", "yonen", "よねん"),
              ("4桁", "yoketa", "よけた"),
              ("2人組", "futarigumi", "ふたりぐみ"),
              ("1晩", "hitoban", "ひとばん"),
              ("2回り", "futamawari", "ふたまわり"),
              ("4駆", "yonku", "よんく"),
              ("3毛", "mike", "みけ"),
              ("３毛", "mike", "みけ")
          ])
    func foldedLeadingDigitOverrides(
        input: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens([input], readings: ["もとのよみ"]))

        let segments = try #require(annotator.segments(for: input))

        #expect(describe(segments) == [[input, romaji, furigana]])
    }

    @Test("normalizes a fullwidth digit run behind a gap too (１ 桁 → hitoketa)")
    func fullwidthRunFoldsIntoTheOverrideKey() throws {
        let annotator = makeAnnotator(spacedTokens(
            ["１", "桁"], readings: ["いち", "けた"]
        ))

        let segments = try #require(annotator.segments(for: "１ 桁"))

        #expect(describe(segments) == [["１ 桁", "hitoketa", "ひとけた"]])
    }

    // MARK: - Guards

    @Test("leaves counters the fusion already read correctly untouched (十本/十歳/三回/九日/一人前)",
          arguments: [
              (["十", "本"], ["じゅう", "ほん"], "十本", "juppon", "じゅっぽん"),
              (["十", "歳"], ["じゅう", "さい"], "十歳", "jussai", "じゅっさい"),
              (["三", "回"], ["さん", "かい"], "三回", "sankai", "さんかい"),
              (["九", "日"], ["きゅう", "にち"], "九日", "kokonoka", "ここのか"),
              (["一", "人前"], ["いち", "にんまえ"], "一人前", "ichininmae", "いちにんまえ")
          ])
    func correctCountersUnchanged(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("leaves the readings rejected for a competing sense at the counter (二間 → niken, 一皿 → issara)",
          arguments: [
              (["二", "間"], ["に", "けん"], "二間", "niken", "にけん"),
              (["一", "皿"], ["いち", "さら"], "一皿", "issara", "いっさら")
          ])
    func rejectedSurfacesKeepTheCounterReading(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    @Test("keeps 四百/一百 outside the N00 irregularity (よんひゃく/いちひゃく, not …びゃく)",
          arguments: [
              (["四", "百"], ["よん", "ひゃく"], "四百", "yonhyaku", "よんひゃく"),
              (["一", "百"], ["いち", "ひゃく"], "一百", "ichihyaku", "いちひゃく")
          ])
    func plainHundredsUnchanged(
        surfaces: [String], readings: [String], text: String, romaji: String, furigana: String
    ) throws {
        let annotator = makeAnnotator(tokens(surfaces, readings: readings))

        let segments = try #require(annotator.segments(for: text))

        #expect(describe(segments) == [[text, romaji, furigana]])
    }

    // MARK: - Dataset-divergent readings

    /// The lexicon's only bare-改 row reads アラタメ, but the dictionary lists
    /// the writing only under かい — the reading the lookup popup shows. The
    /// override keeps the ruby on the dictionary's side of the disagreement.
    @Test("reads the bare 改 the dictionary's writing implies, not the lexicon's noun row (改 → kai, not aratame)")
    func bareKaiReadsTheDictionaryWriting() throws {
        let annotator = makeAnnotator(tokens(["改"], readings: ["あらため"]))

        let segments = try #require(annotator.segments(for: "改"))

        #expect(describe(segments) == [["改", "kai", "かい"]])
    }

    /// The key is the whole surface, so the word the lexicon's あらため row
    /// actually spells — 改め — keeps its reading.
    @Test("leaves 改め on the reading the lexicon and dictionary agree on (改め → aratame)")
    func aratameWordKeepsItsReading() throws {
        let annotator = makeAnnotator(tokens(["改め"], readings: ["あらため"]))

        let segments = try #require(annotator.segments(for: "改め"))

        #expect(describe(segments) == [["改め", "aratame", "あらため"]])
    }

    /// ASR output spaces words out, and the override is per-segment — the
    /// neighbor's segment and the gap run don't dilute the bare 改's reading.
    @Test("reads a spaced bare 改 through the same override (改 賊 → kai + zoku)")
    func spacedBareKaiReadsTheDictionaryWriting() throws {
        let annotator = makeAnnotator(spacedTokens(
            ["改", "賊"], readings: ["あらため", "ぞく"]
        ))

        let segments = try #require(annotator.segments(for: "改 賊"))

        #expect(describe(segments) == [
            ["改", "kai", "かい"], [" ", " ", nil], ["賊", "zoku", "ぞく"]
        ])
    }

    /// The lexicon's only 明後日 row reads みょうごにち, but the dictionary
    /// lists the writing first under あさって — the reading the lookup popup
    /// shows. The override keeps the ruby on the dictionary's side of the
    /// disagreement.
    @Test("reads 明後日 the way the dictionary popup does, not the lexicon's formal row (明後日 → asatte, not myougonichi)")
    func bareAsatteReadsTheDictionaryWriting() throws {
        let annotator = makeAnnotator(tokens(["明後日"], readings: ["みょうごにち"]))

        let segments = try #require(annotator.segments(for: "明後日"))

        #expect(describe(segments) == [["明後日", "asatte", "あさって"]])
    }

    /// In a sentence the same override applies per segment, so the
    /// neighboring particles keep their own readings.
    @Test("reads 明後日 as asatte inside a sentence (明後日からの → asatte + kara + no)")
    func asatteInSentenceReadsTheDictionaryWriting() throws {
        let annotator = makeAnnotator(tokens(
            ["明後日", "から", "の"], readings: ["みょうごにち", "から", "の"]
        ))

        let segments = try #require(annotator.segments(for: "明後日からの"))

        #expect(describe(segments) == [
            ["明後日", "asatte", "あさって"], ["から", "kara", nil], ["の", "no", nil]
        ])
    }

    /// The lexicon has no 初見 row: it splits the prefix 初(はつ) from the
    /// verb stem 見(み), so the halves' mechanical readings say はつみ
    /// while the dictionary's common noun — the popup's first entry — is
    /// しょけん. The pair fusion manufactures the whole surface the
    /// override keys on, so the ruby and romaji land on しょけん.
    @Test("fuses the split 初+見 pair onto the dictionary reading (初見すぎた → shoken sugita, not hatsu mi sugita)")
    func splitShokenFusesOntoTheDictionaryReading() throws {
        let annotator = makeAnnotator(tokens(
            ["初", "見", "すぎ", "た"], readings: ["はつ", "み", "すぎ", "た"]
        ))

        let segments = try #require(annotator.segments(for: "初見すぎた"))

        #expect(describe(segments) == [
            ["初見", "shoken", "しょけん"], ["すぎ", "sugi", nil], ["た", "ta", nil]
        ])
        // A manufactured segment: neither half's lexicon row is the fused
        // word's row, so no lemma rides along for the tap fallback.
        #expect(segments.first?.lemma == nil)
    }

    /// ASR output spaces words out; the whitespace gap folds into the
    /// fused surface and the override still matches with it folded away.
    @Test("fuses a spaced 初+見 pair onto the dictionary reading (初 見 → shoken)")
    func spacedShokenFusesOntoTheDictionaryReading() throws {
        let annotator = makeAnnotator(spacedTokens(
            ["初", "見"], readings: ["はつ", "み"]
        ))

        let segments = try #require(annotator.segments(for: "初 見"))

        #expect(describe(segments) == [["初 見", "shoken", "しょけん"]])
    }

    /// A non-whitespace span between the halves means two words, not one
    /// split word — the fusion must leave them (and their readings) alone.
    @Test("a punctuation span between 初 and 見 blocks the fusion (初、見 stays split)")
    func punctuatedShokenStaysSplit() throws {
        let annotator = makeAnnotator(tokens(
            ["初", "、", "見"], readings: ["はつ", nil, "み"]
        ))

        let segments = try #require(annotator.segments(for: "初、見"))

        #expect(describe(segments) == [
            ["初", "hatsu", "はつ"], ["、", "、", nil], ["見", "mi", "み"]
        ])
    }

    /// Iteration stops at the first pair with no table entry: a productive
    /// 初+stem compound the lexicon also splits keeps its mechanical
    /// reading instead of being swept into a fusion.
    @Test("a split pair with no table entry keeps its mechanical reading (初笑い → hatsu warai)")
    func splitPairWithoutEntryStaysMechanical() throws {
        let annotator = makeAnnotator(tokens(
            ["初", "笑い"], readings: ["はつ", "わらい"]
        ))

        let segments = try #require(annotator.segments(for: "初笑い"))

        #expect(describe(segments) == [
            ["初", "hatsu", "はつ"], ["笑い", "warai", "わらい"]
        ])
    }
}
