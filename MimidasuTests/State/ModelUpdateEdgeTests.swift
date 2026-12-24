import Foundation
@testable import Mimidasu
import Testing

@MainActor
@Suite("Model update edge paths", Tier2Trait())
struct ModelUpdateEdgeTests {

    @Test("already-verified preflight completes the update and retires legacy")
    func alreadyVerifiedPreflight() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeAlready", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.modelTransfers.hooks.prepareDestination = { destination, _, _ in
            try? Data("v15".utf8).write(to: destination)
            return .alreadyVerified
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil {
            model.modelTransfers.record(for: .haas) == nil
                && model.modelAvailability[.haas]?.artifact == .haasV15
                && model.modelURL != nil
        })
        #expect(model.toasts.toasts.filter { toast in toast.key == ToastKey.modelUpdate }.count == 1)
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("quarantine latched after settlement aborts before preflight")
    func quarantineAfterSettlement() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeQuarantine", legacyPresent: true)
        let quarantine = fixture.model.sessionController.runtimeQuarantine
        defer {
            quarantine.resetForTesting()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.modelTransfers.hooks.prepareEviction = { _ in
            quarantine.latch()
            return .ready
        }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        #expect(await pollUntil { !model.isCheckingModel })
        #expect(model.modelTransfers.record(for: .haas)?.state
            == .failed(ASRRuntimeQuarantine.restartMessage))
        #expect(model.isRuntimeQuarantined)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent(
                ASRModelArtifact.haasV15.ggufFileName
            ).path
        ))
    }

    @Test("update failure event marks failed, releases the hold, and keeps legacy")
    func updateFailureEvent() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeFailEvent", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected downloading update")
            return
        }
        let downloading = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(downloading.transfer == .downloading(
            progress: 0, bytes: 0, total: ASRModelArtifact.haasV15.exactBytes
        ))
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "Download failed: boom"), for: .haas
        )
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        #expect(await pollUntil { !model.isCheckingModel })
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .failed(message: "Download failed: boom", retryEnabled: true, reason: nil))
        #expect(!model.hasActiveModelUpdate)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
    }

    @Test("failed fresh download retry is disabled by quarantine")
    func freshFailureQuarantined() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeFreshQuarantine")
        let quarantine = fixture.model.sessionController.runtimeQuarantine
        defer {
            quarantine.resetForTesting()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.startModelDownload(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isDownloading == true })
        guard let record = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected downloading fresh transfer")
            return
        }
        quarantine.latch()
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "Download failed: boom"), for: .haas
        )
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .failed(
                message: "Download failed: boom", retryEnabled: false,
                reason: ASRRuntimeQuarantine.restartMessage
            ))
        let epoch = model.modelTransfers.record(for: .haas)?.epoch
        model.retryModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.epoch == epoch)
    }

    @Test("fresh cancel during preparing aborts cleanly after preflight returns")
    func freshCancelPreparing() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeFreshCancel")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        let gate = UpdateAsyncGate()
        model.modelTransfers.hooks.prepareDestination = { _, _, _ in
            await gate.wait()
            return .absent
        }
        model.startModelDownload(.haas)
        guard let record = model.modelTransfers.record(for: .haas) else {
            Issue.record("expected preparing fresh transfer")
            return
        }
        #expect(record.state == .preparing)
        model.cancelModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.isEpochLive == false)
        gate.open()
        #expect(await pollUntil { model.modelTransfers.record(for: .haas) == nil })
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .download))
    }

    @Test("fresh preflight already verified adopts the target without a downloader")
    func freshAlreadyVerified() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeFreshVerified")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.modelTransfers.hooks.prepareDestination = { destination, _, _ in
            try? Data("v15".utf8).write(to: destination)
            return .alreadyVerified
        }
        model.startModelDownload(.haas)
        #expect(await pollUntil {
            model.modelTransfers.record(for: .haas) == nil
                && model.modelAvailability[.haas]?.artifact == .haasV15
                && model.asrModelSettings.selected == .haas
        })
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(model.toasts.toasts.allSatisfy { toast in toast.key != ToastKey.modelUpdate })
    }

    @Test("update action explains live-session and import blocking reasons")
    func updateBlockingReasons() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeReasons", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .running
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .update(enabled: false, reason: "End the session to update")))
        #expect(!model.isModelSelectable(.haas, surface: .settings))
        model.phase = .idle
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(
            url: URL(fileURLWithPath: "/tmp/voice.wav")
        )
        #expect(model.importLockActive)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .update(enabled: false, reason: "Unavailable while importing")))
        model.importStaging = nil
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .update(enabled: true, reason: nil)))
    }

    @Test("failed update record clears once the legacy model stops resolving")
    func stickyFailedClears() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeSticky", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        stubDownloaders(model)
        model.modelTransfers.hooks.prepareEviction = { _ in .refusedByLeaseOrCheckout }
        model.startModelUpdate(.haas)
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state.isFailed == true })
        #expect(await pollUntil { !model.isCheckingModel })
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        try FileManager.default.removeItem(at: legacy)
        await model.refreshModelAvailability()
        #expect(model.modelTransfers.record(for: .haas) == nil)
        #expect(model.modelAvailability[.haas] == nil)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .download))
    }

    @Test("default registry downloader factory and cancel while installing")
    func defaultFactoryAndInstallingCancel() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeInstallingCancel", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        model.phase = .idle
        let probe = model.modelTransfers.hooks.makeDownloader(
            .lite, .senseVoiceSmall, UUID(), .fresh(destination: URL(fileURLWithPath: "/tmp/x.gguf"))
        )
        #expect(probe.artifact == .senseVoiceSmall)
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
            Issue.record("expected downloading update")
            return
        }
        try Data("v15".utf8).write(to: stagingURL)
        model.modelTransfers.accept(
            event: .staged(epoch: record.epoch, stagingURL: stagingURL), for: .haas
        )
        #expect(await pollUntil { model.modelTransfers.record(for: .haas)?.state == .installing })
        let epoch = record.epoch
        model.cancelModelTransfer(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.epoch == epoch)
        #expect(model.modelTransfers.record(for: .haas)?.state == .installing)
        await model.refreshModelAvailability(resolve: { _ in nil })
        await model.refreshModelAvailability(resolveResolved: { _ in nil })
        #expect(model.pendingModelRefresh)
        #expect(model.modelTransfers.record(for: .haas)?.state == .installing)
        gate.open()
        #expect(await pollUntil { model.modelTransfers.record(for: .haas) == nil })
        #expect(await pollUntil { model.modelAvailability[.haas]?.artifact == .haasV15 })
    }
}
