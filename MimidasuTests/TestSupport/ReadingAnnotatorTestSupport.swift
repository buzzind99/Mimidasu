@testable import Mimidasu

// MARK: - Fixtures (shared by the ReadingAnnotator suites)

/// A token spanning `text` at the scalar offset `start`, carrying the given
/// surface reading (nil means unknown/unreadable).
func token(
    _ text: String, start: Int, reading: String? = nil,
    base: String? = nil, pos: String? = nil
) -> DictionaryToken {
    DictionaryToken(
        text: text,
        start: start,
        end: start + text.unicodeScalars.count,
        reading: reading,
        base: base,
        pos: pos
    )
}

/// Contiguous tokens laid out left-to-right across the concatenated surfaces.
/// `bases` are optional per-surface dictionary base forms, for payloads whose
/// fixtures care about lemmas — `[nil]` per surface to say "no lemma", which is
/// why an empty `bases` cannot mean "all nil" and the length still has to be
/// spelled. A short array of either kind is a fixture bug, not a shorter
/// payload: both used to be silently truncated, which hid the mismatch behind
/// fewer tokens than surfaces, and a missing `base` surfaces much later as a
/// bogus "unresolved payload" rejection pointing at the implementation.
func tokens(
    _ surfaces: [String], readings: [String?], bases: [String?] = []
) -> [DictionaryToken] {
    precondition(
        readings.count == surfaces.count,
        "tokens(\(surfaces.count) surfaces, \(readings.count) readings)"
    )
    precondition(
        bases.isEmpty || bases.count == surfaces.count,
        "tokens(\(surfaces.count) surfaces, \(bases.count) bases)"
    )
    var start = 0
    return surfaces.indices.map { index in
        defer { start += surfaces[index].unicodeScalars.count }
        return token(
            surfaces[index], start: start, reading: readings[index],
            base: bases.indices.contains(index) ? bases[index] : nil
        )
    }
}

/// Tokens laid out across space-separated surfaces — ASR output spaces out
/// words, and the contiguous `tokens` helper can't express those gaps. Same
/// count check as `tokens`, for the same reason.
func spacedTokens(
    _ surfaces: [String], readings: [String?]
) -> [DictionaryToken] {
    precondition(
        readings.count == surfaces.count,
        "spacedTokens(\(surfaces.count) surfaces, \(readings.count) readings)"
    )
    var start = 0
    return zip(surfaces, readings).map { surface, reading in
        defer { start += surface.unicodeScalars.count + 1 }
        return token(surface, start: start, reading: reading)
    }
}

/// An annotator that replays canned tokens, independent of the runtime.
/// The reading fallback is inert by default so reading-less fixtures stay
/// deterministically unannotated; fallback suites inject their own. The
/// headword gate answers "has entry" by default so no fixture fragments;
/// fragmentation suites inject their own gate (a `nil` answer degrades:
/// "has entry", uncached render).
func makeAnnotator(
    _ canned: [DictionaryToken],
    readingFallback: @escaping @Sendable (String) -> String? = { _ in nil },
    headwordGate: @escaping @Sendable (String) -> Bool? = { _ in true }
) -> ReadingAnnotator {
    ReadingAnnotator(
        tokenize: { _ in canned }, readingFallback: readingFallback, headwordGate: headwordGate
    )
}

/// Compact [surface, romaji, furigana] rows for whole-segment assertions.
func describe(_ segments: [ReadingSegment]?) -> [[String?]] {
    segments?.map { segment in [segment.surface, segment.romaji, segment.furigana] } ?? []
}

/// A headword gate that answers "has entry" only for the listed headwords —
/// the fake the fragmentation suites drive the pass with.
func headwordGate(_ headwords: String...) -> @Sendable (String) -> Bool? {
    let known = Set(headwords)
    return { surface in known.contains(surface) }
}

/// Whether a token stream still lines up with the text it was cut from: spans
/// ascending and contiguous, each surface exactly the scalars its own span
/// names, nothing dropped and nothing uncovered that is not whitespace. The
/// property the join taps rely on — a stream that repeats or drops a scalar
/// breaks every anchored join.
///
/// Whitespace is the one thing allowed to go uncovered, at either end and
/// between tokens, because the real tokenizer is configured to skip it
/// (`ignore_space`) and a spaced ASR sentence legitimately arrives with holes.
/// So the tail is checked the same way as a gap rather than demanding full
/// coverage, which would reject a space-terminated sentence that the real
/// tokenizer would accept.
func tilesText(_ stream: [DictionaryToken], _ text: String) -> Bool {
    let scalars = Array(text.unicodeScalars)
    func uncovered(_ range: Range<Int>) -> Bool {
        range.allSatisfy { index in scalars[index].properties.isWhitespace }
    }
    var cursor = 0
    for token in stream {
        guard token.start >= cursor, token.end > token.start, token.end <= scalars.count,
              token.text == String(String.UnicodeScalarView(scalars[token.start ..< token.end]))
        else { return false }
        if token.start > cursor, !uncovered(cursor ..< token.start) {
            return false
        }
        cursor = token.end
    }
    return uncovered(cursor ..< scalars.count)
}

