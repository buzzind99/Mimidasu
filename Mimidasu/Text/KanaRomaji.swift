/// Kana → wapuro-romaji conversion for dictionary readings — the forward,
/// unambiguous direction (kana readings carry no segmentation ambiguity,
/// unlike the reverse). Emits the exact style the annotation suite pins:
/// wapuro long vowels ("tou", "juu", "koohii" via ー), Hepburn consonants
/// ("sha", "chi", "tsu"), geminated sokuons ("ikkai"; the next mora's
/// onset doubles: っ + ち-row as "cch…", っ + ぱ-row as "pp…"), a stranded
/// sokuon as an apostrophe (あっ → "a'", the glottal stop no standard spells
/// as "tsu") and moraic ん as "n" except
/// before a vowel/y-row ("man'in"). Returns nil when any character is
/// unmappable (kanji, Latin, digits, symbols), so callers fall back to the
/// surface.
enum KanaRomaji {
    /// Converts kana (hiragana or katakana) to lowercase wapuro romaji.
    static func romaji(fromKana kana: String) -> String? {
        // NFKC so decomposed voicing marks (か + ゛) map like precomposed が
        // and halfwidth katakana (ｱ, ｶﾞ, ｰ) folds onto its fullwidth mora.
        // The compatibility mapping alone decomposes voiced halfwidth kana
        // (ｶﾞ → カ + ゛); canonical composition finishes the fold onto が.
        let normalized = ReadingAlignment.compatibilityComposed(kana)
        guard !normalized.isEmpty else { return nil }
        let chars = Array(normalized)
        var romaji = ""
        // The last vowel emitted; ー (choonpu) repeats it (コー → "koo").
        var lastVowel: Character?
        var i = 0
        while i < chars.count {
            if i + 1 < chars.count, let mapped = digraphs[String(chars[i ... i + 1])] {
                romaji += mapped
                lastVowel = mapped.last
                i += 2
                continue
            }
            let char = chars[i]
            if char == "っ" || char == "ッ" {
                if let (geminated, consumed) = geminatedSokuon(at: i, in: chars) {
                    romaji += geminated
                    lastVowel = geminated.last
                    i += consumed
                } else {
                    // No gemination possible (vowel, ん, ー, unmappable
                    // mora, or end): the sokuon is an unreleased glottal
                    // stop, not a spoken "tsu" (あっ → "a'", びゅっん →
                    // "byu'n", まっいいか → "ma'iika"). The apostrophe
                    // reuses the ん-before-vowel convention, and a glottal
                    // stop can't be prolonged, so a following ー must fail
                    // rather than repeat a stale vowel.
                    romaji += "'"
                    lastVowel = nil
                    i += 1
                }
                continue
            }
            if char == "ー" {
                guard let vowel = lastVowel else { return nil }
                romaji.append(vowel)
                i += 1
                continue
            }
            if char == "ん" || char == "ン" {
                romaji += moraicN(after: i + 1 < chars.count ? chars[i + 1] : nil)
                // ん can't be prolonged; a following ー must fail rather than
                // repeat the previous mora's vowel.
                lastVowel = nil
                i += 1
                continue
            }
            guard let mapped = singles[String(char)] else { return nil }
            romaji += mapped
            lastVowel = mapped.last
            i += 1
        }
        return romaji
    }

