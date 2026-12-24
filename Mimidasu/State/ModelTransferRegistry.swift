import Foundation
import Observation

/// Which transfer a choice's record describes. Chosen once when the transfer
/// starts from the settled availability snapshot; it decides completion and
/// cancel behavior.
enum ModelTransferKind: Equatable, Sendable {
    case freshDownload
    case update
}

/// One model download or update transfer. Every start and Retry mints a fresh
/// epoch token with its own downloader and (for updates) its own staging file;
/// only events carrying the record's current live epoch may mutate it. An
/// absent record is idle. The registry is the single source of truth for the
/// delete-mode activity predicate and for the progress, cancel, and error
/// state every model card renders.
@Observable
@MainActor
final class ModelTransferRegistry {
    /// The lifecycle state of a record. `.failed` is terminal for its epoch
    /// but keeps the card's error and Retry affordance; only `.preparing`,
    /// `.downloading`, and `.installing` count as an active transfer.
    enum TransferState: Equatable, Sendable {
        case preparing
        case downloading(progress: Double, bytes: Int64, total: Int64?)
        case installing
        case failed(String)

        var isActive: Bool {
            switch self {
            case .preparing, .downloading, .installing: true
            case .failed: false
            }
        }
    }

    /// One choice's transfer: its kind, published state, the epoch it
    /// currently owns, whether that epoch's token is still live, and the
    /// downloader (or staging file) bound to it.
    struct Record {
        let kind: ModelTransferKind
        var state: TransferState
        var epoch: UUID
        /// False once Cancel retired this epoch. A retired epoch never mutates
        /// its record, except that the update lifecycle may still turn a
        /// cancelled `.preparing` record into `.failed` when settlement or
        /// preflight actually failed.
        var isEpochLive: Bool
        var downloader: ModelDownloader?
        /// The epoch-unique staging file an update fills; nil for fresh.
        var stagingURL: URL?
        /// Set when a committed update cannot confirm its availability
        /// publication: the record stays at the commit point so the gate
        /// remains held, and the card surfaces this error instead of success.
        var installingError: String?
    }

    let verdictStore: ModelVerifier.VerdictStore
    let stagingDirectory: URL
    /// Injectable boundaries of the lifecycle; production defaults are wired
    /// by `AppModel` after full initialization.
    @ObservationIgnored var hooks: ModelTransferHooks
    /// The registry's owner, wired after full initialization.
    @ObservationIgnored weak var host: AppModel?

    private(set) var records: [ASRModelChoice: Record] = [:]

    init(
        verdictStore: ModelVerifier.VerdictStore,
        stagingDirectory: URL,
        hooks: ModelTransferHooks? = nil
    ) {
        self.verdictStore = verdictStore
        self.stagingDirectory = stagingDirectory
        self.hooks = hooks ?? ModelTransferHooks()
    }

    // MARK: - Reads

    /// True for any choice with a transfer in `.preparing`, `.downloading`, or
    /// `.installing`.
    var hasActiveTransfer: Bool {
        records.values.contains { record in record.state.isActive }
    }

    /// True for any choice with an update in `.preparing`, `.downloading`, or
    /// `.installing`. A failed update is not in flight.
    var hasActiveUpdate: Bool {
        records.values.contains { record in
            record.kind == .update && record.state.isActive
        }
    }

    /// True while an update record sits at the commit point `.installing`.
    var isInstalling: Bool {
        records.values.contains { record in
            record.kind == .update && record.state == .installing
        }
    }

    /// True while `choice`'s update record is active.
    func isUpdateInFlight(for choice: ASRModelChoice) -> Bool {
        guard let record = records[choice], record.kind == .update else { return false }
        return record.state.isActive
    }

    func record(for choice: ASRModelChoice) -> Record? {
        records[choice]
    }

    func isInstalling(epoch: UUID, for choice: ASRModelChoice) -> Bool {
        guard let record = records[choice] else { return false }
        return record.epoch == epoch && record.kind == .update && record.state == .installing
    }

