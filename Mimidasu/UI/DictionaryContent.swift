/// Pure content assembly shared by the dictionary popover and the sidebar
/// DICTIONARY card: derives display strings from a `JMDictEntry` under
/// optional caps (both hosts currently render long entries in full) and the
/// probe-fixed mappings (JLPT `≈N`, pitch pill
/// without an accent-type label, hatsuon omitted when it carries Wadoku
/// markup). Both hosts render through the same view so they can never
/// diverge.
enum DictionaryContent {
    static let maxGlossesPerSense = 3
    static let maxSenses = 5
    /// "also:"/"related:" fallback-hit pill cap. Every tap resolves at most
    /// `maxCandidates` candidates: a found tap's "also:" row holds at most
    /// eight of them (the display result takes one), and a split-only
    /// not-found tap can hold all nine — so nine truncates neither. All
    /// truncation happens after resolution (display only, no query cost).
    static let maxAlsoPills = 9

    /// Probe-fixed JLPT display: `≈N{value}` (5 → ≈N5 … 1 → ≈N1); nil
    /// omits the badge.
    static func jlptBadge(_ jlpt: Int?) -> String? {
        guard let jlpt else { return nil }
        return "≈N\(jlpt)"
    }

    /// `hatsuon` renders verbatim only when free of the Wadoku markup
    /// markers (`< > [ ] ･ ~` — both kana middle dots); marked-up text omits
    /// the hatsuon part and the pill shows `zoPatts` alone.
    static func renderableHatsuon(_ hatsuon: String?) -> String? {
        guard let hatsuon, !hatsuon.isEmpty,
              !hatsuon.contains(where: { marker in "<>[]･~・".contains(marker) })
        else { return nil }
        return hatsuon
    }

    /// Pitch pill v1: unmarked-up hatsuon (optional) + verbatim `zoPatts`
    /// (alphabet `H L h l ,` — never re-spaced). Nil when neither part
    /// exists, omitting the pill.
    struct PitchPill: Equatable {
        let hatsuon: String?
        let zoPatts: String?
    }

    static func pitchPill(for entry: JMDictEntry) -> PitchPill? {
        let hatsuon = renderableHatsuon(entry.hatsuon)
        let zo = entry.zoPatts.flatMap { patts in patts.isEmpty ? nil : patts }
        guard hatsuon != nil || zo != nil else { return nil }
        return PitchPill(hatsuon: hatsuon, zoPatts: zo)
    }

    /// Romaji line under the headword: the reading's display romaji
    /// (established lexical spellings included); nil when the reading
    /// is missing or unmappable (no line).
    static func romaji(for entry: JMDictEntry) -> String? {
        entry.reb.flatMap { reading in
            ReadingRomaji.display(reading: reading, writing: entry.headword ?? reading)
        }
    }

    /// Every tag of the stored comma-joined POS string, in stored order,
    /// rendered through the JMnedict name-type labels; JMDict POS tags and
    /// unknown values render verbatim, and tags rendering to the same label
    /// collapse to one badge. Serves word sense rows only — name entries
    /// never reach the sense row, their entity types render in full via
    /// `JMDictNameEntries.nameTypeBadges(for:)`.
    static func posLabels(_ pos: String?) -> [String] {
        guard let pos, !pos.isEmpty else { return [] }
        var seen: Set<String> = []
        var labels: [String] = []
        for token in pos.components(separatedBy: ",") {
            let tag = token.trimmingCharacters(in: .whitespaces)
            guard !tag.isEmpty else { continue }
            let label = JMDictNameEntries.typeLabel(for: tag) ?? tag
            guard seen.insert(label).inserted else { continue }
            labels.append(label)
        }
        return labels
    }

    /// A name entry's glosses minus the romanization echo: JMnedict stores
    /// the name itself as the English gloss ("Doku" under どく), which the
    /// romaji line already renders — the case-insensitive match drops, real
    /// content ("Spirited Away") stays. Blank glosses drop; an unmappable
    /// reading keeps everything left.
    static func nameGlosses(for entry: JMDictEntry) -> [String] {
        let glosses = entry.senses.flatMap(\.glosses)
        guard let romaji = romaji(for: entry) else {
            return glosses.filter { gloss in !gloss.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        return glosses.filter { gloss in
            let trimmed = gloss.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && trimmed.lowercased() != romaji
        }
    }

    /// Prefix of `items` capped at `limit` (nil = every item), with the
    /// hidden count for the "+ N more" footer. Shared by the sense and gloss
    /// caps; a negative limit counts as uncapped.
    static func truncated<Element>(
        _ items: [Element], limit: Int?
    ) -> (visible: ArraySlice<Element>, hidden: Int) {
        guard let limit, limit >= 0 else { return (items[...], 0) }
        let visible = items.prefix(limit)
        return (visible, items.count - visible.count)
    }

    /// "also:" fallback-hit pills (longest match first), capped at
    /// `maxAlsoPills`.
    static func truncatedAlso(_ also: [LookupResult]) -> ArraySlice<LookupResult> {
        also.prefix(maxAlsoPills)
    }

    /// Pill label: what tapping shows — the result's lead entry headword
    /// (promotion resets the pager to entry 0), falling back to the matched
    /// string when the result carries no entries.
    static func pillLabel(for result: LookupResult) -> String {
        result.entries.first?.headword ?? result.matched
    }

    /// Badge naming a display result that came from a forward join — the
    /// tapped word itself has no entry, but the compound it joins into
    /// does. nil for the tapped word's own surface or lemma, and for any
    /// result the user promoted from a pill (an explicit choice never
    /// reads as a fallback lead).
    static func joinedMatchBadge(for origin: ExpansionOrigin) -> String? {
        origin == .join ? "JOINED MATCH" : nil
    }
}
