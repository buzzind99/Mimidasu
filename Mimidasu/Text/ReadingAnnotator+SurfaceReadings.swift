// MARK: - Whole-surface reading overrides

/// The reading overrides keyed by the *written form* of a surface, and
/// the key normalization that makes them reachable when the ASR writes
/// the same word differently — spaced out, or in digits where the table
/// is keyed in kanji.
extension ReadingAnnotator {
    /// Whole-surface reading overrides, keyed by the written form: 一日 is a
    /// single dictionary token whose first reading is the date ついたち, but
    /// transcripts mean the duration word いちにち — the date reading stays
    /// with the digit form (1日 → ついたち, `digitDateReadings`). The
    /// standalone 笑 noun reads えみ, but transcripts mean the laughter わら
    /// (net-slang 笑, and ASR fragments like 笑てない that tokenize 笑
    /// standalone). The lexicon's 辺(あたり) entry wins after この, but
    /// あたり is the written 辺り — the bare surface reads へん.
    ///
    /// Also every numeral-prefixed compound the fusion manufactures the wrong
    /// reading for. All three emitters reach this table — the plain token, the
    /// fusion, and the fragmentation pass — so it corrects a fused segment and a
    /// whole token alike. The fusion's `日` branch opts out explicitly via
    /// `annotatedFields(overridingSurface:)`; 年/人 are protected only by no key
    /// happening to match them, so a future 一-prefixed entry would outrank them.
    private static let surfaceReadings = [
        "一日": "いちにち", "笑": "わら", "辺": "へん",
        // The lexicon's only bare-改 row is the literary noun あらため (the
        // word usually written 改め), while the dictionary lists the writing
        // only under かい — the reading the lookup popup shows. A lone 改 in a
        // transcript reads かい so the ruby and the romaji agree with it;
        // 改め keeps its own reading because the key is the whole surface.
        "改": "かい",
        // The lexicon's only 明後日 row reads みょうごにち (the formal
        // on'yomi compound), while the dictionary lists the writing first
        // under あさって — the reading the lookup popup shows. A lone 明後日
        // in a transcript reads あさって so the ruby and the romaji agree
        // with it.
        "明後日": "あさって",
        // The lexicon has no 初見 row at all: it splits the prefix
        // 初(はつ) from the verb stem 見(み), so mechanical concatenation
        // reads はつみ — the reading the dictionary carries only for the
        // name Hatsumi — while the common noun, and the popup's first
        // entry, is しょけん. No single token ever bears this surface, so
        // the pair-fusion pass in `transcribe` manufactures the whole
        // surface the key matches; without it 初見で読む (sight-reading)
        // even takes 見's noun row and reads はつみる.
        "初見": "しょけん",
        // Bound-form numerals: the number takes a ひと/ふた/よん stem instead
        // of its cardinal. The tokenizer always splits these into numeral +
        // counter, so mechanical fusion can only ever produce the cardinal
        // form — 二+役 implies にやく, never ふたやく.
        "二役": "ふたやく", "一重": "ひとえ", "八重": "やえ", "五重": "いつえ",
        "七重": "ななえ", "百重": "ももえ", "千重": "ちえ",
        "二手": "ふたて", "一桁": "ひとけた", "二桁": "ふたけた",
        "一揃い": "ひとそろい", "二束": "ふたたば", "四本": "よんほん",
        "一粒": "ひとつぶ", "一房": "ひとふさ", "一組": "ひとくみ",
        "一棟": "ひとむね", "一袋": "ひとふくろ", "一箱": "ひとはこ",
        "二組": "ふたくみ", "二粒": "ふたつぶ", "二晩": "ふたばん",
        "二方": "ふたかた",
        // The rest of the bound-stem family, measured against the
        // tokenizer: these split into numeral + remainder in some
        // contexts (一回りになる, or after preceding context such as
        // ポスターより一回り大きく) and cardinal fusion then misreads them
        // (いちまわり), so the fused surface needs the override like 二役
        // above. Month-name homographs (一月 = ひとつき/いちがつ) stay out,
        // and so do context-dependent homographs (四段, 八百万, 四拍子, 八目,
        // 八手, 一人天下, 三返り, 二十路, 九十路, 二文字): context, not the
        // table, picks there.
        "一仕事": "ひとしごと", "一働き": "ひとはたらき", "一儲け": "ひともうけ",
        "一分別": "ひとふんべつ", "一切り": "ひときり", "一切れ": "ひときれ",
        "一吹き": "ひとふき", "一呼吸": "ひとこきゅう", "一回り": "ひとまわり",
        "一晩": "ひとばん", "一太刀": "ひとたち", "一家族": "ひとかぞく",
        "一寝入り": "ひとねいり", "一工夫": "ひとくふう", "一思い": "ひとおもい",
        "一悶着": "ひともんちゃく", "一手間": "ひとてま", "一折り": "ひとおり",
        "一括り": "ひとくくり", "一振り": "ひとふり", "一掴み": "ひとつかみ",
        "一握り": "ひとにぎり", "一渡り": "ひとわたり", "一溜まり": "ひとたまり",
        "一稼ぎ": "ひとかせぎ",
        "一突き": "ひとつき", "一結び": "ひとむすび", "一続き": "ひとつづき",
        "一群れ": "ひとむれ", "一芝居": "ひとしばい", "一財産": "ひとざいさん",
        "一踏ん張り": "ひとふんばり", "一蹴り": "ひとけり", "一通り": "ひととおり",
        "一重ね": "ひとかさね", "一風呂": "ひとふろ", "一飛び": "ひととび",
        "一飲み": "ひとのみ",
        "二つ折り": "ふたつおり", "二人組": "ふたりぐみ",
        "二回り": "ふたまわり", "二昔": "ふたむかし",
        "二結び": "ふたむすび", "二通り": "ふたとおり",
        "三つ折り": "みつおり", "三毛": "みけ", "三筋": "みすじ",
        "四つ折り": "よつおり", "四人組": "よにんぐみ", "四年": "よねん",
        "四年生": "よねんせい", "四桁": "よけた",
        "四次元": "よじげん", "四駆": "よんく", "四七抜き": "よなぬき",
        "七五三": "しちごさん", "七転八倒": "しちてんばっとう",
        "八百比丘尼": "やおびくに",
        "千切る": "ちぎる", "千切れる": "ちぎれる",
        // Lexical numeral stems a bare counter never takes: the し/しち/く
        // readings belong to 月 and 時 alone (`monthReadings`, `hourReadings`)
        // because every other counter wants the cardinal. Widening the rule
        // would break 四分=よんぷん, 七人=ななにん. 六社 is here rather than in
        // `rokuException` because 六者 geminates on the same しゃ reading
        // while 六社 does not — the distinction is lexical, not phonological,
        // so no kana-level rule separates them.
        "七輪": "しちりん", "六社": "ろくしゃ",
        // The N00 irregularity (さんびゃく/ろっぴゃく/はっぴゃく) is lexical,
        // not phonological — 四百 and 一百 read よんひゃく/いちひゃく though
        // both end in ん — so the measured surfaces are enumerated rather than
        // derived. A kanji numeral resolver would subsume these, the way
        // `digitReadings` already handles the Arabic path. The 間/号 keys are
        // the counter compounds that irregularity propagates into; a counter
        // that follows the hundreds still misses (六百円 = ろくひゃくえん).
        "三百": "さんびゃく", "六百": "ろっぴゃく", "八百": "はっぴゃく",
        "六百間": "ろっぴゃっけん", "六百六号": "ろっぴゃくろくごう",
        // Lexical surface readings: written forms whose standalone reading
        // from the tokenizer differs from the dictionary reading. Keys match
        // the exact written token; a following particle fused into the token
        // is outside that key. Context-dependent homographs stay with the
        // tokenizer.
        "限り限り": "ぎりぎり", "これ等": "これら", "ひと時": "ひととき", "引分け": "ひきわけ", "右方": "うほう", "遠近法": "えんきんほう", "下っ腹": "したっぱら",
        "下手投げ": "したてなげ", "何て": "なんて", "怪我人": "けがにん", "他に": "ほかに", "町角": "まちかど", "甘味料": "かんみりょう", "管理人": "かんりにん", "頑な": "かたくな",
        "気障": "きざ", "強いて": "しいて", "午前中": "ごぜんちゅう", "今日的": "こんにちてき", "混ぜ物": "まぜもの", "縦書": "たてがき", "所謂": "いわゆる", "焼芋": "やきいも",
        "上手投げ": "うわてなげ", "振り仮名": "ふりがな", "親バカ": "おやばか", "人気者": "にんきもの", "生協": "せいきょう", "船酔い": "ふなよい", "送り仮名": "おくりがな",
        "大喜び": "おおよろこび", "大掃除": "おおそうじ", "駐日": "ちゅうにち", "丁目": "ちょうめ", "すぐ側": "すぐそば", "ひとり言": "ひとりごと", "内出血": "ないしゅっけつ",
        "被告人": "ひこくにん", "風呂場": "ふろば", "弁護人": "べんごにん", "保証人": "ほしょうにん", "北北東": "ほくほくとう", "無造作": "むぞうさ", "明くる": "あくる",
        "卵管": "らんかん", "筐体": "きょうたい", "バラ色": "ばらいろ", "包み紙": "つつみがみ", "留め金": "とめがね", "飲み水": "のみみず", "夜更かし": "よふかし",
        "恐るべき": "おそるべき", "日韓": "にっかん", "日替り": "ひがわり", "デボン紀": "でぼんき", "受取人": "うけとりにん", "金屏風": "きんびょうぶ", "繰入": "くりいれ",
        "料理人": "りょうりにん", "配り物": "くばりもの", "配球": "はいきゅう", "走塁": "そうるい", "豊胸": "ほうきょう", "選挙人": "せんきょにん", "探し物": "さがしもの",
        "留置場": "りゅうちじょう", "大商い": "おおあきない", "拡張子": "かくちょうし", "表計算": "ひょうけいさん", "入店": "にゅうてん", "後から": "あとから", "小ネタ": "こねた",
        "健診": "けんしん",
        // Inflectable entries fix only the written dictionary form below,
        // not its conjugated forms.
        "現わす": "あらわす", "生返る": "いきかえる", "著わす": "あらわす", "熱する": "ねっする", "労る": "いたわる", "彷徨う": "さまよう", "点ける": "つける", "読み悪い": "よみにくい"
    ]

