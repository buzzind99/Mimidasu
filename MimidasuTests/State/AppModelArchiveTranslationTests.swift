import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests `AppModel`'s bulk archive-translation surface over a seeded
/// in-temp store: the fill-missing run and its write-back, the progress
/// card that morphs into the run's summary, the failure summary's retry
/// (including one begun after its archive left the pane), the cloud
/// disclosure confirm/decline, the pre-armed Apple session, the run and
/// card that survive archive boundaries, the one-job-at-a-time refusal,
/// and the unavailable-engine report. Scripted engine doubles make every
/// run deterministic; a permit gate parks runs mid-sentence. The
/// store-backed runs (lost writes, complete-language re-runs, count reads)
/// live in the sibling suite.
@MainActor
@Suite("AppModelArchiveTranslation", Tier2Trait())
struct AppModelArchiveTranslationTests {

    // MARK: - Progress card

    @Test("the progress card advances in place and morphs into the all-success summary")
    func progressCardMorphsIntoSummary() async {
        let sut = await makeSUT()
        let gate = CountingGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) { archiveToast(sut.model)?.progress != nil },
            "the started event posts the progress card"
        )

        let started = archiveToast(sut.model)
        #expect(started?.style == .info)
        #expect(started?.title == "Translating to Français…")
        #expect(started?.body == "Google Translate · 0/3 sentences")
        #expect(started?.action?.label == "Cancel")
        #expect(
            sut.model.archiveTranslationJob.runProgress
                == ArchiveTranslationJobFixtures.makeRunProgress(kind: .google, processed: 0, total: 3),
            "the running status's progress is a separate observable at zero"
        )
        let cardID = started?.id

        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.progress == ToastCenter.ToastProgress(done: 1, total: 3)
            },
            "the first landing advances the bar in place"
        )
        let advanced = archiveToast(sut.model)
        #expect(advanced?.body == "Google Translate · 1/3 sentences")
        #expect(advanced?.id == cardID, "a keyed re-post keeps the card's identity")

        gate.release()
        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.title == "Archive translation finished"
            },
            "the same key holds the run's summary"
        )
        let summary = archiveToast(sut.model)
        #expect(summary?.body == "Translated 3 sentences to Français")
        #expect(summary?.progress == nil)
        #expect(summary?.action == nil, "the all-success summary carries no action")
        #expect(summary?.autoDismisses == true, "the plain summary auto-dismisses")
        #expect(summary?.id == cardID, "the summary replaced the progress card in place")
        #expect(sut.model.archiveTranslationJob.runProgress == nil, "the progress clears with the run")
    }

    // MARK: - Failures

    @Test("the failure summary's retry re-runs exactly the failed sentence without a disclosure")
    func failureSummaryRetryRerunsFailedSentence() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        engine.fail(on: ["さようなら"])
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.title == "Archive translation finished"
                    && !sut.model.archiveTranslationRunning
            },
            "the failure summary lands"
        )

        let summary = archiveToast(sut.model)
        #expect(summary?.body == "2/3 translated to Français · 1 failed")
        #expect(summary?.action?.label == "Retry failed sentences")
        #expect(summary?.autoDismisses == false, "the failure summary waits for its retry")

        // A deliberate held intent survives the retry: the retry neither
        // re-raises the disclosure nor clears what is staged for another
        // sheet.
        sut.model.translationSession.providerAwaitingDisclosure = .retranslateEngine(.deepl)
        engine.clearFailures()
        summary?.action?.handler()

        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.body == "Translated 1 sentence to Français"
                    && !sut.model.archiveTranslationRunning
            },
            "the retry lands the previously failed sentence"
        )
        #expect(
            engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"], ["さようなら"]],
            "the second run sends exactly the failed index"
        )
        #expect(
            sut.model.pane.entries.allSatisfy { entry in entry.translation(for: "fr") != nil },
            "every row now carries a translation"
        )
        #expect(
            sut.model.translationSession.providerAwaitingDisclosure == .retranslateEngine(.deepl),
            "the retry leaves the held disclosure intent untouched"
        )
    }

    @Test("a failure card survives close and reopen, and retries from another open session")
    func failureCardSurvivesCloseAndRetriesFromAnotherOpenSession() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        engine.fail(on: ["さようなら"])
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.title == "Archive translation finished"
                    && !sut.model.archiveTranslationRunning
            },
            "the failure summary lands"
        )
        #expect(
            sut.model.archiveTranslationJob.failureIndexes == [1],
            "the run finishes with one failure"
        )
        let failureCard = archiveToast(sut.model)
        #expect(failureCard?.action != nil, "the failure card is up and waits")

        sut.model.closeArchive()

        #expect(
            archiveToast(sut.model)?.id == failureCard?.id,
            "the card stays up with the archive closed"
        )

        sut.model.openArchiveSession(id: sut.id)

        #expect(
            archiveToast(sut.model)?.id == failureCard?.id,
            "the card stays up when the run's archive reopens"
        )

        let otherID = appendArchive(to: sut.store)
        sut.model.openArchiveSession(id: otherID)
        #expect(sut.model.pane.openArchive?.id == otherID, "the other archive is open")
        #expect(
            archiveToast(sut.model)?.id == failureCard?.id,
            "the card stays up while another session is open"
        )

        engine.clearFailures()
        archiveToast(sut.model)?.action?.handler()

        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.body == "Translated 1 sentence to Français"
                    && !sut.model.archiveTranslationRunning
            },
            "the retry from another open session lands the failed sentence"
        )
        #expect(
            engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"], ["さようなら"]],
            "the retry sends exactly the failed index"
        )
        #expect(
            sut.model.archiveTranslationJob.lastRun?.request.sessionID == sut.id,
            "the retry stays on the original run's archive"
        )
        expectStoredEntries(sut.store, id: sut.id, count: 3, "the retry lands into the run's own archive") { entry in
            entry.translation(for: "fr") != nil
        }
        expectStoredEntries(sut.store, id: otherID, count: 1, "the open session is never modified") { entry in
            entry.translations.isEmpty
        }
    }

    @Test("retrying a run whose session left the archive posts the unavailable toast")
    func retryAfterSessionDeletedPostsUnavailable() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        engine.fail(on: ["さようなら"])
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.title == "Archive translation finished"
                    && !sut.model.archiveTranslationRunning
            },
            "the failure summary lands"
        )
        #expect(
            sut.model.archiveTranslationJob.failureIndexes == [1],
            "the run finishes with one failure"
        )

        #expect(sut.store.delete(id: sut.id), "the session leaves the archive")
        sut.model.retryFailedArchiveTranslation()

        #expect(
            archiveToast(sut.model)?.body == "This session is no longer in the archive.",
            "the retry refuses against the missing session"
        )
        #expect(
            sut.model.archiveTranslationJob.failureIndexes == [1],
            "no new run claims after the refusal"
        )
    }

    private func storedEntries(_ store: ArchiveStore, id: Int64) -> [SessionEntry] {
        store.requireSession(id: id)?.entries ?? []
    }

    /// Pins the stored entry count before checking every entry, so a
    /// failed or absent read (collapsed to `[]`) cannot pass the
    /// `allSatisfy` vacuously.
    private func expectStoredEntries(
        _ store: ArchiveStore, id: Int64, count: Int, _ message: Comment,
        matching predicate: @escaping (SessionEntry) -> Bool
    ) {
        let entries = storedEntries(store, id: id)
        #expect(entries.count == count, "stored entry count for session \(id): expected \(count)")
        #expect(entries.allSatisfy(predicate), message)
    }
}

