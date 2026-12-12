/// The romaji a dictionary reading displays as: the established lexical
/// spellings keyed by reading, over the bare kana conversion. This is
/// the one entry every display of an entry reading goes through — the
/// transcript annotator, the dictionary popover and search rows, and a
/// starred word's romaji — so a word spells the same way on every
/// surface. Layers keyed by a transcript token's surface (its particle
/// reading, its surface overrides, its spoken-kana repairs) do not
/// belong here: they describe how a token was said in a sentence, not
/// how its entry reading reads.
enum ReadingRomaji {
    /// The display romaji for a kana reading, or nil when the reading
    /// is empty or unmappable.
    static func display(reading: String) -> String? {
        lexicalRomaji[reading] ?? KanaRomaji.romaji(fromKana: reading)
    }

    /// Established spellings the kana conversion can't produce: the
    /// greetings' fused particle (は → "ha" mechanically, "wa" by
    /// convention; keyed by reading so the fused kanji forms 今日は and
    /// 今晩は inherit it) and 抹茶's maccha → matcha. The conjunctions
    /// では/それでは/または are single dictionary entries carrying their
    /// etymological は, which is still spoken as the particle "wa" —
    /// segmented で+は contexts in a transcript reach the bare-particle
    /// override instead.
    private static let lexicalRomaji = [
        "こんにちは": "konnichiwa", "こんばんは": "konbanwa", "まっちゃ": "matcha",
        "それでは": "soredewa", "では": "dewa", "または": "matawa"
    ]
}
