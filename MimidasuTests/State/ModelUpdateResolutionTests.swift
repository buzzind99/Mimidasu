import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
@Suite("Model update resolution and delete guards", Tier2Trait())
struct ModelUpdateResolutionTests {

    @Test("failed fresh download clears once the model resolves, leaving the resting card")
    func freshFailedRecordClearsWhenResolved() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeFreshSticky")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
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
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "Download failed: offline"), for: .haas
        )
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .failed(
            message: "Download failed: offline", retryEnabled: true, reason: nil
        ))
        let canonical = fixture.directory.appendingPathComponent(
            ASRModelArtifact.haasV15.ggufFileName
        )
        try Data("v15".utf8).write(to: canonical)
        await model.refreshModelAvailability()
        #expect(model.modelTransfers.record(for: .haas) == nil)
        let presentation = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(presentation.transfer == .idle(action: ModelCardAction.none))
        #expect(presentation.subtitle == "Haas-ja-v1.5")
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
    }

    @Test("launch with both verified Haas files resolves v1.5, retires legacy, and lands idle")
    func launchBothFilesRetireAndStartIdle() async throws {
        let fixture = try makeUpdateFixture(
            suite: "EdgeBothFiles", legacyPresent: true, currentPresent: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(model.modelAvailability[.haas]?.artifact == .haasV15)
        #expect(model.modelAvailability[.haas]?.source == .downloaded)
        #expect(model.modelURL == canonical)
        #expect(model.phase == .idle)
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("out-of-band v1.5 publish retires legacy; a dev-source copy does not")
    func publisherRetirementScope() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeOutOfBand", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        #expect(model.modelAvailability[.haas]?.artifact == .haasV10)
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        let devURL = fixture.directory.appendingPathComponent("dev-v15.gguf")
        await model.refreshModelAvailability(resolveResolved: { choice in
            guard choice == .haas else { return nil }
            return ResolvedASRModel(
                choice: .haas, artifact: .haasV15, url: devURL, source: .debugCheckout
            )
        })
        #expect(model.modelAvailability[.haas]?.source == .debugCheckout)
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        try Data("v15".utf8).write(to: canonical)
        await model.refreshModelAvailability()
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(model.modelAvailability[.haas]?.artifact == .haasV15)
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("deleting resolved current v1.5 persists the one-way marker before unlink")
    func deleteCurrentV15PersistsMarker() async throws {
        let fixture = try makeUpdateFixture(
            suite: "EdgeDeleteMarker", includeLite: true, currentPresent: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        fixture.retirement.resetForTesting()
        #expect(!fixture.retirement.isRetired(.haasV10, for: .haas))
        let deleted = await model.deleteDownloadedModel(.haas)
        #expect(deleted)
        #expect(fixture.retirement.isRetired(.haasV10, for: .haas))
        #expect(!FileManager.default.fileExists(atPath: canonical.path))
    }

    @Test("delete aborts while a model transfer is in flight")
    func deleteAbortsDuringTransfer() async throws {
        let fixture = try makeUpdateFixture(
            suite: "EdgeDeleteTransfer", includeLite: true, legacyPresent: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        let record = model.modelTransfers.begin(.update, for: .haas)
        let deleted = await model.deleteDownloadedModel(.haas)
        #expect(!deleted)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        model.modelTransfers.clearRecord(record.epoch, for: .haas)
        #expect(await model.deleteDownloadedModel(.haas))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("resolved display name follows the published artifact from legacy to v1.5")
    func resolvedModelNameRoutesByArtifact() async throws {
        let fixture = try makeUpdateFixture(suite: "EdgeDisplay", legacyPresent: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.model
        await model.initialModelCheck?.value
        #expect(model.resolvedModelName(for: .haas) == "Haas-ja-v1.0")
        #expect(model.resolvedModelName(for: .lite) == "SenseVoice-Small")
        let canonical = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        try Data("v15".utf8).write(to: canonical)
        await model.refreshModelAvailability()
        #expect(model.resolvedModelName(for: .haas) == "Haas-ja-v1.5")
    }

    @Test("actions refuse while availability is checking, then settle to legacy without onboarding")
    func actionsRefuseWhileChecking() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-checking-\(UUID().uuidString)", isDirectory: true)
        let directory = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacyURL = directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        try Data("legacy".utf8).write(to: legacyURL)
        let gate = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let base = updateTestResolver(directory: directory, includeLite: false)
        let resolve: @Sendable (ASRModelChoice) -> ResolvedASRModel? = { choice in
            calls.withLock { value in value += 1 }
            gate.wait()
            return base(choice)
        }
        let retirement = try ModelLegacyRetirement(
            defaults: #require(UserDefaults(suiteName: "test.EdgeChecking.\(UUID().uuidString)"))
        )
        let model = makeIdleModel(
            suite: "EdgeChecking",
            initialResolvedModelResolve: resolve,
            modelFilesDirectory: directory,
            legacyRetirement: retirement,
            modelStagingDirectory: root.appendingPathComponent("model-staging", isDirectory: true)
        )
        #expect(await pollUntil(timeout: resultTimeout) { calls.withLock { value in value } >= 3 })
        #expect(!model.hasSettledModelAvailability)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .checking)
        model.startModelDownload(.haas)
        model.startModelUpdate(.haas)
        #expect(model.modelTransfers.record(for: .haas) == nil)
        #expect(!model.hasActiveModelTransfer)
        #expect(model.asrModelSettings.selected == .haas)
        gate.signal()
        gate.signal()
        gate.signal()
        await model.initialModelCheck?.value
        #expect(model.hasSettledModelAvailability)
        #expect(!model.isCheckingModel)
        #expect(model.modelAvailability[.haas]?.artifact == .haasV10)
        #expect(model.modelURL?.lastPathComponent == ASRModelArtifact.haasV10.ggufFileName)
        #expect(model.phase == .idle)
    }

    @Test("concurrent production refreshes coalesce into one pass plus one trailing pass")
    func concurrentRefreshesCoalesce() async {
        let semaphore = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let resolve: @Sendable (ASRModelChoice) -> ResolvedASRModel? = { _ in
            calls.withLock { value in value += 1 }
            semaphore.wait()
            return nil
        }
        let model = makeIdleModel(
            suite: "UpdateCoalesce", initialResolvedModelResolve: resolve
        )
        #expect(await pollUntil(timeout: resultTimeout) {
            calls.withLock { value in value } >= 3
        })
        let second = Task { await model.refreshModelAvailability() }
        #expect(await pollUntil(timeout: resultTimeout) {
            model.modelAvailabilityRefreshRequest >= 2
        })
        #expect(calls.withLock { value in value } == 3)
        for _ in 0 ..< 3 { semaphore.signal() }
        #expect(await pollUntil(timeout: resultTimeout) {
            calls.withLock { value in value } >= 6
        })
        #expect(calls.withLock { value in value } == 6)
        for _ in 0 ..< 3 { semaphore.signal() }
        await model.initialModelCheck?.value
        await second.value
        #expect(calls.withLock { value in value } == 6)
        #expect(model.hasSettledModelAvailability)
        #expect(!model.isCheckingModel)
    }

    @Test("fresh failure after a publication clears the stale record and Update still starts")
    func freshFailureAfterPublicationClears() async throws {
        let fixture = try makeUpdateFixture(suite: "ResAfterPublish", includeLite: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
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
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        try Data("legacy".utf8).write(to: legacy)
        await model.refreshModelAvailability()
        #expect(model.modelAvailability[.haas]?.artifact == .haasV10)
        #expect(model.modelTransfers.record(for: .haas)?.state.isDownloading == true)
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "Download failed: offline"), for: .haas
        )
        #expect(model.modelTransfers.record(for: .haas) == nil)
        let presentation = model.modelCardPresentation(for: .haas, surface: .settings)
        #expect(presentation.transfer == .idle(action: .update(enabled: true, reason: nil)))
        #expect(presentation.subtitle == "Haas-ja-v1.0 → v1.5")
        model.startModelUpdate(.haas)
        #expect(model.modelTransfers.record(for: .haas)?.kind == .update)
        #expect(model.modelTransfers.record(for: .haas)?.state == .preparing)
        model.cancelModelTransfer(.haas)
        #expect(await pollUntil(timeout: resultTimeout) {
            model.modelTransfers.record(for: .haas) == nil
        })
    }

    @Test("stale fresh failure clears on resolve and deletion leaves no stale Retry")
    func freshFailureBeforePublishClearsOnResolveAndDelete() async throws {
        let fixture = try makeUpdateFixture(suite: "ResBeforePublish", includeLite: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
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
        model.modelTransfers.accept(
            event: .failed(epoch: record.epoch, message: "Download failed: offline"), for: .haas
        )
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .failed(
            message: "Download failed: offline", retryEnabled: true, reason: nil
        ))
        let legacy = fixture.directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        try Data("legacy".utf8).write(to: legacy)
        await model.refreshModelAvailability()
        #expect(model.modelTransfers.record(for: .haas) == nil)
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .update(enabled: true, reason: nil)))
        #expect(await model.deleteDownloadedModel(.haas))
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer
            == .idle(action: .download))
    }

    @Test("selection applies the published availability without starting another resolve pass")
    func selectionReusesPublishedAvailability() async {
        let calls = Mutex(0)
        let liteURL = URL(fileURLWithPath: "/tmp/lite-selection.gguf")
        let haasURL = URL(fileURLWithPath: "/tmp/haas-selection.gguf")
        let resolve: @Sendable (ASRModelChoice) -> ResolvedASRModel? = { choice in
            calls.withLock { value in value += 1 }
            switch choice {
            case .lite:
                return ResolvedASRModel(
                    choice: .lite, artifact: .senseVoiceSmall, url: liteURL, source: .downloaded
                )
            case .haas:
                return ResolvedASRModel(
                    choice: .haas, artifact: .haasV10, url: haasURL, source: .downloaded
                )
            case .full:
                return nil
            }
        }
        let model = makeIdleModel(suite: "ResolutionSelection", initialResolvedModelResolve: resolve)
        await model.initialModelCheck?.value
        #expect(calls.withLock { value in value } == 3)
        model.phase = .idle
        model.selectModel(.lite)
        #expect(model.asrModelSettings.selected == .lite)
        #expect(model.modelURL == liteURL)
        model.selectModel(.lite)
        #expect(calls.withLock { value in value } == 3)
        model.phase = .needsModel
        #expect(model.onboardingSelectModel(.haas))
        #expect(model.asrModelSettings.selected == .haas)
        #expect(model.modelURL == haasURL)
        #expect(model.phase == .idle)
        #expect(calls.withLock { value in value } == 3)
    }

    @Test("adoptDownloadedModel completes with one refresh pass")
    func adoptUsesSingleRefreshPass() async {
        let calls = Mutex(0)
        let available = Mutex(false)
        let fullURL = URL(fileURLWithPath: "/tmp/full-adopt.gguf")
        let resolve: @Sendable (ASRModelChoice) -> ResolvedASRModel? = { choice in
            calls.withLock { value in value += 1 }
            guard choice == .full, available.withLock({ value in value }) else { return nil }
            return ResolvedASRModel(
                choice: .full, artifact: choice.currentArtifact, url: fullURL, source: .downloaded
            )
        }
        let model = makeIdleModel(suite: "ResolutionAdopt", initialResolvedModelResolve: resolve)
        await model.initialModelCheck?.value
        #expect(calls.withLock { value in value } == 3)
        available.withLock { value in value = true }
        await model.adoptDownloadedModel(.full)
        #expect(model.asrModelSettings.selected == .full)
        #expect(model.modelURL == fullURL)
        #expect(model.phase == .idle)
        #expect(calls.withLock { value in value } == 6)
    }
}