    /// Two-kana combinations: y-digraphs (きゃ → "kya"), the foreign forms
    /// (ファ → "fa", ヴァ → "va", ティ → "ti", とぅ → "tu", ウォ → "wo")
    /// and the ち-row spellings (ちゃ → "cha"). Long vowels need no entries
    /// (とう = と + う).
    private static let digraphs: [String: String] = {
        var table: [String: String] = [
            "きゃ": "kya", "きゅ": "kyu", "きょ": "kyo",
            "ぎゃ": "gya", "ぎゅ": "gyu", "ぎょ": "gyo",
            "しゃ": "sha", "しゅ": "shu", "しぇ": "she", "しょ": "sho",
            "じゃ": "ja", "じゅ": "ju", "じぇ": "je", "じょ": "jo",
            "ぢゃ": "ja", "ぢゅ": "ju", "ぢょ": "jo",
            "ちゃ": "cha", "ちゅ": "chu", "ちぇ": "che", "ちょ": "cho",
            "にゃ": "nya", "にゅ": "nyu", "にょ": "nyo",
            "ひゃ": "hya", "ひゅ": "hyu", "ひょ": "hyo",
            "みゃ": "mya", "みゅ": "myu", "みょ": "myo",
            "りゃ": "rya", "りゅ": "ryu", "りょ": "ryo",
            "びゃ": "bya", "びゅ": "byu", "びょ": "byo",
            "ぴゃ": "pya", "ぴゅ": "pyu", "ぴょ": "pyo",
            "ふぁ": "fa", "ふぃ": "fi", "ふぇ": "fe", "ふぉ": "fo",
            "ふゃ": "fya", "ふゅ": "fyu", "ふょ": "fyo",
            "ゔぁ": "va", "ゔぃ": "vi", "ゔぇ": "ve", "ゔぉ": "vo",
            // Compatibility normalization does not fold the small-kana scripts
            // together, so without these rows ゔゅ falls through to singles as
            // "vuyu" — a spelling the reverse table cannot read back (it spells
            // the family "vya/vyu/vyo").
            "ゔゃ": "vya", "ゔゅ": "vyu", "ゔょ": "vyo",
            "てぃ": "ti", "てゅ": "tyu", "とぅ": "tu",
            "でぃ": "di", "でゅ": "dyu", "どぅ": "du",
            "うぃ": "wi", "うぇ": "we", "うぉ": "wo",
            "いぇ": "ye",
            "つぁ": "tsa", "つぃ": "tsi", "つぇ": "tse", "つぉ": "tso",
            // Hiragana twins: compatibility normalization does not fold the
            // small-kana scripts together, so without these rows くぁ falls
            // through to singles as "kua" — a spelling the reverse table cannot
            // read back (it spells the family "kwa/kwi/kwe/kwo").
            "くぁ": "kwa", "くぃ": "kwi", "くぇ": "kwe", "くぉ": "kwo",
            "くゎ": "kwa"
        ]
        // The katakana twins are the same rows mirrored: compatibility
        // normalization does not fold the scripts together, so without the
        // mirror ジュ falls through to singles as "jiyu" — a spelling the
        // reverse table cannot read back (it spells the family "ju"). Every
        // hiragana key above is in the paired range, so the mirror covers
        // each twin exactly once.
        let hiragana = table
        for (kana, romaji) in hiragana {
            table[katakanaTwin(kana)] = romaji
        }
        return table
    }()

    /// Single kana. し/ち/つ use their Hepburn spellings; ぢ/づ voice to
    /// "ji"/"zu"; を keeps its historical "wo" (the particle reading is the
    /// annotator's concern, not the converter's). ん/ン are absent — moraic-n
    /// handling is context-dependent; small kana map to their plain forms.
    private static let singles: [String: String] = {
        var table: [String: String] = [
            "あ": "a", "い": "i", "う": "u", "え": "e", "お": "o",
            "か": "ka", "き": "ki", "く": "ku", "け": "ke", "こ": "ko",
            "さ": "sa", "し": "shi", "す": "su", "せ": "se", "そ": "so",
            "た": "ta", "ち": "chi", "つ": "tsu", "て": "te", "と": "to",
            "な": "na", "に": "ni", "ぬ": "nu", "ね": "ne", "の": "no",
            "は": "ha", "ひ": "hi", "ふ": "fu", "へ": "he", "ほ": "ho",
            "ま": "ma", "み": "mi", "む": "mu", "め": "me", "も": "mo",
            "や": "ya", "ゆ": "yu", "よ": "yo",
            "ら": "ra", "り": "ri", "る": "ru", "れ": "re", "ろ": "ro",
            "わ": "wa", "を": "wo",
            "が": "ga", "ぎ": "gi", "ぐ": "gu", "げ": "ge", "ご": "go",
            "ざ": "za", "じ": "ji", "ず": "zu", "ぜ": "ze", "ぞ": "zo",
            "だ": "da", "ぢ": "ji", "づ": "zu", "で": "de", "ど": "do",
            "ば": "ba", "び": "bi", "ぶ": "bu", "べ": "be", "ぼ": "bo",
            "ぱ": "pa", "ぴ": "pi", "ぷ": "pu", "ぺ": "pe", "ぽ": "po",
            "ゔ": "vu",
            "ゐ": "wi", "ゑ": "we",
            "ぁ": "a", "ぃ": "i", "ぅ": "u", "ぇ": "e", "ぉ": "o",
            "ゃ": "ya", "ゅ": "yu", "ょ": "yo",
            "ゎ": "wa"
        ]
        // The katakana block is the same rows mirrored (every key above is
        // in the paired range), spelled once here rather than twice.
        let hiragana = table
        for (kana, romaji) in hiragana {
            table[katakanaTwin(kana)] = romaji
        }
        return table
    }()

