import Foundation
@testable import Mimidasu
import Testing

// Seam tests for the Lookup Display resolver: tap-to-verdict cases (found,
// join-lead, lemma-lead, split-only demotion, favorites on not-found, bare
// miss, no hit), drift fail-closed, and the fault map. Every test asserts
// observable outcomes through the module interface — Display, Also/Related
// ordering, warning surface, fault — over the fixture database, without
// constructing app state. Three suites share this harness — this file holds
// the core tap-to-verdict one, the re-anchor resolutions live in
// `LookupDisplayReanchorTests`, and the fault map lives in its own file — so
// no suite body or file trips the length gates.

final class LookupDisplayHarness {
    let fixture: JMDictFixtureDatabase.Built

    init() throws {
        fixture = try JMDictFixtureDatabase.build()
    }

    deinit {
        fixture.remove()
    }

    func makeDisplay(resolveDatabase: (@Sendable () -> URL?)? = nil) -> LookupDisplay {
        let url = fixture.url
        let engine = JMDictLookup(resolveDatabase: resolveDatabase ?? { [url] in url })
        return LookupDisplay(lookup: engine)
    }

    /// お in お土産: the tapped surface お leads, then the forward join
    /// お土産 — both hit in the fixture.
    func requestO() -> TapLookupRequest {
        TapLookupRequest(
            segments: [
                LookupSegment(surface: "お"),
                LookupSegment(surface: "土産", lemma: "土産")
            ],
            tappedAt: 0,
            sentenceText: "お土産",
            surface: "お"
        )
    }

    /// A single kana segment resolving to the あめ homograph pair.
    func requestAme() -> TapLookupRequest {
        TapLookupRequest(segments: [LookupSegment(surface: "あめ")], tappedAt: 0, sentenceText: "あめ", surface: "あめ")
    }
}

/// Unwraps a pinnable resolve landing — `.found` or `.notFound` — and records
/// the actual landing when it is anything else (a bare miss, a failure, or a
/// dropped tap), so each caller keeps its own expectation about what it asked
/// for.
func requirePinnable(_ answer: LookupAnswer?) -> LookupAnswer? {
    guard let answer else {
        Issue.record("expected a pinnable answer, got nil")
        return nil
    }
    switch answer {
    case .found, .notFound:
        return answer
    case .noHit, .failure:
        Issue.record("expected a pinnable answer, got \(answer)")
        return nil
    }
}

/// The entry index a pinnable answer pins at: the pager start the session
/// opens on — the popover and the pinned card page together from the first
/// entry.
func pagerStart(for answer: LookupAnswer) -> Int {
    LookupPresentation.initial(content: answer, entryIndex: 0).entryIndex
}

@Suite("LookupDisplay", Tier2Trait())
final class LookupDisplayTests {
    private let harness: LookupDisplayHarness

    init() throws {
        harness = try LookupDisplayHarness()
    }

    @Test("a found tap shows the display with its also hits from the first entry")
    func foundTapShowsDisplayWithAlso() async {
        let display = harness.makeDisplay()

        let answer = await display.resolve(harness.requestO(), favorites: .empty)

        guard let content = requirePinnable(answer) else {
            Issue.record("expected a pinnable answer, got \(String(describing: answer))")
            return
        }
        #expect(pagerStart(for: content) == 0)
        #expect(content.displayResult?.matched == "お")
        #expect(content.fallbackResults.map(\.matched) == ["お土産"])
        guard case let .found(_, _, origin) = content else {
            Issue.record("expected found content")
            return
        }
        #expect(origin == .tappedSurface)
    }

    @Test("a join lead shows the compound as found with the join origin")
    func joinLeadShowsJoinedMatch() async {
        let display = harness.makeDisplay()
        let request = TapLookupRequest(
            segments: [
                LookupSegment(surface: "お土"),
                LookupSegment(surface: "産", lemma: "産")
            ],
            tappedAt: 0,
            sentenceText: "お土産",
            surface: "お土"
        )

        let answer = await display.resolve(request, favorites: .empty)

        guard let content = requirePinnable(answer) else {
            Issue.record("expected a pinnable answer, got \(String(describing: answer))")
            return
        }
        #expect(pagerStart(for: content) == 0)
        #expect(content.displayResult?.matched == "お土産")
        guard case let .found(_, _, origin) = content else {
            Issue.record("expected found content")
            return
        }
        #expect(origin == .join)
    }

    @Test("a lemma tap resolves with the tapped-lemma origin and leads on the starred form")
    func lemmaTapPromotesStarredDictionaryForm() async {
        let display = harness.makeDisplay()
        let request = TapLookupRequest(
            segments: [LookupSegment(surface: "食べた", lemma: "食べる")],
            tappedAt: 0,
            sentenceText: "食べた",
            surface: "食べた"
        )
        let favorites = FavoriteIdentity(keys: [ReadingAlignment.compatibilityComposed("食べる")])

        let plain = await display.resolve(request, favorites: .empty)
        let favorited = await display.resolve(request, favorites: favorites)

        guard let plainContent = requirePinnable(plain),
              case let .found(plainResult, _, plainOrigin) = plainContent
        else {
            Issue.record("expected a found answer, got \(String(describing: plain))")
            return
        }
        #expect(pagerStart(for: plainContent) == 0)
        #expect(plainResult.matched == "食べる")
        #expect(plainOrigin == .tappedLemma)

        guard let content = requirePinnable(favorited),
              case let .found(result, _, origin) = content
        else {
            Issue.record("expected a found answer, got \(String(describing: favorited))")
            return
        }
        #expect(pagerStart(for: content) == 0)
        #expect(origin == .tappedLemma)
        #expect(result.matched == "食べる")
        #expect(result.entries.first?.keb == "食べる")
        #expect(favorites.leads(result))
    }

