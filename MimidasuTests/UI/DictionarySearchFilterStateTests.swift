@testable import Mimidasu
import Testing

/// A filter press through `state.apply` re-pages to the first page: the
/// funnel resets the window before the filtered search runs, so a press
/// after Load-more never shows a window deepened against the old answer.
/// The selection transitions themselves are owned by the pure filter
/// transition suite; this suite keeps only the stateful re-page wiring.
@MainActor
@Suite("DictionarySearchFilterState", Tier2Trait())
struct DictionarySearchFilterStateTests {
    @Test("a filter press re-pages to the first page")
    func filterPressResetsTheWindow() async throws {
        let fixture = try DictionarySearchStateFixture(extraWords: JMDictFixtureDatabase.bulkWords(
            count: 120, readingPrefix: "かん", startingAt: 9_993_000
        ))
        let state = fixture.state

        state.query = "かん"
        #expect(await pollUntil { state.outcome.hits.count == 120 }, "the paged search lands")
        state.loadMore()
        #expect(state.page.hits.count == 2 * DictionarySearchEngine.pageSize)

        // Without the reset this press runs a 100-row scan and shows 100
        // rows; with it the filtered answer starts one page deep.
        state.apply(.toggleCommonOnly)

        #expect(state.window.limit == DictionarySearchEngine.pageSize, "a filter press re-pages")
        #expect(
            await pollUntil { state.outcome.matchedCount == 40 && state.isSearching == false },
            "the filtered search lands its exact total"
        )
        #expect(state.outcome.hits.allSatisfy { hit in hit.common })
        #expect(state.outcome.hits.isEmpty == false)
        #expect(state.outcome.isFloor == false)
    }
}
