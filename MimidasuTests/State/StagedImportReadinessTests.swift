import Foundation
@testable import Mimidasu
import Observation
import Synchronization
import Testing

/// The owner's published press readiness across the run handoff: a finished
/// job still attached behind a restaged panel blocks the press until its
/// terminal detaches it.
@MainActor
extension StagedImportPressTests {

    @Test("press readiness follows the attached job through restage and detach")
    func pressReadinessGatesOnAttachedJob() throws {
        let model = readyStagedModel(suite: "readinesshandoff")
        let seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let active = FileImportJob(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            securityScoped: false, seams: seams
        )
        model.stagedImport.activeJob = active

        model.stagedImport.apply(.restage(FileImportCopy.noSpeech), from: active)
        let blocked = try #require(model.importStaging)
        #expect(blocked.control == .staging)
        #expect(blocked.noticeTitle == FileImportCopy.noSpeech.title)
        #expect(blocked.canBeginPress, "the restaged panel alone would allow a press")
        #expect(model.stagedImport.activeJob === active)

        let blockedReadiness = model.importPressReadiness(for: blocked)
        #expect(!blockedReadiness.canPress, "the attached finished job blocks the press")
        #expect(blockedReadiness.providerUnavailableNote == nil)
        #expect(model.stagedImport.claimPress(settingsTarget: "en", archiveDegraded: false) == nil)

        let invalidated = Mutex(false)
        withObservationTracking {
            _ = model.importPressReadiness(for: blocked)
        } onChange: {
            invalidated.withLock { current in current = true }
        }
        model.stagedImport.detachRun(active)
        #expect(invalidated.withLock { current in current }, "the readiness read tracks the job handoff")
        #expect(model.stagedImport.activeJob == nil)

        let free = try #require(model.importStaging)
        let freeReadiness = model.importPressReadiness(for: free)
        #expect(freeReadiness.canPress, "detaching the finished job re-enables the press")
        #expect(freeReadiness.providerUnavailableNote == nil)
        #expect(
            model.stagedImport.claimPress(settingsTarget: "en", archiveDegraded: false) != nil,
            "the re-enabled panel accepts the press"
        )
    }

    /// A staged model whose `.haas` pick resolves to a model file, so the
    /// base readiness allows the press whenever the staged panel itself does.
    private func readyStagedModel(suite: String) -> AppModel {
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            suite: "test.StagedImportPress.\(suite)"
        )
        model.modelAvailability = [
            .haas: resolvedModel(.haas, url: URL(fileURLWithPath: "/tmp/model.gguf"))
        ]
        return model
    }
}
