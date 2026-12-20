import Foundation
@testable import Mimidasu
import Testing

/// Expansion bookkeeping for the dictionary windows' rows, with the rules
/// that decide whether a lookup's result is still wanted: the window closed
/// (`reset()`), the row collapsed, or the word left the list (`remove`) — and
/// in each case a result landing afterwards is discarded rather than
/// re-populating a row nobody is looking at.
@Suite("FavoritesLookupState", Tier2Trait())
@MainActor
struct FavoritesLookupStateTests {

    /// A lookup pointed at a database that is not there. Expanding still moves
    /// the row to `.loading` synchronously, before the query runs, so expansion
    /// and phase are observable with no fixture — and the query that follows
    /// throws off-main, which is the case `reset()`'s generation bump exists for.
    private func state() -> FavoritesLookupState {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-favorites-lookup-missing-\(UUID().uuidString).sqlite")
        return FavoritesLookupState(lookup: JMDictLookup(resolveDatabase: { missing }))
    }

    private let word = FavoriteWord(
        headword: "見る", reading: "みる", addedAt: 0
    )

    /// A flag the gated query sets from its detached task and the test polls
    /// from the main actor, so the test never blocks a thread or calls a
    /// semaphore from an async context.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var left = false

        func markEntered() {
            lock.lock()
            defer { lock.unlock() }
            entered = true
        }

        func markLeft() {
            lock.lock()
            defer { lock.unlock() }
            left = true
        }

        var hasEntered: Bool {
            lock.lock()
            defer { lock.unlock() }
            return entered
        }

