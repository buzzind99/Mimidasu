import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The quit-settle fire points of the import job: a quit latched while a
/// sequence is already past its classification check settles the row
/// silently instead of firing a terminal into a terminating model.
/// Fixtures live in `FileImportJobFixtures`.
@MainActor
@Suite("FileImportJob quit settle", Tier2Trait())
struct FileImportJobQuitSettleTests {

    @Test("quit latched as the complete finalize keeps failing settles interrupted silently")
    func quitAfterFailedCompleteFinalizeSettlesInterrupted() async {
        let slot = FileImportJobSlot()
        let completeAttempts = Mutex(0)
        let interruptedAttempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeCompleteFn: { _, _ in
                completeAttempts.withLock { current in current += 1 }
                slot.flags?.latchQuit()
                return false
            },
            finalizeInterruptedFn: { _ in
                interruptedAttempts.withLock { current in current += 1 }
                return true
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            completeAttempts.withLock { current in current } >= 1
        })
        _ = await harness.job.finishForQuit(timeout: .seconds(5))
        #expect(completeAttempts.withLock { current in current } == 2, "the complete finalize retried once")
        #expect(
            interruptedAttempts.withLock { current in current } == 1,
            "the quit settle's interrupted finalize is the lost finalize's last chance"
        )
        #expect(harness.recorder.terminals.isEmpty, "no terminal fires into a terminating model")
    }

    // MARK: - Quit at the keep finalize and gated probe

    @Test("quit latched during the keep finalize settles silently with the row interrupted")
    func quitDuringKeepFinalizeStaysSilent() async {
        let slot = FileImportJobSlot()
        let attempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            state.onDecode = { call in
                if call == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeInterruptedFn: { sessionID in
                attempts.withLock { current in current += 1 }
                slot.flags?.latchQuit()
                return slot.projection?.finalizeInterrupted(session: sessionID) ?? false
            }
        )
        slot.projection = harness.projection
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { harness.recorder.prompts == [1] })
        harness.job.resolvePrompt(keep: true)
        #expect(await pollUntil(timeout: 5) {
            attempts.withLock { current in current >= 1 }
        })
        _ = await harness.job.finishForQuit(timeout: .seconds(5))

        #expect(harness.recorder.terminals.isEmpty, "no terminal fires into a terminating model")
        #expect(attempts.withLock { current in current } == 2, "the quit settle re-finalizes once")
        #expect(harness.projection.summaries.first?.status == .interrupted)
        let interruptedID = harness.projection.summaries.first?.id ?? 0
        #expect(FileImportJobFixtures.storedEntries(harness, id: interruptedID).count == 1)
    }

    @Test("quit during a gated preflight probe aborts the press with staging restored")
    func quitDuringGatedProbeAbortsPress() async {
        let gate = AsyncGate()
        let checkoutLog = FileImportObservedLog<[Bool]>([])
        let ready = FileImportJobFixtures.probeResult()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            checkoutFn: { _, _ in
                checkoutLog.mutate { current in current.append(true) }
                return FileImportFakeASR()
            },
            probeFn: { _, _ in
                await gate.wait()
                return .ready(ready, route: .audioFile)
            }
        )
        let job = harness.job
        let preparation = Task {
            await job.preparePress(picks: job.staging.picks, settingsTarget: "en")
        }
        #expect(await pollUntil { gate.isEntered })
        let finished = await harness.job.finishForQuit(timeout: .seconds(5))
        gate.open()
        let outcome = await preparation.value

        #expect(finished)
        #expect(outcome == .aborted)
        #expect(harness.job.staging.jobState == .staged)
        #expect(harness.job.staging.progress == nil)
        #expect(harness.job.staging.failureReason == nil)
        #expect(checkoutLog.value.isEmpty, "an aborted press never checks out")
        #expect(harness.recorder.terminals.isEmpty)
    }

    @Test("quit latched as a zero-saved failure restages settles silently")
    func quitDuringFailureRestageSettlesSilently() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            makeDecoderFn: { _, _, _ in
                throw FileDecodeError.audioFileOpenFailed("fake")
            }
        )
        let recorder = harness.recorder
        let job = harness.job
        job.onStagingChange = { snapshot in
            recorder.snapshots.append(snapshot)
            if snapshot.jobState == .staged, snapshot.noticeTitle == "Transcription failed" {
                job.flags.latchQuit()
            }
        }

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            harness.job.staging.jobState == .staged
                && harness.job.staging.noticeTitle == "Transcription failed"
        })
        #expect(await harness.job.finishForQuit(timeout: .seconds(5)))
        #expect(harness.recorder.terminals.isEmpty)
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("quit latched as a clean zero-saved restage publishes settles silently")
    func quitDuringCleanRestageSettlesSilently() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder()
        )
        let recorder = harness.recorder
        let job = harness.job
        job.onStagingChange = { snapshot in
            recorder.snapshots.append(snapshot)
            if snapshot.jobState == .staged, snapshot.noticeTitle == "No speech detected" {
                job.flags.latchQuit()
            }
        }

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            harness.job.staging.jobState == .staged
                && harness.job.staging.noticeTitle == "No speech detected"
        })
        #expect(await harness.job.finishForQuit(timeout: .seconds(5)))
        #expect(harness.recorder.terminals.isEmpty)
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("quit latched as a cancelled pre-start restage publishes skips the terminal")
    func quitDuringCancelledRestageSkipsTerminal() async {
        let slot = FileImportJobSlot()
        let decoder = FileImportFakeDecoder()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: decoder,
            makeDecoderFn: { _, _, _ in
                slot.flags?.latchCancel()
                return decoder
            }
        )
        let recorder = harness.recorder
        let job = harness.job
        job.onStagingChange = { snapshot in
            recorder.snapshots.append(snapshot)
            if snapshot.jobState == .staged, snapshot.noticeTitle == "Transcription cancelled" {
                job.flags.latchQuit()
            }
        }
        slot.job = job
        slot.flags = job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            harness.job.staging.jobState == .staged
                && harness.job.staging.noticeTitle == "Transcription cancelled"
        })
        #expect(await harness.job.finishForQuit(timeout: .seconds(5)))
        #expect(harness.recorder.terminals.isEmpty)
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("failed prompt-discard delete with quit latched settles interrupted silently")
    func failedPromptDiscardDeleteQuitSettlesSilently() async {
        let slot = FileImportJobSlot()
        let deleteCalls = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            state.onDecode = { call in
                if call == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            deleteFn: { _ in
                deleteCalls.withLock { current in current += 1 }
                slot.flags?.latchQuit()
                return false
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { harness.recorder.prompts == [1] })
        harness.job.resolvePrompt(keep: false)

        #expect(await pollUntil(timeout: 5) {
            harness.projection.summaries.first?.status == .interrupted
        })
        _ = await harness.job.finishForQuit(timeout: .seconds(5))
        #expect(harness.recorder.terminals.isEmpty)
        #expect(deleteCalls.withLock { current in current } == 2)
        #expect(harness.projection.summaries.first?.status == .interrupted)
    }

    @Test("quit latched during the complete finalize keeps the landed finalize and stays silent")
    func quitDuringCompleteFinalizeStaysSilent() async {
        let slot = FileImportJobSlot()
        let attempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeCompleteFn: { _, _ in
                attempts.withLock { current in current += 1 }
                slot.flags?.latchQuit()
                return true
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            attempts.withLock { current in current } >= 1
        })
        _ = await harness.job.finishForQuit(timeout: .seconds(5))
        #expect(harness.recorder.terminals.isEmpty, "no terminal fires into a terminating model")
        #expect(attempts.withLock { current in current } == 1, "a landed complete finalize is not re-settled")
    }

    @Test("quit during the prompt settles the landed row interrupted, silently")
    func quitDuringPromptingSettlesInterrupted() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            state.onDecode = { call in
                if call == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { harness.recorder.prompts == [1] })

        let finished = await harness.job.finishForQuit(timeout: .seconds(5))

        #expect(finished)
        #expect(await pollUntil(timeout: 5) { !harness.projection.summaries.isEmpty })
        #expect(harness.projection.summaries.first?.status == .interrupted)
        #expect(harness.recorder.terminals.isEmpty)
    }

    @Test("a quit landing during checkout stays silent with no restage")
    func checkoutQuitStaysSilent() async {
        let gate = AsyncGate()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            checkoutFn: { _, _ in
                await gate.wait()
                throw CancellationError()
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { gate.isEntered })

        let quit = Task { await harness.job.finishForQuit(timeout: .seconds(5)) }
        #expect(await pollUntil { harness.job.flags.isQuitRequested })
        gate.open()
        let finished = await quit.value

        #expect(finished)
        #expect(harness.recorder.terminals.isEmpty)
        #expect(harness.job.staging.jobState == .checkingOut)
    }
}
