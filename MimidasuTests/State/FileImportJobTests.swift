import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests the file import job against scripted decoder and ASR fakes: the
/// segment-to-sentence mapping landing hidden in the store, the no-speech
/// classification, cancel token precedence over producer death,
/// the failure splits, the VAD-absent degradation, the writer failure
/// latch, the backstop, finalize-lost, progress/ETA publication, and the
/// quit hook. Every collaborator is injected through the job seams.
@MainActor
@Suite("FileImportJob")
struct FileImportJobTests {

    // MARK: - Happy path and classification

    @Test("mapped sentences persist hidden and a clean pass completes")
    func happyPathCompletes() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0.5, endS: 2.5)]
            state.decodeResults = [.success([
                FileImportJobFixtures.segment("hello there", 160, 200),
                FileImportJobFixtures.jaSegment(),
                FileImportJobFixtures.segment("こんにちは", 300, 300),
                FileImportJobFixtures.segment("・・・", 210, 220)
            ])]
        }
        let decoder = FileImportFakeDecoder()
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        let done = await pollUntil { !harness.recorder.terminals.isEmpty }
        #expect(done)
        #expect(harness.recorder.terminals.count == 1)
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 1)
        #expect(entries.first?.sentence.index == 0)
        #expect(entries.first?.sentence.startS == 1.0)
        #expect(entries.first?.sentence.endS == 2.0)
        #expect(entries.first?.sentence.lang == "ja")
        let summary = harness.projection.summaries.first { candidate in candidate.id == sessionID }
        #expect(summary?.status == .complete)
        #expect(summary?.durationS == 3)
        #expect(summary?.isFileImport == true)
    }

    @Test("zero raw segments restage as no speech with no row")
    func noSpeechRestages() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([])]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.jobState == .staged)
        #expect(harness.job.staging.noticeTitle == "No speech detected")
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("raw segments passing no gate restage as no Japanese speech")
    func noJapaneseRestages() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.segment("hello there", 0, 100)])]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "No Japanese speech detected")
    }

    // MARK: - Cancel

    @Test("cancel with nothing persisted discards directly with no prompt")
    func cancelAtZeroDiscards() async {
        let slot = FileImportJobSlot()
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 10
            state.onServe = { serve in
                if serve == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(asr: FileImportFakeASR(), decoder: decoder)
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.discarded] })
        #expect(harness.recorder.prompts.isEmpty)
        #expect(harness.projection.summaries.isEmpty)
    }

    // MARK: - Finalize

    @Test("a finalize that fails twice is finalizeLost with the row left recording")
    func finalizeLostAfterRetry() async {
        final class Counter: @unchecked Sendable {
            let calls = Mutex(0)
        }
        let counter = Counter()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeCompleteFn: { _, _ in
                counter.calls.withLock { current in current += 1 }
                return false
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.finalizeLost] })
        #expect(counter.calls.withLock { current in current } == 2)
        #expect(harness.projection.summaries.isEmpty)
    }

    // MARK: - Progress

    @Test("ETA appears only after five speech windows")
    func etaAfterFiveSpeechWindows() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 30)]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in state.chunkCount = 360 }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder, durationMS: 360_000)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 10) { harness.recorder.terminals == [.restaged] })
        let progresses = harness.recorder.snapshots.compactMap(\.progress)
        let etaIndexes = progresses.enumerated().compactMap { index, progress in
            progress.etaSeconds != nil ? index : nil
        }
        #expect(!etaIndexes.isEmpty)
        #expect((etaIndexes.first ?? 0) >= 4)
    }

    // MARK: - Preflight refusals

    @Test("preflight probe failure restages with the probe reason")
    func preflightProbeFailure() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            probeFn: { _, _ in .failed(.unreadable) }
        )

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en"
        )

        #expect(preparation == .refused)
        #expect(harness.job.staging.failureReason == .unreadable)
        #expect(harness.job.staging.jobState == .staged)
    }

    @Test("a cancelled preflight probe reads as aborted with no failure published")
    func preflightCancelledProbeAborts() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            probeFn: { _, _ in .failed(.cancelled) }
        )

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en"
        )

        #expect(preparation == .aborted)
        #expect(harness.job.staging.failureReason == nil, "a cancellation is not a refusal reason")
        #expect(harness.job.staging.noticeTitle == nil)
        guard case .ready = harness.job.staging.probeOutcome else {
            Issue.record("prior ready outcome stands, got \(String(describing: harness.job.staging.probeOutcome))")
            return
        }
    }

    @Test("preflight refuses while the archive store is degraded")
    func preflightStoreDegraded() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(), storeDegraded: true
        )

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en"
        )

        #expect(preparation == .refused)
        #expect(harness.job.staging.noticeTitle == "Archive unavailable")
    }
}
