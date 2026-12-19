import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The quit-settle fire points of the import job: a quit latched while a
/// sequence is already past its classification check settles the row
/// silently instead of firing a terminal into a terminating model.
/// Fixtures live in `FileImportJobFixtures`.
@MainActor
@Suite("FileImportJob quit settle")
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
}