    func isCurrentEpoch(_ epoch: UUID, for choice: ASRModelChoice) -> Bool {
        records[choice]?.epoch == epoch
    }

    func isLiveEpoch(_ epoch: UUID, for choice: ASRModelChoice) -> Bool {
        guard let record = records[choice] else { return false }
        return record.epoch == epoch && record.isEpochLive
    }

    // MARK: - Claims and epoch tokens

    /// Atomically claims `choice` for a freshly minted epoch in `.preparing`.
    /// The caller re-checks eligibility first; an existing record is replaced
    /// only when the caller is a Retry over a failed one.
    @discardableResult
    func begin(_ kind: ModelTransferKind, for choice: ASRModelChoice) -> Record {
        let epoch = UUID()
        let staging = kind == .update
            ? stagingDirectory.appendingPathComponent("\(epoch.uuidString).gguf")
            : nil
        let record = Record(
            kind: kind, state: .preparing, epoch: epoch, isEpochLive: true,
            downloader: nil, stagingURL: staging, installingError: nil
        )
        records[choice] = record
        return record
    }

    /// Retires the epoch token without touching the record: Cancel during
    /// `.preparing` keeps the record and its gate held until preparation
    /// returns. Idempotent.
    func retireEpoch(_ epoch: UUID, for choice: ASRModelChoice) {
        guard var record = records[choice], record.epoch == epoch, record.isEpochLive else { return }
        record.isEpochLive = false
        records[choice] = record
    }

    /// Clears a record only while it is still `epoch` in `.preparing` — used
    /// when a preflight satisfied the transfer and when a retired preparation
    /// returns cleanly.
    @discardableResult
    func clearPreparing(_ epoch: UUID, for choice: ASRModelChoice) -> Bool {
        guard let record = records[choice], record.epoch == epoch,
              case .preparing = record.state else { return false }
        records[choice] = nil
        return true
    }

    /// Clears a record only while it is still `epoch`.
    @discardableResult
    func clearRecord(_ epoch: UUID, for choice: ASRModelChoice) -> Bool {
        guard let record = records[choice], record.epoch == epoch else { return false }
        records[choice] = nil
        return true
    }

    /// Clears `choice`'s record only when it holds a failed transfer; an
    /// active or idle record is left alone.
    func clearFailedRecord(for choice: ASRModelChoice) {
        guard let record = records[choice], case .failed = record.state else { return }
        records[choice] = nil
    }

    /// Retires `epoch` and clears its record in one step, handing back the
    /// downloader the caller must cancel. Nil when the epoch was already
    /// retired, replaced, or is past the cancel point.
    func cancelDownloading(_ epoch: UUID, for choice: ASRModelChoice) -> ModelDownloader? {
        guard var record = records[choice], record.epoch == epoch, record.isEpochLive else {
            return nil
        }
        record.isEpochLive = false
        let downloader = record.downloader
        records[choice] = nil
        return downloader
    }

    /// Marks the current epoch's record `.failed` and retires that token.
    /// Acks a settlement refusal or commit failure even after Cancel retired
    /// the token, because a real failure dominates a clean cancel; refuses
    /// when the record is already failed or belongs to another epoch.
    @discardableResult
    func failCurrentEpoch(_ epoch: UUID, for choice: ASRModelChoice, message: String) -> Bool {
        guard var record = records[choice], record.epoch == epoch else { return false }
        if case .failed = record.state { return false }
        record.state = .failed(message)
        record.isEpochLive = false
        record.downloader = nil
        records[choice] = record
        return true
    }

    /// Moves a live update record to the commit point `.installing`. False
    /// when this epoch is no longer the live current record.
    @discardableResult
    func beginInstalling(_ epoch: UUID, for choice: ASRModelChoice) -> Bool {
        guard var record = records[choice], record.epoch == epoch, record.isEpochLive,
              record.kind == .update else { return false }
        switch record.state {
        case .preparing, .downloading:
            record.state = .installing
            records[choice] = record
            return true
        case .installing, .failed:
            return false
        }
    }

