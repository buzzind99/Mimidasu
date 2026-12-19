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

        model.importStaging = nil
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

    @Test("an availability refresh under lock defers its whole tail, then drains on release")
    func refreshDefersUnderLockThenDrains() async {
        let model = makeIdleModel(suite: "test.AppModelFileImportLock.s2", archive: isolatedArchive())
        await model.initialModelCheck?.value
        let sentinel = AppModelFileImportLockFixtures.tempFileURL()
        model.modelAvailability = [.lite: sentinel]

        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        await model.refreshModelAvailability()

        #expect(model.modelAvailability == [.lite: sentinel], "nothing publishes under lock")
        #expect(model.pendingModelRefresh)

        model.importStaging = nil
        await model.drainDeferredModelRefresh()

        #expect(!model.pendingModelRefresh)
        #expect(model.modelAvailability.isEmpty, "the deferred pass resolves fresh (nil stub)")
    }

    @Test("adopts under lock queue coalesced by original slot and drain FIFO")
    func adoptsQueueAndDrainFIFO() async throws {
        let temporary = try TemporaryDirectory()
        let directory = temporary.url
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

        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        await model.adoptDownloadedModel(.lite)
        await model.adoptDownloadedModel(.haas)
        await model.adoptDownloadedModel(.lite)

        #expect(model.pendingAdopt.map { pending in pending.choice } == [.lite, .haas],
                "a repeat adopt keeps its original slot")
        #expect(model.asrModelSettings.selected == .haas, "nothing selects under lock")

        model.importStaging = nil
        await model.drainDeferredModelRefresh()

        #expect(model.pendingAdopt.isEmpty)
        #expect(model.asrModelSettings.selected == .haas, "FIFO order ends on the last adopt")
    }
}