    /// The katakana twin of a hiragana kana (or digraph): each scalar
    /// mirrored onto its paired katakana counterpart.
    private static func katakanaTwin(_ kana: String) -> String {
        ReadingAlignment.scalarString(kana.unicodeScalars.map(KanaClassification.hiraToKata))
    }

    /// Whether a reading's first mora can take a geminating sokuon — i.e.
    /// `romaji(fromKana:)` on "っ" + `kana` would double a consonant ("って"
    /// geminates, "あ"/"ん"/unmappable don't). Lets the annotator decide
    /// whether a stem-final sokuon merges with the next token or strands as
    /// the glottal apostrophe. Mirrors `geminatedSokuon`'s accept/reject logic.
    static func geminates(fromKana kana: String) -> Bool {
        let chars = Array(ReadingAlignment.compatibilityComposed(kana))
        guard let (mora, _) = firstMora(at: 0, in: chars),
              let onset = mora.first, !vowelOnsets.contains(onset)
        else { return false }
        return true
    }

    /// The romaji onsets no mora geminates on — a sokuon before a vowel is a
    /// glottal stop, never a doubled consonant. The one owner of the
    /// vowel-onset set both gemination paths (and the reverse scanner's
    /// vowel-initial tests) read.
    static let vowelOnsets: Set<Character> = ["a", "i", "u", "e", "o"]

    /// The first mora at `index` — a digraph when the next two characters
    /// spell one, else the single kana — with its character count. Shared by
    /// `geminates(fromKana:)` and `geminatedSokuon(at:in:)`, which differ
    /// only in what they do with the mora.
    private static func firstMora(
        at index: Int, in chars: [Character]
    ) -> (romaji: String, consumed: Int)? {
        guard index < chars.count else { return nil }
        if index + 1 < chars.count, let digraph = digraphs[String(chars[index ... index + 1])] {
            return (digraph, 2)
        }
        return singles[String(chars[index])].map { single in (single, 1) }
    }

    /// The romaji a sokuon contributes before the mora at `index`, plus the
    /// number of characters consumed: the next mora's leading consonant
    /// doubles ("っか" → "kka", "っち" → "cchi", "っちゃ" → "ccha", "っつ" →
    /// "ttsu", "スタッフ" → "ffu", loanword geminates like "ベッド" → "ddo").
    /// Returns nil when the next mora can't geminate (vowel-initial,
    /// unmappable, or end of input).
    private static func geminatedSokuon(
        at index: Int, in chars: [Character]
    ) -> (romaji: String, consumed: Int)? {
        guard index + 1 < chars.count,
              let (mora, consumed) = firstMora(at: index + 1, in: chars),
              let first = mora.first, !vowelOnsets.contains(first)
        else { return nil }
        return (String(first) + mora, consumed + 1)
    }

    /// ん: "n'" before a vowel or y-row (まんいん → "man'in", げんや →
    /// "gen'ya" — the apostrophe keeps the next mora from composing as にゃ),
    /// "n" elsewhere (かんな → "kanna", さん → "san").
    private static func moraicN(after next: Character?) -> String {
        guard let next, let mapped = singles[String(next)], let first = mapped.first,
              "aiueoy".contains(first) else { return "n" }
        return "n'"
    }
}
