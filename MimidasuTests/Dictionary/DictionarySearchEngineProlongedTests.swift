@testable import Mimidasu
import Testing

/// The candidate shapes a romaji query probes beyond the plain conversion:
/// the prolonged-sound and script-switch probes, the prefix-only switch probe
/// a mixed-script reading is reached by, and the apostrophe a stranded sokuon
/// reads back as.
@Suite("DictionarySearchEngine prolonged candidates", Tier2Trait())
struct DictionarySearchEngineProlongedTests {

    @Test("a dash spelling probes the marked reading and both scripts of it")
    func prolongedCandidates() {
        // The typed letters land on the plain-vowel conversion; the reading
        // stores the mark, which arrives through the dash variant's mirror.
        let candidates = DictionarySearchEngine.headwordCandidates(for: "paatii", caseHeadwords: .empty)

        let texts = Set(candidates.map(\.text))

        #expect(texts.contains("ぱあてぃい"))
        #expect(texts.contains("ぱーてぃー"))
        #expect(texts.contains("パーティー"))
        // The exact tier is what a primary-key seek answers, so it is worth
        // pinning rather than restating: the plain-vowel reading plus all seven
        // dash/loanword variants, each in both scripts (8 × 2), plus the query
        // and its uppercase probing the Latin headwords verbatim. Losing a
        // variant's exact probe — or a script-switch probe leaking into it —
        // moves this number, where `matchKind == .exact` implies
        // `probe == .exact` by construction and cannot.
        #expect(candidates.filter { candidate in candidate.probe == .exact }.count == 18)
    }

    @Test("a romaji query probes the script switches its conversion hides")
    func scriptSwitchCandidates() throws {
        let candidates = DictionarySearchEngine.headwordCandidates(
            for: "ubefurontiadaigaku", caseHeadwords: .empty
        )

        // The loanword variant うべふろんてぃあだいがく is the form whose
        // second position switches scripts, and うべフ agrees with the
        // stored reading on three scalars — everything after is prefix scan.
        let probe = try #require(candidates.first { candidate in candidate.text == "うべフ" })

        #expect(probe.probe == .prefix)
        #expect(probe.matchKind == .prefix)
    }

    @Test("a copied stranded-sokuon apostrophe probes the sokuon kana rows")
    func strandedSokuonApostropheCandidates() {
        let candidates = DictionarySearchEngine.headwordCandidates(for: "a'", caseHeadwords: .empty)
        let exact = Set(candidates.filter { candidate in candidate.probe == .exact }.map(\.text))

        // The apostrophe converts to っ, so both scripts of the reading are
        // exact candidates beside the literal spelling and its uppercase form.
        #expect(exact == ["あっ", "アッ", "a'", "A'"])
        #expect(candidates.allSatisfy { candidate in candidate.highlightScalars == 2 })
    }

    @Test("a Latin contraction's apostrophe is punctuation, not a sokuon")
    func latinContractionStaysIncomplete() throws {
        // Widening the apostrophe to っ everywhere made `you're` a fully
        // consumed kana query; its よー script-switch probe then outranked the
        // English gloss rows. The forward path never prints this apostrophe,
        // so the conversion keeps its leftover.
        let conversion = try #require(KanaRomaji.convert("you're"))

        #expect(conversion.kana == "よう")
        #expect(conversion.fullyConsumed == false)
        #expect(
            DictionarySearchEngine.romajiConversions(for: "you're")
                .filter { conversion in conversion.fullyConsumed }.isEmpty,
            "the ladder's romaji gate stays shut for the contraction"
        )
    }

    @Test("an apostrophe the forward path cannot print leaves the query incomplete",
          arguments: ["we're", "I've", "we've", "you've", "o'clock"])
    func latinContractionOtherShapes(query: String) {
        #expect(KanaRomaji.convert(query)?.fullyConsumed == false)
    }
}