    @Test("a split-only tap demotes to related, and favorites leave it unpromoted")
    func splitOnlyDemotesToRelatedWithoutFavoritePromotion() async {
        let display = harness.makeDisplay()
        let request = TapLookupRequest(
            segments: [LookupSegment(surface: "雨尾")],
            tappedAt: 0,
            sentenceText: "雨尾",
            surface: "雨尾"
        )
        let favorites = FavoriteIdentity(keys: [ReadingAlignment.compatibilityComposed("雨")])

        let plain = await display.resolve(request, favorites: .empty)
        let favorited = await display.resolve(request, favorites: favorites)

        guard let plainContent = requirePinnable(plain),
              let favoritedContent = requirePinnable(favorited)
        else {
            Issue.record("expected pinnable answers, got \(String(describing: plain)) / \(String(describing: favorited))")
            return
        }
        guard case let .notFound(plainSurface, plainRelated) = plainContent,
              case let .notFound(surface, related) = favoritedContent
        else {
            Issue.record("expected not-found content")
            return
        }
        #expect(pagerStart(for: plainContent) == 0)
        #expect(pagerStart(for: favoritedContent) == 0)
        #expect(plainSurface == "雨尾")
        #expect(surface == "雨尾")
        #expect(related.map(\.matched) == ["雨", "尾"])
        #expect(related == plainRelated)
    }

    @Test("a related pill does not hoist a favorite matched through an alternate writing")
    func notFoundRelatedDoesNotHoistAlternateWritingFavorite() async {
        // 前无 misses, so its 前 split is demoted to related. The favorite 先
        // entry 9990050 reaches that result only through its alternate
        // writing 前 — not through the writing it is starred by — so
        // promotion leaves the surface match 9990060 (前/まえ) leading and
        // the starred entry present behind it. Related results are always
        // kanji-split results, so this negative arm is the whole resolve-
        // level story: every eligible favorite there already leads (uniform
        // keys), and every buried favorite is ineligible by this rule.
        let request = TapLookupRequest(
            segments: [LookupSegment(surface: "前无")],
            tappedAt: 0,
            sentenceText: "前无",
            surface: "前无"
        )
        let favorites = FavoriteIdentity(keys: [ReadingAlignment.compatibilityComposed("先")])
        let answer = await harness.makeDisplay().resolve(request, favorites: favorites)
        guard let content = requirePinnable(answer),
              case let .notFound(surface, related) = content
        else {
            Issue.record("expected a not-found answer, got \(String(describing: answer))")
            return
        }
        #expect(surface == "前无")
        #expect(related.first?.matched == "前")
        #expect(related.first?.entries.first?.keb == "前")
        #expect(related.first?.entries.map(\.entSeq) == [9_990_060, 9_990_050])
        #expect(content.displayResult == nil)
    }

    @Test("a word nothing resolves warns with the tapped surface")
    func unknownWordWarns() async {
        let display = harness.makeDisplay()
        let request = TapLookupRequest(
            segments: [LookupSegment(surface: "xyz")],
            tappedAt: 0,
            sentenceText: "xyz",
            surface: "xyz"
        )

        let answer = await display.resolve(request, favorites: .empty)

        #expect(answer == .noHit(surface: "xyz"))
    }

    @Test("a drifted tap fails closed to the warning pill")
    func driftedTapFailsClosed() async {
        let display = harness.makeDisplay()
        let request = TapLookupRequest(
            segments: [
                LookupSegment(surface: "お"),
                LookupSegment(surface: "土産", lemma: "土産")
            ],
            tappedAt: 0,
            sentenceText: "お土産",
            surface: "xyz"
        )

        let answer = await display.resolve(request, favorites: .empty)

        #expect(answer == .noHit(surface: "xyz"))
    }

    @Test("a sentence-drifted tap suppresses joins but keeps singles")
    func sentenceDriftSuppressesJoins() async {
        let display = harness.makeDisplay()
        let request = TapLookupRequest(
            segments: [
                LookupSegment(surface: "お"),
                LookupSegment(surface: "土産", lemma: "土産")
            ],
            tappedAt: 0,
            sentenceText: "お 茶 土産",
            surface: "お"
        )

        let answer = await display.resolve(request, favorites: .empty)

        guard let content = requirePinnable(answer) else {
            Issue.record("expected a pinnable answer, got \(String(describing: answer))")
            return
        }
        #expect(content.displayResult?.matched == "お")
        #expect(content.fallbackResults.isEmpty)
    }

    @Test("a favorited entry leads the pager, so あめ opens 雨 rather than 飴")
    func favoriteLeadsPager() async {
        let display = harness.makeDisplay()
        let request = harness.requestAme()

        let answer = await display.resolve(
            request, favorites: FavoriteIdentity(keys: [ReadingAlignment.compatibilityComposed("雨")])
        )

        guard let content = requirePinnable(answer) else {
            Issue.record("expected a pinnable answer, got \(String(describing: answer))")
            return
        }
        #expect(pagerStart(for: content) == 0)
        #expect(content.displayResult?.entries.first?.keb == "雨")
    }
}
