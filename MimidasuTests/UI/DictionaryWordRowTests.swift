@testable import Mimidasu
import SwiftUI
import Testing

/// Pins the dictionary list row's mapping and the shared badge set.
///
/// The reference window's two modes — Dictionary (search results) and
/// Favorites — render through one `DictionaryWordRow`, so every difference
/// between them is a parameter rather than a copy. These tests read the
/// parameters each mode hands the row, which is the table the owner
/// reviews: a change to the reading gate, the highlight spans, the
/// romaji's source, or the star's meaning fails here rather than on screen.
@MainActor
@Suite("Dictionary word row", Tier2Trait())
struct DictionaryWordRowTests {

    // MARK: - Fixtures

    private func hit(
        entSeq: Int = 1,
        keb: String? = "負ける",
        reb: String? = "まける",
        common: Bool = false,
        jlpt: Int? = nil,
        isName: Bool = false,
        namePosTokens: [String?] = [],
        matchKind: DictionarySearchHit.MatchKind = .exact,
        matchedField: DictionarySearchHit.MatchedField = .keb,
        highlightRange: Range<Int>? = nil,
        glossPreview: [String] = []
    ) -> DictionarySearchHit {
        DictionarySearchHit(
            entSeq: entSeq,
            keb: keb,
            reb: reb,
            common: common,
            jlpt: jlpt,
            isName: isName,
            namePosTokens: namePosTokens,
            matchKind: matchKind,
            matchedField: matchedField,
            highlightRange: highlightRange,
            glossPreview: glossPreview
        )
    }

    private func word(
        headword: String = "負ける",
        reading: String? = "まける"
    ) -> FavoriteWord {
        FavoriteWord(headword: headword, reading: reading, addedAt: 0)
    }

    /// The search row as the search view builds it.
    private func searchRow(
        _ hit: DictionarySearchHit,
        isExpanded: Bool = false,
        isFavorite: Bool = false
    ) -> DictionaryWordRow<EmptyView, Text> {
        searchWordRow(
            hit: hit,
            bindings: DictionaryWordRowBindings(
                isExpanded: isExpanded,
                phase: .idle,
                trailingHeadword: hit.headword,
                isFavorite: isFavorite,
                onToggle: {},
                onToggleFavorite: {},
                onCopy: { _ in }
            ),
            extras: { EmptyView() },
            resolvedContent: { _ in Text(verbatim: "") }
        )
    }

    /// The Favorites row as the Favorites view builds it.
    private func favoritesRow(
        _ word: FavoriteWord,
        isExpanded: Bool = false
    ) -> DictionaryWordRow<EmptyView, Text> {
        favoritesWordRow(
            word: word,
            bindings: DictionaryWordRowBindings(
                isExpanded: isExpanded,
                phase: .idle,
                trailingHeadword: word.headword,
                isFavorite: true,
                onToggle: {},
                onToggleFavorite: {},
                onCopy: { _ in }
            ),
            extras: { EmptyView() },
            resolvedContent: { _ in Text(verbatim: "") }
        )
    }

    // MARK: - The reading gate

    @Test("the search row shows a reading only for a kanji-written entry")
    func searchReadingGate() {
        // A kanji-written entry carries its reading beside the kanji.
        #expect(searchRow(hit(keb: "負ける", reb: "まける")).reading == "まける")
        // A kana-only entry's reading IS its headword: showing it again would
        // read as two different words.
        #expect(searchRow(hit(keb: nil, reb: "まける")).reading == nil)
    }

    @Test("the favorites row shows the reading it stored, kana-only words included")
    func favoritesReadingGate() {
        // No kanji gate here: the stored word is the stored truth, and a
        // kana-only favorite shows its kana.
        #expect(favoritesRow(word(headword: "まける", reading: "まける")).reading == "まける")
        // A word with no reading at all shows no reading line.
        #expect(favoritesRow(word(reading: nil)).reading == nil)
    }

    // MARK: - The highlights