    /// Records that a committed update could not confirm its availability
    /// publication. The record stays `.installing` — keeping the update gate
    /// held and every refresh deferred — while the error is surfaced to the
    /// user; recovery is a relaunch, which re-resolves the installed file.
    @discardableResult
    func failInstallingPublication(
        _ epoch: UUID, for choice: ASRModelChoice, message: String
    ) -> Bool {
        guard var record = records[choice], record.epoch == epoch,
              record.kind == .update, record.state == .installing else { return false }
        record.installingError = message
        records[choice] = record
        return true
    }

    // MARK: - Downloaders

    /// Builds the epoch's fresh downloader, records it on the still-live
    /// current record, and wires its epoch-tagged events. Nil when the epoch
    /// was retired or replaced while preparation was suspended; no downloader
    /// is created in that case.
    func attachFreshDownloader(
        for choice: ASRModelChoice,
        epoch: UUID,
        artifact: ASRModelArtifact,
        destination: URL
    ) -> ModelDownloader? {
        guard let record = records[choice], record.epoch == epoch, record.isEpochLive,
              record.kind == .freshDownload else { return nil }
        return attach(
            record: record, for: choice, epoch: epoch, artifact: artifact,
            mode: .fresh(destination: destination)
        )
    }

    /// Update counterpart of `attachFreshDownloader`: the new downloader
    /// targets this epoch's staging file and never the canonical path.
    func attachUpdateDownloader(
        for choice: ASRModelChoice,
        epoch: UUID,
        artifact: ASRModelArtifact
    ) -> ModelDownloader? {
        guard let record = records[choice], record.epoch == epoch, record.isEpochLive,
              record.kind == .update, let stagingURL = record.stagingURL else { return nil }
        return attach(
            record: record, for: choice, epoch: epoch, artifact: artifact,
            mode: .update(stagingURL: stagingURL)
        )
    }

    private func attach(
        record: Record,
        for choice: ASRModelChoice,
        epoch: UUID,
        artifact: ASRModelArtifact,
        mode: ModelDownloaderMode
    ) -> ModelDownloader {
        let downloader = hooks.makeDownloader(choice, artifact, epoch, mode)
        downloader.onEvent = { [weak self] event in
            self?.accept(event: event, for: choice)
        }
        var updated = record
        updated.downloader = downloader
        updated.state = .downloading(progress: 0, bytes: 0, total: artifact.exactBytes)
        records[choice] = updated
        return downloader
    }

    // MARK: - Events

    /// Accepts one epoch-tagged downloader event. Only the current live epoch
    /// may mutate its record, and only in a compatible state. A stale
    /// `.staged` event only schedules removal of the exact staging file it
    /// carries, after checking that the file sits inside the staging
    /// directory; it never clears a newer gate or touches a canonical file.
    func accept(event: ModelDownloaderEvent, for choice: ASRModelChoice) {
        switch event {
        case let .downloading(epoch, progress, bytes, total):
            acceptDownloading(
                epoch: epoch, progress: progress, bytes: bytes, total: total, for: choice
            )
        case let .failed(epoch, message):
            acceptFailed(epoch: epoch, message: message, for: choice)
        case let .done(epoch, _):
            acceptDone(epoch: epoch, for: choice)
        case let .staged(epoch, stagingURL):
            acceptStaged(epoch: epoch, stagingURL: stagingURL, for: choice)
        }
    }

    private func acceptDownloading(
        epoch: UUID, progress: Double, bytes: Int64, total: Int64?, for choice: ASRModelChoice
    ) {
        guard var record = records[choice], record.epoch == epoch, record.isEpochLive else {
            return
        }
        switch record.state {
        case .preparing, .downloading:
            record.state = .downloading(progress: progress, bytes: bytes, total: total)
            records[choice] = record
        case .installing, .failed:
            return
        }
    }

