import Foundation
@testable import Mimidasu
import Testing

/// Tests the summary card for bulk runs stopped mid-session — a bound
/// lowered mid-run or a quota stop — where the finished card must name
/// the sentences never attempted instead of reading as a full success.
@MainActor
@Suite("Archive translation partial summary", Tier1Trait())
struct ArchiveTranslationPartialSummaryTests {

    @Test("a run stopped by a lowered bound names its unattempted remainder and Continue fills it", Tier0Trait())
    func loweredBoundPartialSummaryContinueFillsRemainder() async {
        let run = await makeCappedRun()
        let sut = run.sut
        let engineGate = run.engineGate
        let fake = run.fake
        #expect(
            await pollUntil(timeout: resultTimeout) { fake.enteredCount == 2 },
            "the prime wave fills the cap of two"
        )

        // Lowering the bound stops new launches; the airborne pair still lands.
        sut.model.translationSettings.archiveConcurrencyLevel = .one
        for _ in 0 ..< 5 {
            engineGate.release()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) {
                !sut.model.archiveTranslationRunning
                    && archiveToast(sut.model)?.body == "2/3 translated to Français · 1 not attempted — re-run to continue"
            },
            "the stopped run finishes naming its unattempted remainder"
        )
        #expect(sut.model.archiveTranslationJob.translatedCount == 2)
        #expect(sut.model.archiveTranslationJob.failureIndexes.isEmpty)
        #expect(archiveToast(sut.model)?.title == "Archive translation finished")
        #expect(archiveToast(sut.model)?.action?.label == "Continue")

        archiveToast(sut.model)?.action?.handler()
        for _ in 0 ..< 5 {
            engineGate.release()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 1) },
            "the continued run fills exactly the unattempted sentence"
        )
        #expect(
            sut.model.pane.entries[2].translation(for: "fr") != nil,
            "the third sentence carries its translation after Continue"
        )
        #expect(
            archiveToast(sut.model)?.body == "Translated 1 sentence to Français",
            "the completed remainder restores the plain success copy"
        )
    }

    @Test("a quota-stopped run names its failed and unattempted sentences", Tier0Trait())
    func quotaStoppedSummaryNamesFailedAndUnattempted() async {
        let run = await makeCappedRun(
            sentences: ["こんにちは", "さようなら", "おはよう", "ありがとう", "すみません"],
            quotaFailsFirstSentence: true
        )
        let sut = run.sut
        let engineGate = run.engineGate
        let fake = run.fake
        #expect(
            await pollUntil(timeout: resultTimeout) { fake.enteredCount == 2 },
            "the prime wave fills the cap of two"
        )

        // Release one flight at a time and stop once the quota outcome is
        // recorded: releasing together could let a refill launch and land
        // every sentence before the quota outcome is processed, leaving
        // no remainder for the summary to name.
        var completionsSeen = fake.completionsCount
        for _ in 0 ..< 3 {
            if sut.model.archiveTranslationJob.failureIndexes.contains(0) { break }
            engineGate.release()
            #expect(
                await pollUntil(timeout: resultTimeout) {
                    fake.completionsCount > completionsSeen
                },
                "the released flight completes before the next permit is released"
            )
            completionsSeen = fake.completionsCount
        }
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationJob.failureIndexes.contains(0)
            },
            "the quota outcome is recorded"
        )
        // At most one refill — for the airborne sibling's success — can
        // have launched before the quota outcome was recorded.
        let enteredAtQuota = fake.enteredCount
        #expect(enteredAtQuota <= 3, "at most one refill launches before the quota outcome")

        for _ in 0 ..< 10 {
            engineGate.release()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) { !sut.model.archiveTranslationRunning },
            "the drained run finishes"
        )
        #expect(fake.enteredCount == enteredAtQuota, "the quota stop launches nothing further")
        #expect(sut.model.archiveTranslationJob.failureIndexes == [0])
        let translated = sut.model.archiveTranslationJob.translatedCount
        #expect(translated >= 1, "the airborne sibling lands")
        let remaining = 5 - (translated + 1)
        #expect(remaining >= 1, "the quota stop leaves sentences unattempted")
        #expect(
            archiveToast(sut.model)?.body
                == "\(translated)/5 translated to Français · 1 failed · \(remaining) not attempted — re-run to continue",
            "the summary names the failure and the exact remainder"
        )
        #expect(archiveToast(sut.model)?.title == "Archive translation finished")
        #expect(archiveToast(sut.model)?.action?.label == "Retry failed sentences")
    }

    /// The pieces of a begun capped run that the summaries drive by
    /// lowering the bound or releasing the engine gate themselves.
    private struct CappedRunDrive {
        let sut: ArchiveTranslationSUT
        let engineGate: CountingGate
        let fake: PeakTrackingEngine
    }

    /// The shared capped-run setup both summaries drive: a two-wide bound, a
    /// gated peak-tracking engine installed for OpenAI, and the begun `fr`
    /// run. The quota case additionally scripts its first sentence to fail.
    private func makeCappedRun(
        sentences: [String]? = nil,
        quotaFailsFirstSentence: Bool = false
    ) async -> CappedRunDrive {
        let sut: ArchiveTranslationSUT = if let sentences {
            await makeSUT(sentences: sentences)
        } else {
            await makeSUT()
        }
        sut.model.translationSettings.archiveConcurrencyLevel = .two
        let engineGate = CountingGate()
        let fake = PeakTrackingEngine(gate: engineGate)
        if quotaFailsFirstSentence {
            fake.script(text: "こんにちは", outcome: .throwError(.quotaExceeded))
        }
        try? sut.model.translationSettings.saveKey("sk-test-openai", for: .openai)
        sut.model.retranslate.retranslateEngineFactory = { requested, _ in requested == .openai ? fake : nil }

        sut.model.beginArchiveTranslation(engine: .openai, lang: "fr", sessionID: sut.id)
        return CappedRunDrive(sut: sut, engineGate: engineGate, fake: fake)
    }
}