    /// The whole-surface override for `surface`, or nil when the table has no
    /// entry. ASR output varies the spacing and the digit width of the same
    /// word, and writes numerals as digits where the table is keyed in kanji —
    /// `二 役`, `１ 桁`, `1桁` — because `accumulate` normalizes digits only for
    /// the digit-run lookup, never for the surface it builds. All three must
    /// fold away or the override is missed by an input-dependent margin, and
    /// the digit form is the likelier one in a real transcript. Lives beside
    /// the table so the token path and the fusion path cannot drift.
    static func surfaceReading(_ surface: String) -> String? {
        let scalars = Array(surface.unicodeScalars.filter { scalar in !scalar.properties.isWhitespace })
        let written = ReadingAlignment.scalarString(scalars)
        if let hit = surfaceReadings[written] {
            return hit
        }
        guard let kanji = foldingLeadingDigit(scalars) else { return nil }
        return surfaceReadings[kanji]
    }

    /// The surface with its leading single digit spelled as a kanji numeral,
    /// or nil when that would be ambiguous: no leading digit, a bare digit,
    /// or a multi-digit run (`600回` resolves through `digitReadings` instead,
    /// and 六百 has no single-digit reading to borrow).
    private static func foldingLeadingDigit(_ scalars: [Unicode.Scalar]) -> String? {
        guard scalars.count > 1, let first = scalars.first,
              let numeral = kanjiNumerals[first], !isDigit(scalars[1])
        else { return nil }
        return String(numeral) + ReadingAlignment.scalarString(scalars.dropFirst())
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 48 && scalar.value <= 57)
            || (scalar.value >= 0xFF10 && scalar.value <= 0xFF19)
    }

    private static let kanjiNumerals: [Unicode.Scalar: Unicode.Scalar] = [
        "1": "一", "2": "二", "3": "三", "4": "四", "5": "五",
        "6": "六", "7": "七", "8": "八", "9": "九",
        "１": "一", "２": "二", "３": "三", "４": "四", "５": "五",
        "６": "六", "７": "七", "８": "八", "９": "九"
    ]
}