    private func acceptFailed(epoch: UUID, message: String, for choice: ASRModelChoice) {
        guard let record = records[choice], record.epoch == epoch, record.isEpochLive else {
            return
        }
        switch record.state {
        case .preparing, .downloading:
            _ = failCurrentEpoch(epoch, for: choice, message: message)
            host?.modelTransferDidFail(choice: choice, kind: record.kind)
        case .installing, .failed:
            return
        }
    }

    private func acceptDone(epoch: UUID, for choice: ASRModelChoice) {
        guard let record = records[choice], record.epoch == epoch, record.isEpochLive,
              record.kind == .freshDownload else { return }
        switch record.state {
        case .preparing, .downloading:
            records[choice] = nil
            host?.modelTransferDidInstallFresh(choice: choice)
        case .installing, .failed:
            return
        }
    }

    private func acceptStaged(
        epoch: UUID, stagingURL: URL, for choice: ASRModelChoice
    ) {
        guard let record = records[choice], record.epoch == epoch, record.isEpochLive,
              record.kind == .update else
        {
            discardStaleStagingFile(stagingURL)
            return
        }
        switch record.state {
        case .preparing, .downloading:
            var committing = record
            committing.state = .installing
            records[choice] = committing
            host?.modelTransferDidStageUpdate(choice: choice, epoch: epoch, stagingURL: stagingURL)
        case .installing:
            return
        case .failed:
            discardStaleStagingFile(stagingURL)
        }
    }

