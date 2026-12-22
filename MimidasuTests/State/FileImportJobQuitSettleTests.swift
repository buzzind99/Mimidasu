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

        #expect(await pollUntil(timeout: resultTimeout) {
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
        #expect(await pollUntil(timeout: resultTimeout) {
            attempts.withLock { current in current >= 1 }
        })
        _ = await harness.job.finishForQuit(timeout: .seconds(5))

        #expect(harness.recorder.terminals.isEmpty, "no terminal fires into a terminating model")
        #expect(attempts.withLock { current in current } == 2, "the quit settle re-finalizes once")
        #expect(harness.projection.summaries.first?.status == .interrupted)
        let interruptedID = harness.projection.summaries.first?.id ?? 0
        #expect(FileImportJobFixtures.storedEntries(harness, id: interruptedID).count == 1)
    }

    enum ZeroSavedRestageTrigger {
        case decoderThrow
        case emptyDecode
        case cancelInMakeDecoder

        var noticeTitle: String {
            switch self {
            case .decoderThrow: "Transcription failed"
            case .emptyDecode: "No speech detected"
            case .cancelInMakeDecoder: "Transcription cancelled"
            }
        }
    }

    @Test(
        "quit latched as a zero-saved restage publishes settles silently",
        arguments: [ZeroSavedRestageTrigger.decoderThrow, .emptyDecode, .cancelInMakeDecoder]
    )
    func quitDuringZeroSavedRestageSettlesSilently(trigger: ZeroSavedRestageTrigger) async {
        let slot = FileImportJobSlot()
        let decoder = FileImportFakeDecoder()
        let asr = FileImportFakeASR()
        asr.configure { state in
            switch trigger {
            case .emptyDecode:
                state.spans = [(startS: 0, endS: 2)]
                state.decodeResults = [.success([])]
            case .decoderThrow, .cancelInMakeDecoder:
                break
            }
        }
        let makeDecoderFn: (@Sendable (FileProbeResult, FileRoute, URL) async throws -> any FileImportDecoding)? = switch trigger {
        case .decoderThrow:
            { _, _, _ in
                throw FileDecodeError.audioFileOpenFailed("fake")
            }
        case .emptyDecode:
            nil
        case .cancelInMakeDecoder:
            { _, _, _ in
                slot.flags?.latchCancel()
                return decoder
            }
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: decoder,
            makeDecoderFn: makeDecoderFn
        )
        let recorder = harness.recorder
        let job = harness.job
        recorder.onSnapshot = { snapshot in
            if snapshot.jobState == .staged, snapshot.noticeTitle == trigger.noticeTitle {
                job.flags.latchQuit()
            }
        }
        slot.job = job
        slot.flags = job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) {
            harness.staging?.jobState == .staged
                && harness.staging?.noticeTitle == trigger.noticeTitle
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

        #expect(await pollUntil(timeout: resultTimeout) {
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

        #expect(await pollUntil(timeout: resultTimeout) {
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
        #expect(await pollUntil(timeout: resultTimeout) { !harness.projection.summaries.isEmpty })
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
        #expect(harness.staging?.jobState == .checkingOut)
    }
}