/// The boundary-and-cancel, unavailable-engine, lost-write, and
/// completeness cases of the suite, split from the main declaration at the
/// type-body-length gate.
extension AppModelArchiveTranslationTests {

    // MARK: - Apple route

    @Test("an Apple start flies the pre-armed dedicated session and stamps fast")
    func appleStartUsesArmedSession() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        // The host's hand-over precedes the start, so the run acquires the
        // stored session instead of waiting out an arm window.
        sut.model.retranslate.appleSessions.arm(kind: .appleFast, target: "fr")
        sut.model.retranslate.appleSessions.retranslateSessionArrived(kind: .appleFast, engine: engine)
        #expect(
            sut.model.retranslate.appleSessions.engine(for: .appleFast, target: "fr") != nil,
            "the hand-over stores the session"
        )

        sut.model.beginArchiveTranslation(engine: .appleFast, lang: "fr")

        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "the armed session serves the whole run"
        )
        #expect(sut.model.archiveTranslationJob.lastRun?.kind == .appleFast)
        #expect(
            sut.model.pane.entries.compactMap { entry in entry.translation(for: "fr")?.engine }
                == [.appleFast, .appleFast, .appleFast],
            "every landed row is stamped fast"
        )
    }

    // MARK: - Archive boundaries and cancel

    @Test("closing the archive keeps the run and its card, and the walk completes")
    func closeKeepsTheRunAndItsCard() async {
        let sut = await makeSUT()
        let gate = CountingGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationRunning && engine.recordedBatches.count == 1
            },
            "the run starts and parks on its first sentence"
        )
        let cardID = archiveToast(sut.model)?.id
        #expect(cardID != nil, "the started event posts the progress card")

        sut.model.closeArchive()

        #expect(sut.model.archiveTranslationRunning, "the close keeps the run claimed")
        #expect(archiveToast(sut.model)?.id == cardID, "the card stays with the run")
        gate.release()
        gate.release()
        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.title == "Archive translation finished"
                    && !sut.model.archiveTranslationRunning
            },
            "the released run walks every sentence"
        )
        #expect(
            engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"]],
            "every sentence is still sent after the close"
        )
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.map { entry in entry.translations } == expectedFRLandings,
            "every landing persists under its own archive's id"
        )
    }

    @Test("the progress card's Cancel action stops the run and keeps the partial rows")
    func toastCancelActionStopsRun() async {
        let sut = await makeSUT()
        let gate = CountingGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationRunning && engine.recordedBatches.count == 1
            },
            "the run starts and parks on its first sentence"
        )
        #expect(archiveToast(sut.model)?.action != nil, "the progress card carries the Cancel action")

        archiveToast(sut.model)?.action?.handler()

        #expect(archiveToast(sut.model) == nil, "the cancel dismisses the card")
        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) { !sut.model.archiveTranslationRunning },
            "the released run winds down"
        )
        #expect(engine.recordedBatches.count == 1, "no sentence starts after the cancel")
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.first?.translations
                == [SentenceTranslation(lang: "fr", text: "T:こんにちは", engine: .google)],
            "the airborne result still persists"
        )
    }

    @Test("deleting the running session is refused until the run ends")
    func deletingRunningSessionIsRefused() async {
        let sut = await makeSUT()
        let gate = CountingGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationRunning && engine.recordedBatches.count == 1
            },
            "the run starts and parks on its first sentence"
        )

        sut.model.deleteArchive(id: sut.id)

        #expect(sut.model.pane.openArchive?.id == sut.id, "the open archive stays")
        #expect(((try? sut.store.sessionResult(id: sut.id).get()) ?? nil) != nil, "the session stays in the archive")
        #expect(sut.model.archiveTranslationRunning, "the run stays claimed")
        #expect(archiveToast(sut.model) != nil, "the run's card stays up")
        gate.release()
        gate.release()
        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(sut.model)?.title == "Archive translation finished"
                    && !sut.model.archiveTranslationRunning
            },
            "the released run walks every sentence"
        )
        #expect(
            engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"]],
            "the refused delete never interrupts the run"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveUnavailable },
            "the run's completed writes never post the archive warning"
        )

        sut.model.deleteArchive(id: sut.id)

        #expect(sut.model.pane.openArchive == nil, "the delete after the run closes the archive")
        #expect(sut.store.requireSession(id: sut.id) == nil, "the delete after the run removes it")
    }

    // MARK: - One job at a time

    @Test("a claimed run keeps a second start and the per-row lane out")
    func claimedRunRefusesSecondStartAndLane() async {
        let sut = await makeSUT()
        let gate = CountingGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationRunning && engine.recordedBatches.count == 1
            },
            "the run claims the slot and parks"
        )
        let claimed = sut.model.archiveTranslationJob.activity.runStatus

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        sut.model.retranslate.retranslateSentence(sut.model.pane.entries[1].sentence)

        #expect(sut.model.archiveTranslationJob.activity.runStatus == claimed, "the second start is refused")
        #expect(engine.recordedBatches == [["こんにちは"]], "only the claimed run's flight is airborne")
        #expect(sut.model.retranslate.pendingRetranslations.isEmpty, "the per-row lane never takes a marker")
        #expect(retranslateToast(sut.model) == nil, "the per-row lane never reports")

        gate.release()
        gate.release()
        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "the claimed run finishes alone"
        )
    }

    // MARK: - Claim window

    @Test("the claim window reads running from the click, before any resolution")
    func claimWindowReadsRunningFromTheClick() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")

        #expect(sut.model.archiveTranslationRunning, "the claimed run is visible from the click")
        #expect(
            sut.model.archiveTranslationJob.activity.runStatus
                == ArchiveTranslationJobFixtures.makeStatus(sessionID: sut.id, lang: "fr", engine: .google),
            "the claimed status names the run from the click"
        )
        #expect(
            sut.model.archiveTranslationJob.runProgress == nil,
            "the claim publishes no progress before the walk"
        )

        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "the claimed run drains to completion"
        )
    }

    // MARK: - Unavailable engine

    @Test("an external start with no engine reports unavailable and starts nothing")
    func unavailableEngineReportsAndStartsNothing() async {
        let sut = await makeSUT()
        // The stored key admits the route; the factory's nil is the build
        // failure the run reports.
        try? sut.model.translationSettings.saveKey("sk-test-google", for: .google)
        sut.model.retranslate.retranslateEngineFactory = { _, _ in nil }

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")

        #expect(
            await pollUntil(timeout: resultTimeout) { archiveToast(sut.model) != nil },
            "the unavailable report lands"
        )
        let toast = archiveToast(sut.model)
        #expect(toast?.style == .yellowAuto)
        #expect(toast?.title == "Archive translation unavailable", "the run's own copy, not the retry key's")
        #expect(toast?.body == "Couldn't build a Google Translate engine — try again in a moment.")
        #expect(toast?.progress == nil, "no progress card is ever posted")
        #expect(retranslateToast(sut.model) == nil, "the per-row lane's key is untouched")
        #expect(!sut.model.archiveTranslationRunning, "the claim releases with the report")
        #expect(
            ((try? sut.model.archive.sessionResult(id: sut.id).get()) ?? nil)?.entries.allSatisfy { entry in entry.translations.isEmpty }
                == true
        )
    }

    // MARK: - Open-archive snapshot

    @Test("a bulk start sees translations landed after the archive opened")
    func bulkStartSeesTranslationsLandedAfterOpen() async {
        let sut = await makeSUT(translations: [0: "T:こんにちは"])
        let engine = ScriptedArchiveEngine()
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 2) },
            "the first run fills the sentences missing when the archive opened"
        )
        #expect(
            sut.model.pane.openArchive?.summary.languageCount(for: "fr")?.translated == 3,
            "the summary reads complete after the fill"
        )
        #expect(
            sut.model.openArchiveLanguageSet?.isComplete("fr") == true
                && sut.model.openArchiveLanguageSet?.sendCount("fr") == 3,
            "the language set reads complete and a rerun re-sends the full session"
        )

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationJob.lastRun?.request.scope == .all
            },
            "the second run reads the pane's current rows, not the open-time snapshot"
        )
        #expect(
            sut.model.archiveTranslationJob.lastRun?.request.translated == Set([0, 1, 2]),
            "every sentence is known to be translated"
        )
        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "a complete language gets a fresh full pass"
        )
    }

    @Test("a fully-translated pane re-sends the whole session despite a stale incomplete summary")
    func fullyTranslatedPaneResendsWholeSessionDespiteStaleSummary() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        install(engine, for: .google, on: sut.model)

        // The pane rows land their translations while the projection's
        // summary refresh faults — the same disagreement a `.readFailed`
        // leaves behind: the open summary keeps its open-time counts while
        // the entries carry every landing.
        for (index, translations) in expectedFRLandings.enumerated() {
            sut.model.pane.land(translations[0], index: index)
        }
        #expect(sut.model.pane.openArchive?.summary.languageCount(for: "fr")?.translated == 0)
        #expect(sut.model.pane.entries.allSatisfy { entry in entry.translation(for: "fr") != nil })

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")

        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationJob.lastRun?.request.scope == .all
            },
            "the scope derives from the entries snapshot, not the stale summary"
        )
        #expect(
            sut.model.archiveTranslationJob.lastRun?.request.translated == Set([0, 1, 2]),
            "every sentence is known to be translated"
        )
        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "a fully-translated set re-sends the whole session"
        )
        #expect(
            engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"]],
            "the walk re-sends every sentence"
        )
    }
}