    /// Deletes one exact stale staging file off the main actor, only when it
    /// sits directly inside this registry's staging directory. A URL outside
    /// that directory is never touched.
    func discardStaleStagingFile(_ url: URL) {
        guard url.deletingLastPathComponent().standardizedFileURL
            == stagingDirectory.standardizedFileURL else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Injectable boundaries of the transfer lifecycle: every step that touches
/// the network transport, the filesystem, or the resident engine is a hook
/// defaulting to production so tests can suspend or fail each one.
@MainActor
struct ModelTransferHooks {
    /// Builds the one-shot downloader for a freshly minted epoch. `AppModel`
    /// wires the injected verdict store into it.
    var makeDownloader: @MainActor (
        ASRModelChoice, ASRModelArtifact, UUID, ModelDownloaderMode
    ) -> ModelDownloader
    /// Off-main inspection of the canonical destination before a downloader
    /// launches.
    var prepareDestination: @Sendable (
        URL, ASRModelArtifact, ModelVerifier.VerdictStore
    ) async -> ModelDestinationPreflight
    /// Target-scoped warm-engine settlement for an update.
    var prepareEviction: @MainActor (String) async -> UpdateEvictionOutcome
    /// Moves a verified staging file onto its canonical destination and
    /// records the destination's pin-aware verdict. Throwing leaves neither a
    /// partial destination nor the staging file behind.
    var commitStaged: @MainActor (
        URL, URL, ASRModelArtifact, ModelVerifier.VerdictStore
    ) throws -> Void
    /// Persists the one-way retirement marker first, then best-effort removes
    /// the choice's canonical legacy files and forgets their verdicts.
    var retireLegacyAndCleanUp: @MainActor (
        ASRModelChoice, URL, ModelLegacyRetirement, ModelVerifier.VerdictStore
    ) async -> Void

    init(
        makeDownloader: @escaping @MainActor (
            ASRModelChoice, ASRModelArtifact, UUID, ModelDownloaderMode
        ) -> ModelDownloader = { choice, artifact, epoch, mode in
            ModelDownloader(choice: choice, artifact: artifact, epoch: epoch, mode: mode)
        },
        prepareDestination: @escaping @Sendable (
            URL, ASRModelArtifact, ModelVerifier.VerdictStore
        ) async -> ModelDestinationPreflight = { destination, artifact, verdictStore in
            await ModelDestinationPreparer.prepare(
                destination: destination, artifact: artifact, verdictStore: verdictStore
            )
        },
        prepareEviction: @escaping @MainActor (String) async -> UpdateEvictionOutcome = { _ in
            .ready
        },
        commitStaged: @escaping @MainActor (
            URL, URL, ASRModelArtifact, ModelVerifier.VerdictStore
        ) throws -> Void = { staged, canonical, artifact, verdicts in
            try ModelUpdateInstaller.install(
                staged: staged, canonical: canonical, artifact: artifact, verdicts: verdicts
            )
        },
        retireLegacyAndCleanUp: @escaping @MainActor (
            ASRModelChoice, URL, ModelLegacyRetirement, ModelVerifier.VerdictStore
        ) async -> Void = { choice, directory, retirement, verdicts in
            await ModelTransferHousekeeping.retireLegacyArtifactsAndCleanUp(
                of: choice, in: directory, retirement: retirement, verdicts: verdicts
            )
        }
    ) {
        self.makeDownloader = makeDownloader
        self.prepareDestination = prepareDestination
        self.prepareEviction = prepareEviction
        self.commitStaged = commitStaged
        self.retireLegacyAndCleanUp = retireLegacyAndCleanUp
    }
}

/// Places a verified update staging file at its canonical app-owned location.
enum ModelUpdateInstaller {
    enum InstallError: LocalizedError, Equatable {
        case destinationNotRecorded

        var errorDescription: String? {
            switch self {
            case .destinationNotRecorded:
                "the installed file could not be recorded for verification"
            }
        }
    }

    /// Moves the verified staging file onto its canonical destination inside
    /// the app models directory and records the destination's pin-aware
    /// verdict. On any failure neither a partial destination nor the staging
    /// file is left behind, and the error is rethrown for the caller to
    /// surface. The destination is only removed on failure when this install
    /// removed or placed it.
    static func install(
        staged: URL,
        canonical: URL,
        artifact: ASRModelArtifact,
        verdicts: ModelVerifier.VerdictStore
    ) throws {
        let fm = FileManager.default
        var removedExisting = false
        var moved = false
        do {
            try fm.createDirectory(
                at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if fm.fileExists(atPath: canonical.path) {
                try fm.removeItem(at: canonical)
                removedExisting = true
            }
            try fm.moveItem(at: staged, to: canonical)
            moved = true
            verdicts.recordVerified(canonical, for: artifact)
            guard verdicts.isVerified(canonical, for: artifact) else {
                throw InstallError.destinationNotRecorded
            }
        } catch {
            if removedExisting || moved {
                try? fm.removeItem(at: canonical)
            }
            try? fm.removeItem(at: staged)
            throw error
        }
    }
}

/// Filesystem housekeeping around transfers: stale staging discard at launch,
/// and the one-way retirement tail shared by fresh installs and update
/// commits.
enum ModelTransferHousekeeping {
    /// Snapshots the staging directory and removes those entries off main.
    /// Only entries present when the call is made are touched, so a transfer
    /// that stages later in the same launch is never disturbed.
    @discardableResult
    static func discardStaleStagingFiles(in directory: URL) -> Task<Void, Never> {
        let stale = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        return Task.detached(priority: .utility) {
            for url in stale {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Persists the choice's legacy retirement marker and then removes its
    /// canonical legacy files, off the main actor. The marker is written
    /// before any cleanup, and cleanup is best-effort.
    static func retireLegacyArtifactsAndCleanUp(
        of choice: ASRModelChoice,
        in directory: URL,
        retirement: ModelLegacyRetirement,
        verdicts: ModelVerifier.VerdictStore
    ) async {
        await Task.detached(priority: .utility) {
            retirement.retireLegacyArtifacts(of: choice)
            ModelHousekeeping.removeRetiredLegacyArtifacts(
                of: choice, in: directory, retirement: retirement, verdicts: verdicts
            )
        }.value
    }
}
