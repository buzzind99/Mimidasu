import Foundation
@testable import Mimidasu
import Testing

/// Quit-time wiring over the staged-import press: termination teardown itself
/// must drop a gated preflight press, not only the owner's abort hook.
@MainActor
extension StagedImportPressTests {

    @Test("shutdownForTermination aborts a gated preflight press and restores staging")
    func shutdownAbortsGatedPreflightProbe() async {
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            suite: "test.StagedImportPress.shutdownprobe"
        )
        let gate = AsyncGate()
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.probeFn = { _, _ in
            await gate.wait()
            return .ready(FileImportJobFixtures.probeResult(), route: .audioFile)
        }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }
        let preparation = Task {
            await model.stagedImport.preparePress(
                attempt: attempt, seams: seams, pressedAt: Date()
            )
        }
        defer { gate.open() }
        #expect(await pollUntil { gate.isEntered }, "the preflight probe is parked")
        guard gate.isEntered else { return }
        #expect(model.importStaging?.control == .preflight)

        await model.shutdownForTermination()

        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(model.importStaging?.failureReason == nil)
        #expect(model.importStaging?.noticeTitle == nil)
        #expect(model.importStaging?.noticeBody == nil)
        #expect(!model.stagedImport.isCurrentPress(attempt), "the press identity is dropped")
        #expect(model.fileImportJob == nil)

        gate.open()
        let outcome = await preparation.value
        #expect(outcome == .aborted)
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(model.importStaging?.failureReason == nil)
        #expect(model.importStaging?.noticeTitle == nil)
        #expect(model.fileImportJob == nil)
    }
}
