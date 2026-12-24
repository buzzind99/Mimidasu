import Foundation
@testable import Mimidasu
import Testing

@MainActor
@Suite("Model transfer registry", Tier2Trait())
struct ModelTransferRegistryTests {

    private struct Scratch {
        let root: URL
        let staging: URL
        let verdicts: ModelVerifier.VerdictStore
    }

    private func makeScratch() throws -> Scratch {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-registry-\(UUID().uuidString)", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let verdicts = ModelVerifier.VerdictStore(url: root.appendingPathComponent("verdicts.json"))
        return Scratch(root: root, staging: staging, verdicts: verdicts)
    }

    @Test("begin mints unique epochs and only update records carry staging URLs")
    func beginMintsEpochs() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let registry = ModelTransferRegistry(
            verdictStore: scratch.verdicts, stagingDirectory: scratch.staging
        )
        let fresh = registry.begin(.freshDownload, for: .lite)
        #expect(fresh.kind == .freshDownload)
        #expect(fresh.state == .preparing)
        #expect(fresh.isEpochLive)
        #expect(fresh.stagingURL == nil)
        let firstUpdate = registry.begin(.update, for: .haas)
        let secondUpdate = registry.begin(.update, for: .haas)
        #expect(secondUpdate.epoch != firstUpdate.epoch)
        #expect(firstUpdate.stagingURL?.deletingLastPathComponent() == scratch.staging)
        #expect(firstUpdate.stagingURL?.lastPathComponent == "\(firstUpdate.epoch.uuidString).gguf")
        #expect(secondUpdate.stagingURL != firstUpdate.stagingURL)
        #expect(registry.record(for: .haas)?.epoch == secondUpdate.epoch)
        #expect(registry.hasActiveTransfer)
        #expect(registry.hasActiveUpdate)
        #expect(registry.isUpdateInFlight(for: .haas))
        #expect(registry.isInstalling == false)
    }

    @Test("fresh downloaders wire live epoch events and ignore retired epochs")
    func freshAttachAndEvents() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let registry = ModelTransferRegistry(
            verdictStore: scratch.verdicts, stagingDirectory: scratch.staging
        )
        let fresh = registry.begin(.freshDownload, for: .lite)
        #expect(registry.attachUpdateDownloader(
            for: .lite, epoch: fresh.epoch, artifact: .senseVoiceSmall
        ) == nil)
        let destination = scratch.root.appendingPathComponent("lite.gguf")
        let downloader = try #require(registry.attachFreshDownloader(
            for: .lite, epoch: fresh.epoch, artifact: .senseVoiceSmall, destination: destination
        ))
        #expect(downloader.epoch == fresh.epoch)
        #expect(downloader.mode == .fresh(destination: destination))
        #expect(registry.record(for: .lite)?.state == .downloading(progress: 0, bytes: 0, total: nil))
        downloader.onEvent?(.downloading(epoch: fresh.epoch, progress: 0.5, bytes: 5, total: 10))
        #expect(registry.record(for: .lite)?.state
            == .downloading(progress: 0.5, bytes: 5, total: 10))
        downloader.onEvent?(.downloading(epoch: UUID(), progress: 0.9, bytes: 9, total: 10))
        #expect(registry.record(for: .lite)?.state
            == .downloading(progress: 0.5, bytes: 5, total: 10))
        registry.retireEpoch(fresh.epoch, for: .lite)
        registry.retireEpoch(fresh.epoch, for: .lite)
        #expect(registry.isLiveEpoch(fresh.epoch, for: .lite) == false)
        #expect(registry.isCurrentEpoch(fresh.epoch, for: .lite))
        #expect(registry.attachFreshDownloader(
            for: .lite, epoch: fresh.epoch, artifact: .senseVoiceSmall, destination: destination
        ) == nil)
        registry.accept(
            event: .downloading(epoch: fresh.epoch, progress: 0.7, bytes: 7, total: 10),
            for: .lite
        )
        #expect(registry.record(for: .lite)?.state
            == .downloading(progress: 0.5, bytes: 5, total: 10))
        registry.accept(event: .failed(epoch: fresh.epoch, message: "late"), for: .lite)
        #expect(registry.record(for: .lite)?.state
            == .downloading(progress: 0.5, bytes: 5, total: 10))
    }

    @Test("update downloaders fail current live epochs and ignore stale or failed ones")
    func updateAttachAndFailure() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let registry = ModelTransferRegistry(
            verdictStore: scratch.verdicts, stagingDirectory: scratch.staging
        )
        let update = registry.begin(.update, for: .haas)
        #expect(registry.attachFreshDownloader(
            for: .haas, epoch: update.epoch, artifact: .haasV15,
            destination: scratch.root.appendingPathComponent("x.gguf")
        ) == nil)
        let updateDownloader = try #require(registry.attachUpdateDownloader(
            for: .haas, epoch: update.epoch, artifact: .haasV15
        ))
        #expect(try updateDownloader.mode == .update(stagingURL: #require(update.stagingURL)))
        #expect(registry.record(for: .haas)?.state
            == .downloading(progress: 0, bytes: 0, total: ASRModelArtifact.haasV15.exactBytes))
        registry.accept(event: .failed(epoch: UUID(), message: "stale"), for: .haas)
        #expect(registry.isLiveEpoch(update.epoch, for: .haas))
        registry.accept(event: .failed(epoch: update.epoch, message: "Download failed: boom"), for: .haas)
        #expect(registry.record(for: .haas)?.state == .failed("Download failed: boom"))
        #expect(registry.isLiveEpoch(update.epoch, for: .haas) == false)
        #expect(registry.hasActiveTransfer == false)
        registry.accept(event: .downloading(epoch: update.epoch, progress: 1, bytes: 1, total: 1), for: .haas)
        registry.accept(event: .failed(epoch: update.epoch, message: "again"), for: .haas)
        #expect(registry.record(for: .haas)?.state == .failed("Download failed: boom"))
    }

    @Test("done and staged events require the current live epoch and compatible state")
    func doneAndStagedEvents() async throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let registry = ModelTransferRegistry(
            verdictStore: scratch.verdicts, stagingDirectory: scratch.staging
        )
        let fresh = registry.begin(.freshDownload, for: .lite)
        registry.accept(event: .done(epoch: UUID(), destination: scratch.root), for: .lite)
        #expect(registry.record(for: .lite)?.epoch == fresh.epoch)
        registry.retireEpoch(fresh.epoch, for: .lite)
        registry.accept(event: .done(epoch: fresh.epoch, destination: scratch.root), for: .lite)
        #expect(registry.record(for: .lite)?.epoch == fresh.epoch)

        let update = registry.begin(.update, for: .haas)
        let stagingURL = try #require(update.stagingURL)
        let staleFile = scratch.staging.appendingPathComponent("stale.gguf")
        try Data("stale".utf8).write(to: staleFile)
        registry.accept(event: .staged(epoch: UUID(), stagingURL: staleFile), for: .haas)
        #expect(await pollUntil { !FileManager.default.fileExists(atPath: staleFile.path) })
        #expect(registry.record(for: .haas)?.state == .preparing)
        try Data("staged".utf8).write(to: stagingURL)
        registry.accept(event: .staged(epoch: update.epoch, stagingURL: stagingURL), for: .haas)
        #expect(registry.record(for: .haas)?.state == .installing)
        #expect(registry.isInstalling)
        #expect(registry.isInstalling(epoch: update.epoch, for: .haas))
        registry.accept(event: .staged(epoch: update.epoch, stagingURL: stagingURL), for: .haas)
        registry.accept(event: .downloading(epoch: update.epoch, progress: 1, bytes: 1, total: 1), for: .haas)
        registry.accept(event: .failed(epoch: update.epoch, message: "late"), for: .haas)
        #expect(registry.record(for: .haas)?.state == .installing)
        #expect(registry.beginInstalling(update.epoch, for: .haas) == false)

        let freshRecord = registry.begin(.freshDownload, for: .full)
        _ = registry.attachFreshDownloader(
            for: .full, epoch: freshRecord.epoch, artifact: .funASRNano2512,
            destination: scratch.root.appendingPathComponent("full.gguf")
        )
        registry.accept(event: .staged(epoch: freshRecord.epoch, stagingURL: stagingURL), for: .full)
        #expect(registry.record(for: .full)?.kind == .freshDownload)
        registry.accept(event: .done(epoch: freshRecord.epoch, destination: scratch.root), for: .full)
        #expect(registry.record(for: .full) == nil)
    }

    @Test("clear, cancel, fail, and installing transitions are epoch-checked")
    func transitions() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let registry = ModelTransferRegistry(
            verdictStore: scratch.verdicts, stagingDirectory: scratch.staging
        )
        let fresh = registry.begin(.freshDownload, for: .lite)
        #expect(registry.clearPreparing(UUID(), for: .lite) == false)
        #expect(registry.beginInstalling(fresh.epoch, for: .lite) == false)
        #expect(registry.clearRecord(UUID(), for: .lite) == false)
        #expect(registry.failCurrentEpoch(UUID(), for: .lite, message: "no") == false)
        #expect(registry.cancelDownloading(UUID(), for: .lite) == nil)
        #expect(registry.clearPreparing(fresh.epoch, for: .lite))
        #expect(registry.record(for: .lite) == nil)
        #expect(registry.clearPreparing(fresh.epoch, for: .lite) == false)
        let failed = registry.begin(.freshDownload, for: .full)
        #expect(registry.failCurrentEpoch(failed.epoch, for: .full, message: "Download failed"))
        #expect(registry.failCurrentEpoch(failed.epoch, for: .full, message: "again") == false)
        #expect(registry.beginInstalling(failed.epoch, for: .full) == false)
        registry.clearFailedRecord(for: .full)
        #expect(registry.record(for: .full) == nil)
        registry.clearFailedRecord(for: .full)
        let update = registry.begin(.update, for: .haas)
        #expect(registry.clearRecord(UUID(), for: .haas) == false)
        _ = registry.attachUpdateDownloader(
            for: .haas, epoch: update.epoch, artifact: .haasV15
        )
        let cancelled = registry.cancelDownloading(update.epoch, for: .haas)
        #expect(cancelled != nil)
        #expect(registry.record(for: .haas) == nil)
        #expect(registry.cancelDownloading(update.epoch, for: .haas) == nil)
        let installing = registry.begin(.update, for: .haas)
        registry.retireEpoch(installing.epoch, for: .haas)
        #expect(registry.beginInstalling(installing.epoch, for: .haas) == false)
        let liveAgain = registry.begin(.update, for: .haas)
        #expect(registry.beginInstalling(liveAgain.epoch, for: .haas))
        #expect(registry.record(for: .haas)?.state == .installing)
        #expect(registry.beginInstalling(liveAgain.epoch, for: .haas) == false)
        #expect(registry.clearRecord(liveAgain.epoch, for: .haas))
    }

    @Test("stale staging cleanup only touches files directly inside the staging directory")
    func staleStagingCleanup() async throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let registry = ModelTransferRegistry(
            verdictStore: scratch.verdicts, stagingDirectory: scratch.staging
        )
        let inside = scratch.staging.appendingPathComponent("inside.gguf")
        let outside = scratch.root.appendingPathComponent("outside.gguf")
        try Data("a".utf8).write(to: inside)
        try Data("b".utf8).write(to: outside)
        registry.discardStaleStagingFile(outside)
        #expect(FileManager.default.fileExists(atPath: outside.path))
        registry.discardStaleStagingFile(inside)
        #expect(await pollUntil { !FileManager.default.fileExists(atPath: inside.path) })
    }

    @Test("default hooks resolve destinations, evict nothing, and build downloaders")
    func defaultHooks() async throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let hooks = ModelTransferHooks()
        let missing = scratch.root.appendingPathComponent("missing.gguf")
        let preflight = await hooks.prepareDestination(missing, .haasV15, scratch.verdicts)
        #expect(preflight == .absent)
        let outcome = await hooks.prepareEviction("x")
        #expect(outcome == .ready)
        let stagingURL = scratch.staging.appendingPathComponent("x.gguf")
        let downloader = hooks.makeDownloader(.haas, .haasV15, UUID(), .update(stagingURL: stagingURL))
        #expect(downloader.artifact == .haasV15)
    }

    @Test("installer replaces a canonical file and removes partial output on failure")
    func installerReplacementAndFailure() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let hooks = ModelTransferHooks()
        let firstStaged = scratch.root.appendingPathComponent("first-staged.gguf")
        let canonical = scratch.root.appendingPathComponent("canonical.gguf")
        try Data("new".utf8).write(to: firstStaged)
        try Data("old".utf8).write(to: canonical)
        try hooks.commitStaged(firstStaged, canonical, .haasV15, scratch.verdicts)
        #expect(!FileManager.default.fileExists(atPath: firstStaged.path))
        #expect(try (Data(contentsOf: canonical)) == Data("new".utf8))
        #expect(scratch.verdicts.isVerified(canonical, for: .haasV15))
        let secondStaged = scratch.staging.appendingPathComponent("gone.gguf")
        #expect(throws: (any Error).self) {
            try ModelUpdateInstaller.install(
                staged: secondStaged, canonical: canonical,
                artifact: .haasV15, verdicts: scratch.verdicts
            )
        }
        #expect(!FileManager.default.fileExists(atPath: canonical.path))
        #expect(throws: (any Error).self) {
            try ModelUpdateInstaller.install(
                staged: secondStaged, canonical: canonical,
                artifact: .haasV15, verdicts: scratch.verdicts
            )
        }
        let error = ModelUpdateInstaller.InstallError.destinationNotRecorded
        #expect(error.errorDescription == "the installed file could not be recorded for verification")
    }

    @Test("retirement hook persists the marker before cleanup and discard empties stale files")
    func housekeepingAndStagingDiscard() async throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let hooks = ModelTransferHooks()
        let legacy = scratch.root.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        try Data("legacy".utf8).write(to: legacy)
        let retirement = try ModelLegacyRetirement(
            defaults: #require(UserDefaults(suiteName: "test.Registry.retire.\(UUID().uuidString)"))
        )
        await hooks.retireLegacyAndCleanUp(.haas, scratch.root, retirement, scratch.verdicts)
        #expect(retirement.isRetired(.haasV10, for: .haas))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        let stale1 = scratch.staging.appendingPathComponent("stale1.gguf")
        let stale2 = scratch.staging.appendingPathComponent("stale2.gguf")
        try Data("1".utf8).write(to: stale1)
        try Data("2".utf8).write(to: stale2)
        let discard = ModelTransferHousekeeping.discardStaleStagingFiles(in: scratch.staging)
        await discard.value
        #expect(!FileManager.default.fileExists(atPath: stale1.path))
        #expect(!FileManager.default.fileExists(atPath: stale2.path))
        let discardAgain = ModelTransferHousekeeping.discardStaleStagingFiles(in: scratch.root)
        await discardAgain.value
    }
}
