import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
@Suite("AppModel model update lifecycle", Tier2Trait())
struct AppModelModelUpdateTests {

    @Test("update is offered only after availability settles for an app-owned legacy install")
    func updateOfferedAfterSettled() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateOffered", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .checking)
        #expect(!model.hasSettledModelAvailability)
        await model.initialModelCheck?.value
        let settings = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(settings.transfer == .idle(action: .update(enabled: true, reason: nil)))
        #expect(settings.subtitle == "Haas-ja-v1.0 → v1.5")
        #expect(settings.modelName == "Haas-ja-v1.0")
        let onboarding = model.modelCardPresentation(for: .haas, surface: .onboarding)
        #expect(onboarding.transfer == .idle(action: ModelCardAction.none))
        #expect(onboarding.subtitle == "Haas-ja-v1.0")
        let card = SettingsModelRow(choice: .haas, model: model, deleteMode: false).makeCard()
        #expect(card.chrome.overlay == .update(enabled: true, reason: nil))
        #expect(card.chrome.footer == .sizeAndStatus(
            size: ASRModelChoice.haas.approximateSize, downloaded: true
        ))
        let onboardingCard = OnboardingModelRow(choice: .haas, model: model).makeCard()
        #expect(onboardingCard.chrome.overlay == ModelChoiceCard.Overlay.none)
        #expect(onboardingCard.presentation.subtitle == "Haas-ja-v1.0")
        #expect(onboardingCard.chrome.footer == .sizeOnly(size: ASRModelChoice.haas.approximateSize))
    }

    @Test("update claim is synchronous and blocks Start, import, and the updating choice")
    func updateClaimBlocksEntries() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateClaim", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        let gate = UpdateAsyncGate()
        stubDownloaders(model)
        model.modelTransfers.hooks.prepareEviction = { _ in
            await gate.wait()
            return .ready
        }
        let legacyURL = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        model.startModelUpdate(.haas)
        let record = model.modelTransfers.record(for: .haas)
        #expect(record?.state == .preparing)
        #expect(model.hasActiveModelTransfer)
        #expect(model.hasActiveModelUpdate)
        #expect(model.isModelUpdateInFlight(for: .haas))
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .preparing)
        #expect(!model.isModelSelectable(.haas, surface: .settings))
        #expect(!model.onboardingSelectModel(.haas))
        #expect(model.asrModelSettings.selected == .haas)
        model.start()
        #expect(model.phase == .idle)
        let wav = fixture.root.appendingPathComponent("voice.wav")
        #expect(!model.stageImportedFile(url: wav, securityScoped: false))
        #expect(model.toasts.toasts.contains { toast in
            toast.title == FileImportCopy.entryModelUpdating.title
                && toast.body == FileImportCopy.entryModelUpdating.body
        })
        #expect(!ModelDeleteModePolicy.canEnter(
            installedCount: 2, isLiveOrStopping: false, importLocked: false,
            hasActiveTransfer: model.hasActiveModelTransfer
        ))
        #expect(model.onboardingSelectModel(.lite))
        #expect(model.asrModelSettings.selected == .lite)
        model.cancelModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.isEpochLive == false)
        #expect(model.modelTransfers.record(for: .haas)?.state == .preparing)
        gate.open()
        #expect(await pollUntil { !model.hasActiveModelUpdate })
        #expect(model.modelTransfers.record(for: .haas) == nil)
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(await pollUntil { model.modelAvailability[.haas]?.artifact == .haasV10 })
        #expect(!model.toasts.toasts.contains { toast in toast.key == ToastKey.modelUpdate })
        #expect(!model.toasts.toasts.contains { toast in toast.style == .redPersistent })
    }

    @Test("settlement refusal fails with a retryable error and keeps legacy intact")
    func settlementRefusalThenRetry() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateRefusal", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.modelTransfers.hooks.prepareEviction = { _ in .refusedByLeaseOrCheckout }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        #expect(await pollUntil { !model.isCheckingModel })
        let legacyURL = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(!model.hasActiveModelUpdate)
        #expect(!model.isRuntimeQuarantined)
        let presentation = model.modelCardPresentation(for: .haas, surface: .settings)
        guard case let .failed(message, retryEnabled, reason) = presentation.transfer else {
            Issue.record("expected failed presentation, got \(presentation.transfer)")
            return
        }
        #expect(message.contains("in use"))
        #expect(retryEnabled)
        #expect(reason == nil)
        #expect(presentation.subtitle == "Haas-ja-v1.0 → v1.5")
        model.modelTransfers.hooks.prepareEviction = { _ in .ready }
        model.retryModelTransfer(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        #expect(model.modelTransfers.record(for: .haas)?.kind == .update)
        model.cancelModelTransfer(.haas)
        #expect(await pollUntil { !model.hasActiveModelUpdate })
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @Test("quarantined runtime keeps retry and update disabled after a leak failure")
    func quarantineOutcomeIsSticky() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateQuarantine", legacyPresent: true)
        defer {
            fixture.model.sessionController.runtimeQuarantine.resetForTesting()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        let quarantine = model.sessionController.runtimeQuarantine
        model.modelTransfers.hooks.prepareEviction = { _ in
            quarantine.latch()
            return .runtimePoisoned
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        #expect(await pollUntil { !model.isCheckingModel })
        #expect(model.isRuntimeQuarantined)
        #expect(!model.hasActiveModelUpdate)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .failed(
                message: ASRRuntimeQuarantine.restartMessage, retryEnabled: false,
                reason: ASRRuntimeQuarantine.restartMessage
            ))
        let epoch = model.modelTransfers.record(for: .haas)?.epoch
        model.retryModelTransfer(.haas)
        model.startModelUpdate(.haas)
        model.start()
        #expect(model.phase == .idle)
        #expect(model.modelTransfers.record(for: .haas)?.epoch == epoch)
        #expect(model.modelTransfers.record(for: .haas)?.state.isFailed == true)
        let legacyURL = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
    }

    @Test("cancel during preparing lets error dominate a retired epoch")
    func cancelDuringPreparingErrorDominates() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateCancelLeak", legacyPresent: true)
        defer {
            fixture.model.sessionController.runtimeQuarantine.resetForTesting()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        let gate = UpdateAsyncGate()
        let quarantine = model.sessionController.runtimeQuarantine
        model.modelTransfers.hooks.prepareEviction = { _ in
            await gate.wait()
            quarantine.latch()
            return .closeLeaked
        }
        model.startModelUpdate(.haas)
        let epoch = model.modelTransfers.record(for: .haas)?.epoch
        model.cancelModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.isEpochLive == false)
        gate.open()
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        #expect(model.modelTransfers.record(for: .haas)?.epoch == epoch)
        #expect(model.modelTransfers.record(for: .haas)?.state == .failed(
            ASRRuntimeQuarantine.restartMessage
        ))
        #expect(model.isRuntimeQuarantined)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent(
                ASRModelArtifact.haasV15.ggufFileName
            ).path
        ))
    }

    @Test("cancel during downloading retires the epoch and stale staging only unlinks itself")
    func cancelDuringDownloadIgnoresStaleEvents() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateCancelDownload", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let first = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected an active update record")
            return
        }
        let staleURL = fixture.staging.appendingPathComponent("\(first.epoch.uuidString).gguf")
        try Data("staged".utf8).write(to: staleURL)
        model.cancelModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas) == nil)
        #expect(!model.hasActiveModelUpdate)
        model.modelTransfers.accept(
            event: .failed(epoch: first.epoch, message: "late failure"), for: .haas
        )
        model.modelTransfers.accept(
            event: .downloading(epoch: first.epoch, progress: 0.5, bytes: 1, total: 2), for: .haas
        )
        model.modelTransfers.accept(
            event: .staged(epoch: first.epoch, stagingURL: staleURL), for: .haas
        )
        #expect(model.modelTransfers.record(for: .haas) == nil)
        #expect(await pollUntil { !FileManager.default.fileExists(atPath: staleURL.path) })
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent(
                ASRModelArtifact.haasV15.ggufFileName
            ).path
        ))
        #expect(FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent(
                ASRModelArtifact.haasV10.ggufFileName
            ).path
        ))
        #expect(await pollUntil {
            model.modelCardPresentation(for: .haas, surface: .settings).transfer
                == .idle(action: .update(enabled: true, reason: nil))
        })
        // A new transfer gets a different epoch token and staging path.
        model.modelTransfers.hooks.prepareEviction = { _ in .ready }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        let second = model.modelTransfers.record(for: .haas)
        #expect(second?.epoch != first.epoch)
        #expect(second?.stagingURL != first.stagingURL)
        model.cancelModelTransfer(.haas)
        #expect(await pollUntil { !model.hasActiveModelUpdate })
    }

    @Test("successful commit moves, marks, cleans, publishes v1.5, and toasts once")
    func commitSuccess() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateCommit", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas),
              let stagingURL = record.stagingURL else
        {
            Issue.record("expected a downloading update with staging URL")
            return
        }
        try Data("verified v1.5".utf8).write(to: stagingURL)
        model.modelTransfers.accept(
            event: .staged(epoch: record.epoch, stagingURL: stagingURL), for: .haas
        )
        #expect(await pollUntil { model.modelTransfers.record(for: .haas) == nil && !model.hasActiveModelUpdate })
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(FileManager.default.fileExists(atPath: canonical.path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(!FileManager.default.fileExists(atPath: stagingURL.path))
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(model.modelAvailability[.haas]?.artifact == .haasV15)
        #expect(model.modelAvailability[.haas]?.source == .downloaded)
        #expect(model.modelURL == canonical)
        #expect(model.asrModelSettings.selected == .haas)
        let presentation = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(presentation.transfer == .idle(action: ModelCardAction.none))
        #expect(presentation.subtitle == "Haas-ja-v1.5")
        let updateToasts = model.toasts.toasts.filter { toast in toast.key == ToastKey.modelUpdate }
        #expect(updateToasts.count == 1)
        #expect(updateToasts.first?.title == "Balanced updated")
        #expect(updateToasts.first?.body == "Haas-ja-v1.5 is installed.")
    }

    @Test("commit move failure leaves legacy and never sets the marker")
    func commitMoveFailure() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateCommitFail", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.modelTransfers.hooks.commitStaged = { _, _, _, _ in
            throw UpdateTestError.moveFailed
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas),
              let stagingURL = record.stagingURL else
        {
            Issue.record("expected a downloading update")
            return
        }
        try Data("staged".utf8).write(to: stagingURL)
        model.modelTransfers.accept(
            event: .staged(epoch: record.epoch, stagingURL: stagingURL), for: .haas
        )
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        guard case let .failed(message) = model.modelTransfers.record(for: .haas)?.state else {
            Issue.record("expected failed record")
            return
        }
        #expect(message.hasPrefix("Update failed:"))
        #expect(!model.hasActiveModelUpdate)
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(!FileManager.default.fileExists(atPath: canonical.path))
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(model.modelAvailability[.haas]?.artifact == .haasV10)
    }
}