        var hasLeft: Bool {
            lock.lock()
            defer { lock.unlock() }
            return left
        }
    }

    /// A lookup whose `resolveDatabase` blocks until the test releases it, so a
    /// query is genuinely in flight across a collapse or a reset. It resolves to
    /// a path that is not there, so the query that follows the release throws —
    /// landing on the row as `.failed` if the generation bump were missing, and
    /// leaving it `.idle` when the bump is there. The gate runs on the detached
    /// task, so blocking there never touches the main actor.
    private func gatedLookup(
        release: DispatchSemaphore, gate: Gate
    ) -> JMDictLookup {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-favorites-lookup-gated-\(UUID().uuidString).sqlite")
        return JMDictLookup(resolveDatabase: {
            gate.markEntered()
            release.wait()
            gate.markLeft()
            return missing
        })
    }

    @Test("reset collapses an expanded row, idles its phase, and lets it expand again")
    func resetCollapsesExpandedRow() {
        let sut = state()
        sut.toggle(word)

        sut.reset()

        #expect(!sut.isExpanded(word))
        #expect(sut.phase(for: word) == .idle)

        sut.toggle(word)
        #expect(sut.isExpanded(word))

        let fresh = state()
        fresh.reset()
        #expect(fresh.phase(for: word) == .idle)
    }

    @Test("removing a deleted row's headword drops its expansion and phase")
    func removeDropsState() {
        let sut = state()
        sut.toggle(word)

        sut.remove(key: word.headword)

        #expect(!sut.isExpanded(word) && sut.phase(for: word) == .idle)
    }

    @Test("two rows that share a lookup are still keyed apart")
    func keysAreIndependent() {
        let sut = state()
        let candidate = LookupCandidate(text: "ポン", reading: "ポン")

        sut.toggle(key: "9994901", candidate: candidate)

        // The search window's shape: one candidate, two rows. The expansion
        // belongs to the row that was toggled, never to its sibling.
        #expect(sut.isExpanded(key: "9994901"))
        #expect(!sut.isExpanded(key: "9994902"))
        #expect(sut.phase(forKey: "9994902") == .idle)
    }

    @Test("a lookup that cannot run lands on the row as failed")
    func failedLookupLandsAsFailed() async {
        let sut = state()
        let subject = word

        sut.toggle(subject)

        #expect(await pollUntil(timeout: resultTimeout) { sut.phase(for: subject) != .loading }, "the failed lookup lands")
        if case .failed = sut.phase(for: subject) {} else {
            Issue.record("a failed open did not land as failed: \(sut.phase(for: subject))")
        }
        // A non-cancelled failure lands as a fault, never through the
        // discard hook: only a dropped or cancelled landing counts.
        #expect(sut.discardedLandings == 0)
    }

    /// An error the dictionary surface never typed — the total wrap carries
    /// its message, so the row's `.failed` text is pinned to the single
    /// copy authority rather than to a bare or mislabeled description.
    private struct Boom: LocalizedError {
        var errorDescription: String? {
            "boom"
        }
    }

    @Test("a failed landing pins the exact message text")
    func failedLandingCarriesExactText() async {
        // An unrecognized error maps through the typed surface and keeps its
        // message: never a bare `localizedDescription`, never a forged SQLite
        // label.
        let unknown = FavoritesLookupState(lookupRow: { _ in throw Boom() })
        unknown.toggle(word)
        #expect(await pollUntil(timeout: resultTimeout) { unknown.phase(for: word) != .loading })
        #expect(unknown.phase(for: word) == .failed("Unexpected dictionary error: boom."))
        #expect(unknown.discardedLandings == 0)

        // A typed fault passes through untouched and answers with the single
        // copy authority's text.
        let typed = FavoritesLookupState(lookupRow: { _ in throw DictionaryError.databaseClosed })
        typed.toggle(word)
        #expect(await pollUntil(timeout: resultTimeout) { typed.phase(for: word) != .loading })
        #expect(typed.phase(for: word) == .failed("JMDict database has been closed."))
        #expect(typed.discardedLandings == 0)
    }

    @Test("a landed lookup resolves the row's phase")
    func landedLookupResolves() async throws {
        let fixture = try JMDictFixtureDatabase.build()
        defer { fixture.remove() }
        let url = fixture.url
        let sut = FavoritesLookupState(lookup: JMDictLookup(resolveDatabase: { url }))
        let word = FavoriteWord(
            headword: "尾", reading: "お", addedAt: 0
        )

        sut.toggle(word)

        #expect(await pollUntil(timeout: resultTimeout) { sut.phase(for: word) != .loading }, "the fixture hit lands")
        if case .resolved = sut.phase(for: word) {} else {
            Issue.record("a fixture hit did not resolve: \(sut.phase(for: word))")
        }
    }

    @Test("a landed lookup with no hit marks the row not found")
    func landedLookupWithoutHitMarksNotFound() async throws {
        let fixture = try JMDictFixtureDatabase.build()
        defer { fixture.remove() }
        let url = fixture.url
        let sut = FavoritesLookupState(lookup: JMDictLookup(resolveDatabase: { url }))
        let word = FavoriteWord(
            headword: "あああああ", reading: "あああああ", addedAt: 0
        )

        sut.toggle(word)

        #expect(await pollUntil(timeout: resultTimeout) { sut.phase(for: word) != .loading }, "the miss lands")
        #expect(sut.phase(for: word) == .notFound)
    }

    /// Releases the gated query and waits until its landing has actually been
    /// attempted. The three waits are each on observed state, never on a fixed
    /// delay: the query entering, the query leaving, and — the one that
    /// matters — the generation guard counting the discard in
    /// `discardedLandings`. That last poll is what makes the tests
    /// deterministic, and what makes a *deleted* guard fail them: with the
    /// guard gone nothing ever counts, so the poll times out instead of the
    /// assertion passing vacuously.
    private func releaseAndAwaitDiscard(
        _ release: DispatchSemaphore, gate: Gate, sut: FavoritesLookupState
    ) async {
        #expect(await pollUntil(timeout: resultTimeout) { gate.hasEntered }, "the gated query starts")
        release.signal()
        #expect(await pollUntil(timeout: resultTimeout) { gate.hasLeft }, "the gated query leaves")
        #expect(await pollUntil(timeout: resultTimeout) { sut.discardedLandings == 1 }, "the stale landing counts as discarded")
    }

    @Test("a lookup that lands after its row collapsed is discarded")
    func staleResultAfterCollapseIsDiscarded() async {
        let release = DispatchSemaphore(value: 0)
        let gate = Gate()
        let sut = FavoritesLookupState(lookup: gatedLookup(release: release, gate: gate))
        sut.toggle(word) // in flight, blocked on `release`
        sut.toggle(word) // collapsed, generation bumped

        await releaseAndAwaitDiscard(release, gate: gate, sut: sut)

        // Still idle: the in-flight result found a stale generation and was
        // dropped rather than re-populating a row that was collapsed.
        #expect(sut.phase(for: word) == .idle)
    }

    @Test("a lookup that lands after reset is discarded")
    func staleResultAfterResetIsDiscarded() async {
        let release = DispatchSemaphore(value: 0)
        let gate = Gate()
        let sut = FavoritesLookupState(lookup: gatedLookup(release: release, gate: gate))
        sut.toggle(word)

        sut.reset()
        await releaseAndAwaitDiscard(release, gate: gate, sut: sut)

        #expect(sut.phase(for: word) == .idle)
    }

    @Test("a cancelled landing collapses the row and leaves the discard hook untouched")
    func cancelledLandingCollapsesRow() async {
        let sut = FavoritesLookupState(lookupRow: { _ in throw CancellationError() })
        sut.toggle(word)
        #expect(sut.isExpanded(word))

        #expect(
            await pollUntil(timeout: resultTimeout) { !sut.isExpanded(word) },
            "the cancelled landing collapses the row"
        )
        #expect(sut.phase(for: word) == .idle)
        #expect(sut.discardedLandings == 0)
    }
}