    @Test("the search row lights up the field that matched")
    func searchHighlights() {
        // The kanji matched: the headword carries the span, the reading does not.
        let kebHit = hit(matchedField: .keb, highlightRange: 0 ..< 2)
        #expect(searchRow(kebHit).headwordHighlightRange == 0 ..< 2)
        #expect(searchRow(kebHit).readingHighlightRange == nil)

        // The reading matched: the reading carries the span.
        let rebHit = hit(matchedField: .reb, highlightRange: 0 ..< 3)
        #expect(searchRow(rebHit).readingHighlightRange == 0 ..< 3)
        #expect(searchRow(rebHit).headwordHighlightRange == nil)

        // A kana-only entry matched on its reading: the headword IS the
        // reading, so the span lands on the headword instead.
        let kanaHit = hit(keb: nil, reb: "まける", matchedField: .reb, highlightRange: 0 ..< 3)
        #expect(searchRow(kanaHit).headwordHighlightRange == 0 ..< 3)
        #expect(searchRow(kanaHit).readingHighlightRange == 0 ..< 3)
    }

    @Test("the favorites row never lights anything up")
    func favoritesHighlights() {
        let row = favoritesRow(word())
        #expect(row.headwordHighlightRange == nil)
        #expect(row.readingHighlightRange == nil)
    }

    // MARK: - The romaji