extension AppModelArchiveTranslationTests {

    // MARK: - Paused toast

    @Test("the paused toast holds through an airborne landing and clears when the probe launches")
    func pausedToastHoldsThroughAirborneLandingAndClearsAtProbeLaunch() async {
        let run = await beginRateLimitedRun()

        #expect(
            await pollUntil(timeout: resultTimeout) { run.fake.enteredCount == 2 },
            "the prime wave fills the cap of two"
        )

        run.engineGate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(run.sut.model)?.title == "Paused — rate limited"
                    && archiveToast(run.sut.model)?.body == "Archive translation resumes automatically"
            },
            "the rate-limited first flight pauses the progress card"
        )

        #expect(
            await landAirborneSibling(sut: run.sut, engineGate: run.engineGate),
            "the airborne sibling lands during the cooldown"
        )
        #expect(
            archiveToast(run.sut.model)?.title == "Paused — rate limited",
            "the paused copy survives the airborne landing"
        )
        #expect(archiveToast(run.sut.model)?.body == "Archive translation resumes automatically")

        #expect(
            await pollUntil(timeout: resultTimeout) { run.sleepGate.parkCount >= 1 },
            "the emptied pool parks in the cooldown wait"
        )
        run.clock.advance(by: .seconds(61))
        run.sleepGate.releaseAll()
        #expect(
            await pollUntil(timeout: resultTimeout) { run.fake.enteredCount == 3 },
            "the probe sentence enters the engine once the cooldown expires"
        )
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(run.sut.model)?.title.hasPrefix("Translating to") == true
            },
            "the probe launch restores the progress copy"
        )

        for _ in 0 ..< 5 {
            run.engineGate.release()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) {
                !run.sut.model.archiveTranslationRunning
                    && run.sut.model.archiveTranslationJob.translatedCount == 2
            },
            "the resumed run drains to idle with both successes counted"
        )
        #expect(
            run.sut.model.archiveTranslationJob.failureIndexes == [0],
            "the rate-limited sentence is the run's one recorded failure"
        )
    }

    /// Installs the fake clock/sleep and the scripted engine, then begins
    /// the capped run. The pieces stay with the caller because the later
    /// phases release the gates and advance the clock themselves.
    private func beginRateLimitedRun() async -> RateLimitedRunDrive {
        let sut = await makeSUT()
        sut.model.translationSettings.archiveConcurrencyLevel = .two

        // The cooldown runs on the fake clock and a gate-parked sleep, so
        // the pause stays frozen until the test advances time itself — a
        // real sleep would expire inside the assertions that follow.
        let clock = FakeClock()
        let sleepGate = SleepGate()
        sut.model.archiveTranslationJob.now = { clock.now() }
        sut.model.archiveTranslationJob.sleep = { _ in await sleepGate.park() }

        let engineGate = CountingGate()
        let fake = PeakTrackingEngine(gate: engineGate)
        fake.script(
            text: "こんにちは",
            outcome: .throwError(.rateLimited),
            hookValue: 60,
            hookFires: 1
        )
        try? sut.model.translationSettings.saveKey("sk-test-openai", for: .openai)
        sut.model.retranslate.retranslateEngineFactory = { requested, _ in requested == .openai ? fake : nil }

        sut.model.beginArchiveTranslation(engine: .openai, lang: "fr", sessionID: sut.id)
        return RateLimitedRunDrive(
            sut: sut, clock: clock, sleepGate: sleepGate, engineGate: engineGate, fake: fake
        )
    }

    /// Releases the airborne sibling and reports whether its landing
    /// arrived while the cooldown freeze holds.
    private func landAirborneSibling(
        sut: ArchiveTranslationSUT, engineGate: CountingGate
    ) async -> Bool {
        engineGate.release()
        return await pollUntil(timeout: resultTimeout) {
            sut.model.archiveTranslationJob.translatedCount == 1
        }
    }
}

