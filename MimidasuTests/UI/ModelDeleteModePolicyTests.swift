import Foundation
@testable import Mimidasu
import Testing

@Suite("Model delete mode policy", Tier2Trait())
struct ModelDeleteModePolicyTests {

    @Test("delete mode requires every eligibility condition")
    func canEnterConjuncts() {
        #expect(ModelDeleteModePolicy.canEnter(
            installedCount: 2, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: false
        ))
        #expect(!ModelDeleteModePolicy.canEnter(
            installedCount: 1, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: false
        ))
        #expect(!ModelDeleteModePolicy.canEnter(
            installedCount: 2, isLiveOrStopping: true, importLocked: false,
            hasActiveTransfer: false
        ))
        #expect(!ModelDeleteModePolicy.canEnter(
            installedCount: 2, isLiveOrStopping: false, importLocked: true,
            hasActiveTransfer: false
        ))
        #expect(!ModelDeleteModePolicy.canEnter(
            installedCount: 2, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: true
        ))
        #expect(!ModelDeleteModePolicy.canEnter(
            installedCount: 0, isLiveOrStopping: true, importLocked: true,
            hasActiveTransfer: true
        ))
    }

    @Test("tooltip reasons follow the blocking condition and fall back to the action name")
    func reasonOrdering() {
        #expect(ModelDeleteModePolicy.toggleHelp(
            installedCount: 1, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: false
        ) == "Download at least two models to delete one")
        #expect(ModelDeleteModePolicy.toggleHelp(
            installedCount: 2, isLiveOrStopping: true, importLocked: false,
            hasActiveTransfer: false
        ) == "End the session first")
        #expect(ModelDeleteModePolicy.toggleHelp(
            installedCount: 2, isLiveOrStopping: false, importLocked: true,
            hasActiveTransfer: false
        ) == "Unavailable while importing")
        #expect(ModelDeleteModePolicy.toggleHelp(
            installedCount: 2, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: true
        ) == "Wait for the current download or update to finish")
        #expect(ModelDeleteModePolicy.toggleHelp(
            installedCount: 3, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: false
        ) == ModelDeleteModePolicy.enabledHelp)
        #expect(ModelDeleteModePolicy.reason(
            installedCount: 3, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: false
        ) == nil)
    }

    @Test("mode auto-exits when eligibility is lost and toggles only when allowed")
    func toggleAndRetention() {
        #expect(ModelDeleteModePolicy.retainsMode(true, canEnter: true))
        #expect(!ModelDeleteModePolicy.retainsMode(true, canEnter: false))
        #expect(!ModelDeleteModePolicy.retainsMode(false, canEnter: true))
        #expect(ModelDeleteModePolicy.toggled(false, canEnter: true))
        #expect(!ModelDeleteModePolicy.toggled(true, canEnter: true))
        #expect(!ModelDeleteModePolicy.toggled(false, canEnter: false))
        #expect(ModelDeleteModePolicy.toggled(true, canEnter: false))
    }

    @Test("window reopen resets delete mode once; alert re-keys leave it on")
    func reopenResetOnly() {
        var pending = false
        var isOn = true
        isOn = ModelDeleteModePolicy.modeAfterBecomeKey(isOn, resetPending: &pending)
        #expect(isOn, "a sheet or alert re-key must leave delete mode on")
        #expect(!pending)

        pending = true
        isOn = ModelDeleteModePolicy.modeAfterBecomeKey(isOn, resetPending: &pending)
        #expect(!isOn, "a real reopen turns delete mode off")
        #expect(!pending)

        isOn = ModelDeleteModePolicy.modeAfterBecomeKey(true, resetPending: &pending)
        #expect(isOn, "a later re-key without a close does not clear the new mode")
    }

    @Test("sidebar Start is gated by update in flight and quarantine with help copy")
    func sidebarGates() {
        let update = SidebarStatus.map(
            phase: .idle, isCheckingModel: false, modelUpdateInFlight: true,
            updatingModelName: "Balanced"
        )
        #expect(update.isSessionDisabled)
        #expect(update.sessionDisabledHelp == "Updating Balanced model…")
        #expect(update.sessionTitle == "Start session")

        let quarantined = SidebarStatus.map(
            phase: .failed("boom"), isCheckingModel: false, isRuntimeQuarantined: true
        )
        #expect(quarantined.isSessionDisabled)
        #expect(quarantined.sessionDisabledHelp == ASRRuntimeQuarantine.restartMessage)

        let both = SidebarStatus.map(
            phase: .idle, isCheckingModel: false, modelUpdateInFlight: true,
            isRuntimeQuarantined: true, updatingModelName: "Balanced"
        )
        #expect(both.sessionDisabledHelp == ASRRuntimeQuarantine.restartMessage)

        let checking = SidebarStatus.map(phase: .idle, isCheckingModel: true)
        #expect(checking.isSessionDisabled)
        #expect(checking.sessionDisabledHelp == "Checking models…")

        let importing = SidebarStatus.map(phase: .idle, isCheckingModel: false, importLocked: true)
        #expect(importing.isSessionDisabled)
        #expect(importing.sessionDisabledHelp == FileImportUICopy.importLockReason)

        let running = SidebarStatus.map(
            phase: .running, isCheckingModel: false, modelUpdateInFlight: true,
            isRuntimeQuarantined: true
        )
        #expect(!running.isSessionDisabled, "a live session keeps Stop reachable")
        #expect(running.sessionDisabledHelp == nil)
        #expect(running.sessionTitle == "Stop session")
    }

    @Test("empty pane staging gate closes while updating or quarantined")
    func emptyPaneGate() {
        let open = EmptyPaneStagingGate(
            paneIsEmpty: true, hasOpenArchive: false, isStaging: false,
            isLiveOrStopping: false, isCheckingModel: false, hasAvailableModel: true,
            awaitsProviderDisclosure: false
        )
        #expect(open.isOpen)
        let updating = EmptyPaneStagingGate(
            paneIsEmpty: true, hasOpenArchive: false, isStaging: false,
            isLiveOrStopping: false, isCheckingModel: false, hasAvailableModel: true,
            awaitsProviderDisclosure: false, modelUpdateInFlight: true
        )
        #expect(!updating.isOpen)
        let quarantined = EmptyPaneStagingGate(
            paneIsEmpty: true, hasOpenArchive: false, isStaging: false,
            isLiveOrStopping: false, isCheckingModel: false, hasAvailableModel: true,
            awaitsProviderDisclosure: false, isRuntimeQuarantined: true
        )
        #expect(!quarantined.isOpen)
    }

    @MainActor
    @Test("delete-mode eligibility follows fresh transfers, retry, session, and import state")
    func registryDrivenEligibility() async throws {
        let fixture = try makeUpdateFixture(
            suite: "DeleteModeWire", includeLite: true, legacyPresent: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        stubDownloaders(model)
        func canEnter() -> Bool {
            ModelDeleteModePolicy.canEnter(
                installedCount: model.installedModels.count,
                isLiveOrStopping: SessionPhaseMachine.isLiveOrStopping(model.phase),
                importLocked: model.importLockActive,
                hasActiveTransfer: model.hasActiveModelTransfer
            )
        }
        #expect(canEnter())
        model.startModelDownload(.full)
        guard let fresh = model.modelTransfers.record(for: .full) else {
            Issue.record("expected a fresh transfer record")
            return
        }
        #expect(!canEnter())
        model.modelTransfers.accept(
            event: .failed(epoch: fresh.epoch, message: "offline"), for: .full
        )
        #expect(canEnter())
        model.retryModelTransfer(.full)
        guard let retry = model.modelTransfers.record(for: .full) else {
            Issue.record("expected a retry record")
            return
        }
        #expect(retry.epoch != fresh.epoch)
        #expect(!canEnter())
        model.modelTransfers.clearRecord(retry.epoch, for: .full)
        #expect(canEnter())
        model.phase = .running
        #expect(!canEnter())
        model.phase = .idle
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(
            url: URL(fileURLWithPath: "/tmp/voice.wav")
        )
        #expect(!canEnter())
        model.importStaging = nil
        #expect(canEnter())
    }

    @MainActor
    @Test("delete mode leaves Download and Retry visible on a not-installed card")
    func rowsKeepNotInstalledControls() async {
        let model = makeIdleModel(suite: "DeleteModeRow")
        await model.initialModelCheck?.value
        let row = SettingsModelRow(choice: .haas, model: model, deleteMode: true)
        #expect(!row.showsDelete(resolved: nil))
        let downloadCard = row.makeCard()
        #expect(downloadCard.presentation.transfer == .idle(action: .download))
        #expect(downloadCard.overlayPlan == .download)
        model.startModelDownload(.haas)
        guard let record = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected a fresh transfer record")
            return
        }
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "offline"), for: .haas
        )
        let failedRow = SettingsModelRow(choice: .haas, model: model, deleteMode: true)
        #expect(!failedRow.showsDelete(resolved: nil))
        let retryCard = failedRow.makeCard()
        #expect(retryCard.presentation.transfer == .failed(
            message: "offline", retryEnabled: true, reason: nil
        ))
        #expect(retryCard.overlayPlan == .retry(enabled: true, reason: nil))
    }
}
