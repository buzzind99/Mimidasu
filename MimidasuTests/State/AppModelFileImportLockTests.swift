import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests the import lock's folds into `AppModel` (Start, archive-open,
/// model select/delete/adopt, availability refresh), the deferred drain
/// at lock release, the phase-2 confirmation gate at press, the phase-2
/// kick revalidation cards, and the revocation card — all over an isolated
/// archive with scripted import seams, so no run touches a real file,
/// model, or engine.
@MainActor
@Suite("AppModel file import locks")
struct AppModelFileImportLockTests {

    // MARK: - Lock folds

    @Test("a staged import locks Start, archive-open, and model selection")
    func stagedImportLocksSurfaces() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)
        #expect(model.importLockActive)
        #expect(!model.canOpenArchivedSession)

        model.start()
        #expect(model.phase == .idle)
        #expect(model.sessionStartedAt == nil)

        model.modelAvailability = [.lite: url]
        let selectedBefore = model.asrModelSettings.selected
        model.selectModel(.lite)
        #expect(model.asrModelSettings.selected == selectedBefore)

        model.cancelStaging()
        #expect(!model.importLockActive)
        #expect(model.canOpenArchivedSession)
    }

    @Test("a staged import locks model deletion and leaves the file intact")
    func stagedImportLocksDelete() async throws {
        let temporary = try TemporaryDirectory()
        for choice in [ASRModelChoice.lite, .haas] {
            try Data().write(to: temporary.url.appendingPathComponent(choice.ggufFileName))
        }
        let removals = Mutex<[String]>([])
        let directory = temporary.url
        let model = makeIdleModel(
            suite: "test.AppModelFileImportLock.s1",
            archive: isolatedArchive(),
            initialModelResolve: { choice in
                let url = directory.appendingPathComponent(choice.ggufFileName)
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            },
            modelFilesDirectory: directory,
            modelRemove: { choice in
                removals.withLock { current in current.append(choice.rawValue) }
                try FileManager.default.removeItem(
                    at: directory.appendingPathComponent(choice.ggufFileName)
                )
            }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        #expect(model.canDeleteModel(.lite), "unlocked, the delete is offered")

        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)

        #expect(!model.canDeleteModel(.lite))
        let deleted = await model.deleteDownloadedModel(.lite)
        #expect(!deleted)
        #expect(removals.withLock { current in current }.isEmpty)
        #expect(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(ASRModelChoice.lite.ggufFileName).path
        ))
    }

    @Test("an availability refresh under lock defers its whole tail, then drains on X-cancel")
    func refreshDefersUnderLockThenDrains() async throws {
        let directory = try TemporaryDirectory()
        let url = directory.fileURL("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)
        let model = makeIdleModel(suite: "test.AppModelFileImportLock.s2", archive: isolatedArchive())
        await model.initialModelCheck?.value
        model.phase = .idle
        let sentinel = AppModelFileImportLockFixtures.tempFileURL()
        model.modelAvailability = [.lite: sentinel]

        model.stageImportedFile(url: url, securityScoped: false)
        #expect(await pollUntil(timeout: 5) { model.importStaging?.isProbing == false })
        await model.refreshModelAvailability()

        #expect(model.modelAvailability == [.lite: sentinel], "nothing publishes under lock")
        #expect(model.pendingModelRefresh)

        model.cancelStaging()

        #expect(await pollUntil(timeout: 5) {
            !model.pendingModelRefresh && model.modelAvailability.isEmpty
        }, "X-cancel spawns the drain unprompted")
        #expect(!model.pendingModelRefresh)
        #expect(model.modelAvailability.isEmpty, "the deferred pass resolves fresh (nil stub)")
    }

    @Test("adopts under lock queue coalesced by original slot and drain FIFO")
    func adoptsQueueAndDrainFIFO() async throws {
        let temporary = try TemporaryDirectory()
        let directory = temporary.url
        let wav = temporary.fileURL("tone.wav")
        try writeFileImportWAV(url: wav, seconds: 0.5, tone: true)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportLock.s3",
            archive: isolatedArchive(),
            initialModelResolve: { choice in
                directory.appendingPathComponent(choice.ggufFileName)
            },
            modelFilesDirectory: directory
        )
        await model.initialModelCheck?.value
        model.phase = .idle

        model.stageImportedFile(url: wav, securityScoped: false)
        #expect(await pollUntil(timeout: 5) { model.importStaging?.isProbing == false })
        await model.adoptDownloadedModel(.lite)
        await model.adoptDownloadedModel(.haas)
        await model.adoptDownloadedModel(.lite)

        #expect(model.pendingAdopt.map { pending in pending.choice } == [.lite, .haas],
                "a repeat adopt keeps its original slot")
        #expect(model.asrModelSettings.selected == .haas, "nothing selects under lock")

        model.cancelStaging()

        #expect(await pollUntil(timeout: 5) {
            model.pendingAdopt.isEmpty && model.asrModelSettings.selected == .haas
        }, "X-cancel spawns the drain unprompted")
        #expect(model.pendingAdopt.isEmpty)
        #expect(model.asrModelSettings.selected == .haas, "FIFO order ends on the last adopt")
    }

    @Test("X-cancel of a staged import drains the deferred refresh and queued adopt unprompted")
    func cancelStagingDrainsDeferredRefreshAndAdopt() async throws {
        let directory = try TemporaryDirectory()
        let directoryURL = directory.url
        let wav = directory.fileURL("tone.wav")
        try writeFileImportWAV(url: wav, seconds: 0.5, tone: true)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportLock.cancelDrain",
            archive: isolatedArchive(),
            initialModelResolve: { choice in
                directoryURL.appendingPathComponent(choice.ggufFileName)
            }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.asrModelSettings.select(.haas)

        model.stageImportedFile(url: wav, securityScoped: false)
        #expect(await pollUntil(timeout: 5) { model.importStaging?.isProbing == false })

        let sentinel = AppModelFileImportLockFixtures.tempFileURL()
        model.modelAvailability = [.lite: sentinel]
        await model.refreshModelAvailability()
        await model.adoptDownloadedModel(.lite)

        #expect(model.pendingModelRefresh, "the refresh deferred under lock")
        #expect(model.pendingAdopt.map { pending in pending.choice } == [.lite])
        #expect(model.asrModelSettings.selected == .haas, "nothing selects under lock")

        model.cancelStaging()

        #expect(model.importStaging == nil)
        #expect(await pollUntil(timeout: 5) {
            !model.pendingModelRefresh && model.pendingAdopt.isEmpty
                && model.asrModelSettings.selected == .lite
        }, "the abandoned staging releases the lock into the drain")
        #expect(
            model.modelAvailability[.lite]
                == directoryURL.appendingPathComponent(ASRModelChoice.lite.ggufFileName),
            "the deferred pass re-published fresh availability"
        )
    }

    @Test("staging and run cancels outside their states are no-ops")
    func cancelsOutsideTheirStatesAreNoOps() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)

        model.cancelImportRun()
        #expect(model.importStaging?.jobState == .staged, "the rail cancel latches nothing on a staged panel")

        var running = model.importStaging
        running?.jobState = .transcribing
        model.importStaging = running
        model.cancelStaging()
        #expect(model.importStaging?.jobState == .transcribing, "the X cancel never abandons a running import")
        #expect(model.importStaging != nil)
    }

    @Test("a cancelled staging probe outcome publishes no failure")
    func cancelledStagingOutcomePublishesNoFailure() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)

        model.applyStagingProbeOutcome(
            .failed(.cancelled), url: url, securityScoped: false, isSwap: false
        )

        #expect(model.importStaging?.failureReason == nil, "a cancellation is not a refusal reason")
        #expect(model.importStaging?.isProbing == false, "probing still clears")
        guard case .ready = model.importStaging?.probeOutcome else {
            Issue.record("prior ready outcome stands, got \(String(describing: model.importStaging?.probeOutcome))")
            return
        }

        model.importStaging?.isProbing = true
        model.applyStagingProbeOutcome(
            .failed(.cancelled), url: url, securityScoped: false, isSwap: true
        )
        #expect(model.importStaging?.swapRejection == nil, "a cancelled swap records no rejection")
        #expect(model.importStaging?.isProbing == false)
    }
}