// MARK: - Paused-toast run doubles

/// The pieces of a begun rate-limited run that later phases drive by
/// releasing gates and advancing the clock.
private struct RateLimitedRunDrive {
    let sut: ArchiveTranslationSUT
    let clock: FakeClock
    let sleepGate: SleepGate
    let engineGate: CountingGate
    let fake: PeakTrackingEngine
}

/// A manually advanced clock for the cooldown wait: the job reads `now`
/// on the main actor while the test advances time between polls, so the
/// instant is mutex-guarded rather than actor-bound.
private final class FakeClock: @unchecked Sendable {
    private let instant = Mutex<ContinuousClock.Instant>(ContinuousClock.now)

    func now() -> ContinuousClock.Instant {
        instant.withLock { current in current }
    }

    func advance(by duration: Duration) {
        instant.withLock { current in current += duration }
    }
}

/// The cooldown wait's sleep gate: each slice parks until the test
/// releases it, so the fake clock — never real time — decides when the
/// cooldown expires.
private final class SleepGate: @unchecked Sendable {
    private struct State {
        var waiters: [CheckedContinuation<Void, Never>] = []
        var parks = 0
    }

    private let state = Mutex(State())

    var parkCount: Int {
        state.withLock { current in current.parks }
    }

    func park() async {
        await withCheckedContinuation { continuation in
            state.withLock { current in
                current.parks += 1
                current.waiters.append(continuation)
            }
        }
    }

    func releaseSlices(_ count: Int) {
        let parked = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            let released = Array(current.waiters.prefix(count))
            current.waiters.removeFirst(released.count)
            return released
        }
        for waiter in parked {
            waiter.resume()
        }
    }

    func releaseAll() {
        releaseSlices(Int.max)
    }
}