    @Test("both rows derive their romaji from the reading, so the modes spell a word alike")
    func romajiSource() {
        // Derived from the reading at render time — never a snapshot from
        // star time — on both rows alike, stranded sokuon and greeting
        // shapes included. The converter owns the spellings; the rows
        // own deriving them the same way, and omitting the line when
        // there is no reading to derive from.
        #expect(searchRow(hit(reb: "まける")).romaji == "makeru")
        #expect(favoritesRow(word()).romaji == searchRow(hit(reb: "まける")).romaji)
        #expect(
            favoritesRow(word(headword: "あっ", reading: "あっ")).romaji
                == searchRow(hit(reb: "あっ")).romaji
        )
        #expect(
            favoritesRow(word(headword: "今日は", reading: "こんにちは")).romaji
                == searchRow(hit(reb: "こんにちは")).romaji
        )
        #expect(searchRow(hit(reb: nil)).romaji == nil)
        #expect(favoritesRow(word(reading: nil)).romaji == nil)
    }

    @Test("both rows qualify matcha by the written word")
    func writtenMatchaRomaji() {
        let matchaHit = hit(keb: "抹茶", reb: "まっちゃ")
        let macchaHit = hit(keb: "待っちゃ", reb: "まっちゃ")
        let kanaHit = hit(keb: nil, reb: "まっちゃ")

        #expect(searchRow(matchaHit).romaji == "matcha")
        #expect(favoritesRow(word(headword: "抹茶", reading: "まっちゃ")).romaji == "matcha")
        #expect(searchRow(macchaHit).romaji == "maccha")
        #expect(favoritesRow(word(headword: "待っちゃ", reading: "まっちゃ")).romaji == "maccha")
        #expect(searchRow(kanaHit).romaji == "maccha")
        #expect(favoritesRow(word(headword: "まっちゃ", reading: "まっちゃ")).romaji == "maccha")
    }

    // MARK: - The headword and the controls

    @Test("the row's headword falls back to the reading, then to a dash")
    func rowHeadword() {
        #expect(searchRow(hit(keb: "負ける", reb: "まける")).headword == "負ける")
        #expect(searchRow(hit(keb: nil, reb: "まける")).headword == "まける")
        #expect(searchRow(hit(keb: nil, reb: nil)).headword == "—")
    }

    @Test("the search row's controls need a headword; the favorites row's never do")
    func trailingControls() {
        // A hit with no headword has nothing to key a favorite on, so it
        // carries neither the copy nor the star.
        #expect(searchRow(hit(keb: nil, reb: nil)).bindings.trailingHeadword == nil)
        #expect(searchRow(hit(keb: "負ける")).bindings.trailingHeadword == "負ける")
        // Every favorites row is a word.
        #expect(favoritesRow(word()).bindings.trailingHeadword == "負ける")
    }

    @Test("the favorites star is always filled; the search star is the store's answer")
    func starState() {
        #expect(favoritesRow(word()).bindings.isFavorite)
        #expect(searchRow(hit(), isFavorite: true).bindings.isFavorite)
        #expect(searchRow(hit(), isFavorite: false).bindings.isFavorite == false)
    }

    @Test("the row's accessible name is the headword it shows")
    func accessibilityHeadword() {
        #expect(searchRow(hit(keb: nil, reb: "まける")).accessibilityHeadword == "まける")
        #expect(favoritesRow(word(headword: "負ける")).accessibilityHeadword == "負ける")
    }

    // MARK: - The badge set

    @Test(
        "the badge set is the leading chip, then commonness, level, and name types, in their colors"
    )
    func badgeSet() {
        let badges = dictionaryBadges(
            leading: DictionaryBadge(text: "EXACT", color: Theme.accentPink, icon: "magnifyingglass"),
            common: true,
            jlpt: 5,
            namePosTokens: ["surname"]
        )

        #expect(badges.map(\.text) == ["EXACT", "COMMON", "≈N5", "SURNAME"])
        #expect(
            badges.suffix(3).map(\.color)
                == [Theme.dotGreen, Theme.brandViolet, Theme.brandViolet]
        )
    }

    @Test("the leading chip is the caller's: the search row's carries the magnifier, the popover's does not")
    func leadingChip() {
        let search = dictionaryBadges(
            leading: DictionaryBadge(
                text: DictionarySearchHit.MatchKind.glossWordBoundary.badgeLabel,
                color: Theme.accentPink,
                icon: "magnifyingglass"
            ),
            common: false,
            jlpt: nil,
            namePosTokens: []
        )
        #expect(search.map(\.text) == ["GLOSS"])
        #expect(search[0].icon == "magnifyingglass")
        #expect(search[0].color == Theme.accentPink)

        let popover = dictionaryBadges(
            leading: DictionaryBadge(text: "JOINED MATCH", color: Theme.brandViolet),
            common: false,
            jlpt: nil,
            namePosTokens: []
        )
        #expect(popover.map(\.text) == ["JOINED MATCH"])
        #expect(popover[0].icon == nil)
        #expect(popover[0].color == Theme.brandViolet)
    }

    @Test("the name-type mapper is the same for either source shape")
    func nameTypeMapper() {
        // A search hit's stored tokens, and an entry's sense columns, map
        // through one mapper — so the same name never wears two labels.
        let fromHit = dictionaryBadges(
            leading: nil, common: false, jlpt: nil, namePosTokens: ["fem", "surname"]
        )
        #expect(fromHit.map(\.text) == ["GIVEN NAME", "SURNAME"])

        // The entry's source shape: a JMnedict name entry's sense columns.
        let nameEntry = JMDictEntry(
            entSeq: JMDictNameEntries.ingestOffset,
            keb: "衛門", reb: "えもん", common: false, jlpt: nil,
            hatsuon: nil, accPatts: nil, zoPatts: nil,
            senses: [
                JMDictSense(
                    pos: "fem,surname", glosses: [], misc: nil,
                    restrictedKanji: nil, restrictedKana: nil
                )
            ]
        )
        #expect(JMDictNameEntries.isName(nameEntry), "the entry is a name entry")
        let fromEntry = dictionaryBadges(
            leading: nil, common: false, jlpt: nil,
            namePosTokens: nameEntry.senses.map(\.pos)
        )
        #expect(fromEntry.map(\.text) == fromHit.map(\.text))

        // A word entry carries no name types.
        #expect(dictionaryBadges(
            leading: nil, common: false, jlpt: nil, namePosTokens: []
        ).isEmpty)
    }
}