@MainActor
@Suite("AppModel model update commit", Tier2Trait())
struct AppModelModelUpdateCommitTests {
    @Test("installing defers other refreshes and selection until the commit publishes v1.5")
    func installingDefersRefreshAndSelection() async throws {
        let fixture = try makeUpdateFixture(
            suite: "UpdateInstalling", includeLite: true, legacyPresent: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        stubDownloaders(model)
        let gate = UpdateAsyncGate()
        model.modelTransfers.hooks.retireLegacyAndCleanUp = { choice, path, marker, store in
            await gate.wait()
            await ModelTransferHousekeeping.retireLegacyArtifactsAndCleanUp(
                of: choice, in: path, retirement: marker, verdicts: store
            )
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas),
              let stagingURL = record.stagingURL else
        {
            Issue.record("expected a downloading update")
            return
        }
        try Data("v15".utf8).write(to: stagingURL)
        model.modelTransfers.accept(
            event: .staged(epoch: record.epoch, stagingURL: stagingURL), for: .haas
        )
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state == .installing })
        #expect(model.isModelUpdateInstalling)
        #expect(model.hasActiveModelUpdate)
        let installing = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(installing.transfer == .installing)
        #expect(installing.subtitle == "Haas-ja-v1.0 → v1.5")
        #expect(model.toasts.toasts.allSatisfy { toast in toast.key != ToastKey.modelUpdate })
        let generationBefore = model.modelAvailabilityGeneration
        await model.refreshModelAvailability()
        #expect(model.pendingModelRefresh)
        #expect(model.modelAvailabilityGeneration == generationBefore)
        #expect(model.modelAvailability[.haas]?.artifact == .haasV10)
        model.selectModel(.lite)
        #expect(model.asrModelSettings.selected == .lite)
        #expect(!model.isModelUpdateInFlight(for: .lite))
        #expect(model.modelAvailabilityGeneration == generationBefore)
        gate.open()
        #expect(await pollUntil {
            model.modelTransfers.record(for: .haas) == nil && !model.hasActiveModelUpdate
        })
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(FileManager.default.fileExists(atPath: canonical.path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(await pollUntil {
            model.modelAvailability[.haas]?.artifact == .haasV15
                && model.modelURL?.lastPathComponent == ASRModelArtifact.senseVoiceSmall.ggufFileName
                && !model.pendingModelRefresh
        })
        #expect(model.asrModelSettings.selected == .lite)
        let updateToasts = model.toasts.toasts.filter { toast in toast.key == ToastKey.modelUpdate }
        #expect(updateToasts.count == 1)
    }

    @Test("fresh download adopts and the Haas completion retires an out-of-band legacy sibling")
    func freshDownloadAndLegacyDefense() async throws {
        let fixture = try makeUpdateFixture(suite: "FreshDownload")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .download))
        model.startModelDownload(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected a fresh download")
            return
        }
        #expect(record.kind == .freshDownload)
        // Failure + retry mints a new epoch without clearing the error until Retry.
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "Download failed: boom"), for: .haas
        )
        #expect(model.modelTransfers.record(for: .haas)?.state == .failed("Download failed: boom"))
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .failed(message: "Download failed: boom", retryEnabled: true, reason: nil))
        model.retryModelTransfer(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let retried = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected retry download")
            return
        }
        #expect(retried.epoch != record.epoch)
        // A legacy sibling appears out-of-band before the fresh v1.5 completes.
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        try Data("legacy".utf8).write(to: legacy)
        try Data("v15".utf8).write(to: canonical)
        model.modelTransfers.accept(event: .done(epoch: retried.epoch, destination: canonical), for: .haas)
        #expect(await pollUntil {
            model.modelTransfers.record(for: .haas) == nil
                && model.modelAvailability[.haas]?.artifact == .haasV15
                && !FileManager.default.fileExists(atPath: legacy.path)
        })
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(model.modelURL == canonical)
        #expect(model.asrModelSettings.selected == .haas)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: ModelCardAction.none))
        let updateToasts = model.toasts.toasts.filter { toast in toast.key == ToastKey.modelUpdate }
        #expect(updateToasts.isEmpty, "fresh downloads do not post the update toast")
    }

    @Test("fresh download completing while an update installs still adopts after publication")
    func freshAdoptDuringInstalling() async throws {
        let fixture = try makeUpdateFixture(
            suite: "UpdateAdoptInstalling", includeLite: true, legacyPresent: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        let liteURL = fixture.directory.appendingPathComponent(
            ASRModelArtifact.senseVoiceSmall.ggufFileName
        )
        try FileManager.default.removeItem(at: liteURL)
        await model.initialModelCheck?.value
        #expect(model.modelAvailability[.lite] == nil)
        stubDownloaders(model)
        let gate = UpdateAsyncGate()
        model.modelTransfers.hooks.retireLegacyAndCleanUp = { choice, path, marker, store in
            await gate.wait()
            await ModelTransferHousekeeping.retireLegacyArtifactsAndCleanUp(
                of: choice, in: path, retirement: marker, verdicts: store
            )
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let update = model.modelTransfers.record(for: .haas),
              let stagingURL = update.stagingURL else
        {
            Issue.record("expected downloading update")
            return
        }
        try Data("v15".utf8).write(to: stagingURL)
        model.modelTransfers.accept(
            event: .staged(epoch: update.epoch, stagingURL: stagingURL), for: .haas
        )
        #expect(await pollUntil(timeout: resultTimeout) { gate.isEntered })
        model.startModelDownload(.lite)
        #expect(await pollUntil { model.modelTransfers.record(for: .lite)?.state.isDownloading == true })
        guard let lite = model.modelTransfers.record(for: .lite) else {
            Issue.record("expected lite download")
            return
        }
        try Data("lite".utf8).write(to: liteURL)
        model.modelTransfers.accept(event: .done(epoch: lite.epoch, destination: liteURL), for: .lite)
        #expect(await pollUntil(timeout: resultTimeout) {
            model.asrModelSettings.selected == .lite
        })
        #expect(model.modelAvailability[.lite] == nil)
        gate.open()
        #expect(await pollUntil(timeout: resultTimeout) {
            model.modelTransfers.record(for: .haas) == nil
                && model.modelAvailability[.haas]?.artifact == .haasV15
                && model.modelAvailability[.lite]?.artifact == .senseVoiceSmall
                && model.modelURL == liteURL
        })
        #expect(model.asrModelSettings.selected == .lite)
        #expect(model.toasts.toasts.filter { toast in toast.key == ToastKey.modelUpdate }.count == 1)
    }

    @Test("unconfirmed commit publication keeps the gate and surfaces a disabled Retry error")
    func unconfirmedPublicationKeepsGate() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateUnconfirmed", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        let canonical = fixture.directory.appendingPathComponent(
            ASRModelArtifact.haasV15.ggufFileName
        )
        model.modelTransfers.hooks.retireLegacyAndCleanUp = { choice, directory, retirement, verdicts in
            await ModelTransferHousekeeping.retireLegacyArtifactsAndCleanUp(
                of: choice, in: directory, retirement: retirement, verdicts: verdicts
            )
            try? FileManager.default.removeItem(at: canonical)
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas),
              let stagingURL = record.stagingURL else
        {
            Issue.record("expected downloading update")
            return
        }
        try Data("v15".utf8).write(to: stagingURL)
        model.modelTransfers.accept(
            event: .staged(epoch: record.epoch, stagingURL: stagingURL), for: .haas
        )
        #expect(await pollUntil(timeout: resultTimeout) {
            !model.isCheckingModel && model.modelTransfers.record(for: .haas)?.installingError != nil
        })
        guard let failed = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected installing record")
            return
        }
        #expect(failed.state == .installing)
        #expect(model.hasActiveModelUpdate)
        #expect(model.isModelUpdateInstalling)
        let presentation = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(presentation.subtitle == "Haas-ja-v1.0 → v1.5")
        #expect(presentation.transfer == .failed(
            message: ModelUpdateCopy.unconfirmedMessage, retryEnabled: false,
            reason: ModelUpdateCopy.unconfirmedRetryReason
        ))
        #expect(model.toasts.toasts.allSatisfy { toast in toast.key != ToastKey.modelUpdate })
        model.retryModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.epoch == failed.epoch)
    }

    @Test("already-verified preflight keeps the update gate through cleanup and publication")
    func alreadyVerifiedKeepsGate() async throws {
        let fixture = try makeUpdateFixture(suite: "UpdateAlreadyGate", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        let gate = UpdateAsyncGate()
        model.modelTransfers.hooks.prepareDestination = { destination, _, _ in
            try? Data("v15".utf8).write(to: destination)
            return .alreadyVerified
        }
        model.modelTransfers.hooks.retireLegacyAndCleanUp = { choice, directory, retirement, verdicts in
            await gate.wait()
            await ModelTransferHousekeeping.retireLegacyArtifactsAndCleanUp(
                of: choice, in: directory, retirement: retirement, verdicts: verdicts
            )
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil(timeout: resultTimeout) { gate.isEntered })
        #expect(model.hasActiveModelUpdate)
        #expect(model.isModelUpdateInstalling)
        let installing = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(installing.transfer == .installing)
        #expect(installing.subtitle == "Haas-ja-v1.0 → v1.5")
        let generationBefore = model.modelAvailabilityGeneration
        await model.refreshModelAvailability()
        #expect(model.pendingModelRefresh)
        #expect(model.modelAvailabilityGeneration == generationBefore)
        model.start()
        #expect(model.phase == .idle)
        gate.open()
        #expect(await pollUntil(timeout: resultTimeout) {
            model.modelTransfers.record(for: .haas) == nil
                && model.modelAvailability[.haas]?.artifact == .haasV15
                && !model.hasActiveModelUpdate
        })
        #expect(model.toasts.toasts.filter { toast in toast.key == ToastKey.modelUpdate }.count == 1)
    }
}