/// The approved lexical surface readings, pinned against the real tokenizer:
/// one row per written form, with the whole-surface romaji and furigana it
/// must emit. Inflectable entries cover only the exact dictionary form listed
/// here; surface guards for demoted homographs live beside the table suite.
struct LexicalSurfaceEntry: Sendable {
    let surface: String
    let romaji: String
    let furigana: String
}

let approvedLexicalEntries: [LexicalSurfaceEntry] = [
    LexicalSurfaceEntry(surface: "限り限り", romaji: "girigiri", furigana: "ぎりぎり"),
    LexicalSurfaceEntry(surface: "これ等", romaji: "korera", furigana: "これら"),
    LexicalSurfaceEntry(surface: "ひと時", romaji: "hitotoki", furigana: "ひととき"),
    LexicalSurfaceEntry(surface: "引分け", romaji: "hikiwake", furigana: "ひきわけ"),
    LexicalSurfaceEntry(surface: "右方", romaji: "uhou", furigana: "うほう"),
    LexicalSurfaceEntry(surface: "遠近法", romaji: "enkinhou", furigana: "えんきんほう"),
    LexicalSurfaceEntry(surface: "下っ腹", romaji: "shitappara", furigana: "したっぱら"),
    LexicalSurfaceEntry(surface: "下手投げ", romaji: "shitatenage", furigana: "したてなげ"),
    LexicalSurfaceEntry(surface: "何て", romaji: "nante", furigana: "なんて"),
    LexicalSurfaceEntry(surface: "怪我人", romaji: "keganin", furigana: "けがにん"),
    LexicalSurfaceEntry(surface: "他に", romaji: "hokani", furigana: "ほかに"),
    LexicalSurfaceEntry(surface: "町角", romaji: "machikado", furigana: "まちかど"),
    LexicalSurfaceEntry(surface: "甘味料", romaji: "kanmiryou", furigana: "かんみりょう"),
    LexicalSurfaceEntry(surface: "管理人", romaji: "kanrinin", furigana: "かんりにん"),
    LexicalSurfaceEntry(surface: "頑な", romaji: "katakuna", furigana: "かたくな"),
    LexicalSurfaceEntry(surface: "気障", romaji: "kiza", furigana: "きざ"),
    LexicalSurfaceEntry(surface: "強いて", romaji: "shiite", furigana: "しいて"),
    LexicalSurfaceEntry(surface: "現わす", romaji: "arawasu", furigana: "あらわす"),
    LexicalSurfaceEntry(surface: "午前中", romaji: "gozenchuu", furigana: "ごぜんちゅう"),
    LexicalSurfaceEntry(surface: "今日的", romaji: "konnichiteki", furigana: "こんにちてき"),
    LexicalSurfaceEntry(surface: "混ぜ物", romaji: "mazemono", furigana: "まぜもの"),
    LexicalSurfaceEntry(surface: "縦書", romaji: "tategaki", furigana: "たてがき"),
    LexicalSurfaceEntry(surface: "所謂", romaji: "iwayuru", furigana: "いわゆる"),
    LexicalSurfaceEntry(surface: "焼芋", romaji: "yakiimo", furigana: "やきいも"),
    LexicalSurfaceEntry(surface: "上手投げ", romaji: "uwatenage", furigana: "うわてなげ"),
    LexicalSurfaceEntry(surface: "振り仮名", romaji: "furigana", furigana: "ふりがな"),
    LexicalSurfaceEntry(surface: "親バカ", romaji: "oyabaka", furigana: "おやばか"),
    LexicalSurfaceEntry(surface: "人気者", romaji: "ninkimono", furigana: "にんきもの"),
    LexicalSurfaceEntry(surface: "生返る", romaji: "ikikaeru", furigana: "いきかえる"),
    LexicalSurfaceEntry(surface: "生協", romaji: "seikyou", furigana: "せいきょう"),
    LexicalSurfaceEntry(surface: "船酔い", romaji: "funayoi", furigana: "ふなよい"),
    LexicalSurfaceEntry(surface: "送り仮名", romaji: "okurigana", furigana: "おくりがな"),
    LexicalSurfaceEntry(surface: "大喜び", romaji: "ooyorokobi", furigana: "おおよろこび"),
    LexicalSurfaceEntry(surface: "大掃除", romaji: "oosouji", furigana: "おおそうじ"),
    LexicalSurfaceEntry(surface: "駐日", romaji: "chuunichi", furigana: "ちゅうにち"),
    LexicalSurfaceEntry(surface: "著わす", romaji: "arawasu", furigana: "あらわす"),
    LexicalSurfaceEntry(surface: "丁目", romaji: "choume", furigana: "ちょうめ"),
    LexicalSurfaceEntry(surface: "すぐ側", romaji: "sugusoba", furigana: "すぐそば"),
    LexicalSurfaceEntry(surface: "ひとり言", romaji: "hitorigoto", furigana: "ひとりごと"),
    LexicalSurfaceEntry(surface: "内出血", romaji: "naishukketsu", furigana: "ないしゅっけつ"),
    LexicalSurfaceEntry(surface: "熱する", romaji: "nessuru", furigana: "ねっする"),
    LexicalSurfaceEntry(surface: "被告人", romaji: "hikokunin", furigana: "ひこくにん"),
    LexicalSurfaceEntry(surface: "風呂場", romaji: "furoba", furigana: "ふろば"),
    LexicalSurfaceEntry(surface: "弁護人", romaji: "bengonin", furigana: "べんごにん"),
    LexicalSurfaceEntry(surface: "保証人", romaji: "hoshounin", furigana: "ほしょうにん"),
    LexicalSurfaceEntry(surface: "北北東", romaji: "hokuhokutou", furigana: "ほくほくとう"),
    LexicalSurfaceEntry(surface: "無造作", romaji: "muzousa", furigana: "むぞうさ"),
    LexicalSurfaceEntry(surface: "明くる", romaji: "akuru", furigana: "あくる"),
    LexicalSurfaceEntry(surface: "卵管", romaji: "rankan", furigana: "らんかん"),
    LexicalSurfaceEntry(surface: "労る", romaji: "itawaru", furigana: "いたわる"),
    LexicalSurfaceEntry(surface: "彷徨う", romaji: "samayou", furigana: "さまよう"),
    LexicalSurfaceEntry(surface: "筐体", romaji: "kyoutai", furigana: "きょうたい"),
    LexicalSurfaceEntry(surface: "バラ色", romaji: "barairo", furigana: "ばらいろ"),
    LexicalSurfaceEntry(surface: "包み紙", romaji: "tsutsumigami", furigana: "つつみがみ"),
    LexicalSurfaceEntry(surface: "留め金", romaji: "tomegane", furigana: "とめがね"),
    LexicalSurfaceEntry(surface: "飲み水", romaji: "nomimizu", furigana: "のみみず"),
    LexicalSurfaceEntry(surface: "夜更かし", romaji: "yofukashi", furigana: "よふかし"),
    LexicalSurfaceEntry(surface: "恐るべき", romaji: "osorubeki", furigana: "おそるべき"),
    LexicalSurfaceEntry(surface: "点ける", romaji: "tsukeru", furigana: "つける"),
    LexicalSurfaceEntry(surface: "日韓", romaji: "nikkan", furigana: "にっかん"),
    LexicalSurfaceEntry(surface: "日替り", romaji: "higawari", furigana: "ひがわり"),
    LexicalSurfaceEntry(surface: "デボン紀", romaji: "debonki", furigana: "でぼんき"),
    LexicalSurfaceEntry(surface: "受取人", romaji: "uketorinin", furigana: "うけとりにん"),
    LexicalSurfaceEntry(surface: "金屏風", romaji: "kinbyoubu", furigana: "きんびょうぶ"),
    LexicalSurfaceEntry(surface: "繰入", romaji: "kuriire", furigana: "くりいれ"),
    LexicalSurfaceEntry(surface: "料理人", romaji: "ryourinin", furigana: "りょうりにん"),
    LexicalSurfaceEntry(surface: "読み悪い", romaji: "yominikui", furigana: "よみにくい"),
    LexicalSurfaceEntry(surface: "配り物", romaji: "kubarimono", furigana: "くばりもの"),
    LexicalSurfaceEntry(surface: "配球", romaji: "haikyuu", furigana: "はいきゅう"),
    LexicalSurfaceEntry(surface: "走塁", romaji: "sourui", furigana: "そうるい"),
    LexicalSurfaceEntry(surface: "豊胸", romaji: "houkyou", furigana: "ほうきょう"),
    LexicalSurfaceEntry(surface: "選挙人", romaji: "senkyonin", furigana: "せんきょにん"),
    LexicalSurfaceEntry(surface: "探し物", romaji: "sagashimono", furigana: "さがしもの"),
    LexicalSurfaceEntry(surface: "留置場", romaji: "ryuuchijou", furigana: "りゅうちじょう"),
    LexicalSurfaceEntry(surface: "大商い", romaji: "ooakinai", furigana: "おおあきない"),
    LexicalSurfaceEntry(surface: "拡張子", romaji: "kakuchoushi", furigana: "かくちょうし"),
    LexicalSurfaceEntry(surface: "表計算", romaji: "hyoukeisan", furigana: "ひょうけいさん"),
    LexicalSurfaceEntry(surface: "入店", romaji: "nyuuten", furigana: "にゅうてん"),
    LexicalSurfaceEntry(surface: "後から", romaji: "atokara", furigana: "あとから"),
    LexicalSurfaceEntry(surface: "小ネタ", romaji: "koneta", furigana: "こねた"),
    LexicalSurfaceEntry(surface: "健診", romaji: "kenshin", furigana: "けんしん")
]
