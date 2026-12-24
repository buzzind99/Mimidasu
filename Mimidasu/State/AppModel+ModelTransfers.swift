import Foundation

// The model surface of `AppModel` around the transfer registry: typed
// availability reads and card presentation, selection admission, fresh
// downloads, and typed deletion. The Balanced update lifecycle lives in
// `ModelUpdateCoordinator.swift`.

/// Model-layer wiring, typed availability reads, and card presentation.
extension AppModel {
    /// Wires the registry to its owner, the session controller's gate
    /// question, and the host-bound hooks that need the fully initialized
    /// model (the injected verdict store and the controller's settlement).
    func wireModelTransfers() {
        let controller = sessionController
        let verdicts = modelVerdictStore
        modelTransfers.host = self
        modelTransfers.hooks.makeDownloader = { choice, artifact, epoch, mode in
            ModelDownloader(
                choice: choice, artifact: artifact, epoch: epoch, mode: mode,
                verdictStore: verdicts
            )
        }
        modelTransfers.hooks.prepareEviction = { path in
            await controller.prepareUpdateEviction(targetPath: path)
        }
        controller.isModelUpdateInFlight = { [weak self] in
            self?.hasActiveModelUpdate ?? false
        }
    }

    // MARK: - Typed availability

    func resolvedModel(for choice: ASRModelChoice) -> ResolvedASRModel? {
        modelAvailability[choice]
    }

    func resolvedModelURL(for choice: ASRModelChoice) -> URL? {
        modelAvailability[choice]?.url
    }

    func resolvedModelName(for choice: ASRModelChoice) -> String {
        ModelDisplay.modelName(for: choice, resolved: modelAvailability[choice])
    }

    /// Whether `choice` is the selected model.
    func isModelSelected(_ choice: ASRModelChoice) -> Bool {
        asrModelSettings.selected == choice
    }

    // MARK: - Registry activity reads

    /// Any choice has a transfer in `.preparing`, `.downloading`, or
    /// `.installing`.
    var hasActiveModelTransfer: Bool {
        modelTransfers.hasActiveTransfer
    }

    /// Any choice has an update in `.preparing`, `.downloading`, or
    /// `.installing`. A failed update is not active.
    var hasActiveModelUpdate: Bool {
        modelTransfers.hasActiveUpdate
    }

    /// An update record currently sits at the commit point `.installing`.
    var isModelUpdateInstalling: Bool {
        modelTransfers.isInstalling
    }

    /// `choice`'s update record is in `.preparing`, `.downloading`, or
    /// `.installing`.
    func isModelUpdateInFlight(for choice: ASRModelChoice) -> Bool {
        modelTransfers.isUpdateInFlight(for: choice)
    }

    /// True when the native ASR runtime is poisoned or quarantined: speech
    /// models must not be used again until the app restarts.
    var isRuntimeQuarantined: Bool {
        sessionController.runtimeQuarantined
    }

    // MARK: - Card presentation

    static let checkingModelSubtitle = "Checking model…"

    /// The one effective presentation of a model card: its name, subtitle,
    /// and transfer state. Settings and onboarding share the rules and differ
    /// only in subtitle style and the onboarding projection that never offers
    /// an update action.
    func modelCardPresentation(
        for choice: ASRModelChoice, surface: ModelCardSurface
    ) -> ModelCardPresentation {
        let resolved = modelAvailability[choice]
        let modelName = ModelDisplay.modelName(for: choice, resolved: resolved)
        let record = modelTransfers.record(for: choice)
        let updateOffered = isUpdateOffered(for: choice, resolved: resolved)
        if let record, record.state.isActive {
            return activeModelCardPresentation(
                for: choice, surface: surface, resolved: resolved,
                record: record, updateOffered: updateOffered
            )
        }
        guard hasSettledModelAvailability, !isCheckingModel else {
            return ModelCardPresentation(
                modelName: modelName, subtitlePrefix: Self.checkingModelSubtitle,
                updateArrowSuffix: nil, transfer: .checking
            )
        }
        if let record, case let .failed(message) = record.state {
            if record.kind == .update {
                if isResolvedLegacyAppOwned(resolved, for: choice) {
                    let state = updateGateState()
                    let subtitle = cardSubtitle(
                        for: choice, surface: surface, resolved: resolved,
                        isInstalling: false, arrowOffered: true
                    )
                    return ModelCardPresentation(
                        modelName: modelName,
                        subtitlePrefix: subtitle.prefix,
                        updateArrowSuffix: subtitle.updateArrowSuffix,
                        transfer: .failed(
                            message: message, retryEnabled: state.enabled, reason: state.reason
                        )
                    )
                }
            } else if resolved == nil {
                let state = freshRetryState()
                let subtitle = cardSubtitle(
                    for: choice, surface: surface, resolved: resolved,
                    isInstalling: false, arrowOffered: updateOffered
                )
                return ModelCardPresentation(
                    modelName: modelName,
                    subtitlePrefix: subtitle.prefix,
                    updateArrowSuffix: subtitle.updateArrowSuffix,
                    transfer: .failed(
                        message: message, retryEnabled: state.enabled, reason: state.reason
                    )
                )
            }
        }
        let action = idleModelAction(
            for: choice, resolved: resolved, surface: surface, updateOffered: updateOffered
        )
        let subtitle = cardSubtitle(
            for: choice, surface: surface, resolved: resolved,
            isInstalling: false, arrowOffered: updateOffered
        )
        return ModelCardPresentation(
            modelName: modelName, subtitlePrefix: subtitle.prefix,
            updateArrowSuffix: subtitle.updateArrowSuffix, transfer: .idle(action: action)
        )
    }

    /// The card while a transfer is active. A committed update whose
    /// publication could not be confirmed keeps its record (and gate) but
    /// renders the error with Retry disabled instead of an installing status.
    private func activeModelCardPresentation(
        for choice: ASRModelChoice,
        surface: ModelCardSurface,
        resolved: ResolvedASRModel?,
        record: ModelTransferRegistry.Record,
        updateOffered: Bool
    ) -> ModelCardPresentation {
        let modelName = ModelDisplay.modelName(for: choice, resolved: resolved)
        let subtitle = cardSubtitle(
            for: choice, surface: surface, resolved: resolved,
            isInstalling: record.state == .installing,
            arrowOffered: updateOffered || isResolvedLegacyAppOwned(resolved, for: choice)
        )
        if record.state == .installing, let message = record.installingError {
            return ModelCardPresentation(
                modelName: modelName, subtitlePrefix: subtitle.prefix,
                updateArrowSuffix: subtitle.updateArrowSuffix,
                transfer: .failed(
                    message: message, retryEnabled: false,
                    reason: ModelUpdateCopy.unconfirmedRetryReason
                )
            )
        }
        return ModelCardPresentation(
            modelName: modelName, subtitlePrefix: subtitle.prefix,
            updateArrowSuffix: subtitle.updateArrowSuffix,
            transfer: activeTransferPresentation(record.state)
        )
    }

    private func activeTransferPresentation(
        _ state: ModelTransferRegistry.TransferState
    ) -> ModelCardTransferPresentation {
        switch state {
        case .preparing:
            .preparing
        case let .downloading(progress, bytes, total):
            .downloading(progress: progress, bytes: bytes, total: total)
        case .installing:
            .installing
        case .failed:
            .checking
        }
    }

    private func cardSubtitle(
        for choice: ASRModelChoice,
        surface: ModelCardSurface,
        resolved: ResolvedASRModel?,
        isInstalling: Bool,
        arrowOffered: Bool
    ) -> (prefix: String, updateArrowSuffix: String?) {
        switch surface {
        case .settings:
            ModelDisplay.settingsSubtitleParts(
                for: choice, resolved: resolved, isInstalling: isInstalling,
                updateOffered: arrowOffered
            )
        case .onboarding:
            (ModelDisplay.modelName(for: choice, resolved: resolved), nil)
        }
    }

    /// True when `resolved` is a verified, app-owned legacy artifact directly
    /// in the models directory that the one-way marker has not retired.
    func isResolvedLegacyAppOwned(
        _ resolved: ResolvedASRModel?, for choice: ASRModelChoice
    ) -> Bool {
        guard let resolved, resolved.choice == choice, resolved.source == .downloaded,
              choice.legacyArtifacts.contains(resolved.artifact),
              ModelInventory.isAppOwned(resolved.url, modelsDirectory: modelFilesDirectory)
        else { return false }
        return !legacyRetirement.isRetired(resolved.artifact, for: choice)
    }

    func isUpdateOffered(for choice: ASRModelChoice, resolved: ResolvedASRModel?) -> Bool {
        ModelUpdatePolicy.isUpdateOffered(
            choice: choice, resolved: resolved, modelsDirectory: modelFilesDirectory,
            hasSettledAvailability: hasSettledModelAvailability,
            isChecking: isCheckingModel, retirement: legacyRetirement
        )
    }

    /// Whether an update-type action (Update or Retry of an update) may start,
    /// and why not when it may not. Quarantine dominates every other reason.
    private func updateGateState() -> (enabled: Bool, reason: String?) {
        if isRuntimeQuarantined {
            return (false, ASRRuntimeQuarantine.restartMessage)
        }
        if SessionPhaseMachine.isLiveOrStopping(phase) {
            return (false, "End the session to update")
        }
        if importLockActive {
            return (false, "Unavailable while importing")
        }
        return (true, nil)
    }

    /// Whether Retry of a failed fresh download may start, and why not.
    private func freshRetryState() -> (enabled: Bool, reason: String?) {
        if isRuntimeQuarantined {
            return (false, ASRRuntimeQuarantine.restartMessage)
        }
        return (true, nil)
    }

    private func idleModelAction(
        for choice: ASRModelChoice,
        resolved: ResolvedASRModel?,
        surface: ModelCardSurface,
        updateOffered: Bool
    ) -> ModelCardAction {
        guard let resolved else { return .download }
        guard isResolvedLegacyAppOwned(resolved, for: choice), updateOffered else {
            return .none
        }
        // Onboarding never renders an update control; it picks a download
        // target only.
        guard surface == .settings else { return .none }
        let state = updateGateState()
        return .update(enabled: state.enabled, reason: state.reason)
    }

    /// Clears failed records whose failure no longer applies: a Balanced
    /// update record once Haas stops resolving as a verified app-owned legacy
    /// artifact ahead of the marker, and a fresh-download record once its
    /// choice resolves (for example a model dropped into the models directory
    /// after the failed attempt). Called after every availability publication
    /// and after every delete.
    func clearStickyFailedRecordsIfNeeded() {
        for choice in ASRModelChoice.allCases {
            guard let record = modelTransfers.record(for: choice),
                  case .failed = record.state else { continue }
            let stale: Bool = switch record.kind {
            case .update:
                !isResolvedLegacyAppOwned(modelAvailability[choice], for: choice)
            case .freshDownload:
                modelAvailability[choice] != nil
            }
            guard stale else { continue }
            modelTransfers.clearFailedRecord(for: choice)
        }
    }

    // MARK: - Selection admission

    func isModelSelectable(_ choice: ASRModelChoice, surface: ModelCardSurface) -> Bool {
        modelSelectionDisabledReason(choice, surface: surface) == nil
    }

    /// Why `choice` cannot be selected on `surface`, or nil when it can.
    func modelSelectionDisabledReason(
        _ choice: ASRModelChoice, surface: ModelCardSurface
    ) -> String? {
        if isModelUpdateInFlight(for: choice) {
            return "Updating \(choice.displayName) model…"
        }
        if surface == .settings, modelAvailability[choice] == nil {
            return "Not downloaded"
        }
        if SessionPhaseMachine.isLiveOrStopping(phase) {
            return "End the session to change models"
        }
        if importLockActive {
            return "Unavailable while importing"
        }
        return nil
    }

    /// Switches the active ASR model. Only a resolved model can be selected on
    /// Settings, and a session that exists must never be re-modelled mid-flight.
    /// The published availability already holds the resolved target, so the
    /// selection tail (`modelURL`, phase, warm-up) applies from that snapshot
    /// without starting another resolve pass; a commit-owned refresh still
    /// republishes the selection when an update finishes.
    func selectModel(_ choice: ASRModelChoice) {
        guard isModelSelectable(choice, surface: .settings), asrModelSettings.selected != choice else { return }
        asrModelSettings.select(choice)
        applyPublishedSelection()
    }

    /// The onboarding picker's admission: it may pick an undownloaded target,
    /// but the shared gate still refuses the updating Haas choice and a live
    /// session or import. Persists only when allowed.
    @discardableResult
    func onboardingSelectModel(_ choice: ASRModelChoice) -> Bool {
        guard isModelSelectable(choice, surface: .onboarding) else { return false }
        guard asrModelSettings.selected != choice else { return true }
        asrModelSettings.select(choice)
        guard hasSettledModelAvailability else { return true }
        applyPublishedSelection()
        if modelAvailability[choice] == nil {
            spawnModelAvailabilityRefresh()
        }
        return true
    }

    /// Called after a fresh download of `choice` completes (explicit intent):
    /// re-resolves availability so the new file is verified, then auto-selects
    /// it. Under the import lock the refresh still publishes availability, but
    /// selecting is refused and the adopt intent is dropped. While an update is
    /// installing the refresh defers; the selection persists and the commit's
    /// publication picks it up.
    func adoptDownloadedModel(_ choice: ASRModelChoice) async {
        await refreshModelAvailability()
        guard !importLockActive else { return }
        if modelTransfers.isInstalling, modelAvailability[choice] == nil {
            // The freshly verified file is on disk, but the commit-owned
            // refresh will not publish until the update finishes. Persist the
            // choice now so that publication resolves it as the selection.
            guard !isModelUpdateInFlight(for: choice) else { return }
            asrModelSettings.select(choice)
            return
        }
        selectModel(choice)
    }

    // MARK: - Inventory and deletion

    /// The models the app itself downloaded, in picker order. The map is a
    /// snapshot: a file deleted outside the app keeps its entry until the next
    /// check, so a choice whose file is gone is not installed — it neither
    /// counts toward the last-model rule nor becomes a hand-over target.
    var installedModels: [ASRModelChoice] {
        ModelInventory.installed(
            in: modelAvailability, modelsDirectory: modelFilesDirectory
        ).filter { choice in
            guard let resolved = modelAvailability[choice] else { return false }
            return FileManager.default.fileExists(atPath: resolved.url.path)
        }
    }

    /// Whether this card may offer its delete control right now.
    func canDeleteModel(_ choice: ASRModelChoice) -> Bool {
        !importLockActive
            && ModelInventory.canDelete(
                choice,
                installed: installedModels,
                isLiveOrStopping: SessionPhaseMachine.isLiveOrStopping(phase)
            )
    }

    /// Deletes one downloaded model file. The last installed model is refused
    /// here as well as hidden in the UI — the rule is enforced twice on purpose.
    ///
    /// Deleting the resolved artifact removes exactly the file it names:
    /// deleting legacy Haas removes v1.0 even beside a corrupt v1.5 sibling;
    /// deleting current Haas persists the one-way marker first and removes the
    /// legacy siblings. Deleting the model in use hands over to the first
    /// remaining one in picker order before any refresh runs, so the selection
    /// never resolves to nil and the phase never leaves idle.
    @discardableResult
    func deleteDownloadedModel(_ choice: ASRModelChoice) async -> Bool {
        guard canDeleteModel(choice) else { return false }
        // An in-flight pass would otherwise publish a map computed before the
        // unlink and resurrect the entry.
        await initialModelCheck?.value
        guard !hasActiveModelTransfer, canDeleteModel(choice),
              let resolved = modelAvailability[choice] else { return false }

        let replacement = ModelInventory.replacement(
            deleting: choice, installed: installedModels
        )
        let wasSelected = asrModelSettings.selected == choice
        // The countable set is all app-owned, so a selected delete always has a
        // successor; refuse rather than strand the selection if it ever does not.
        if wasSelected, replacement == nil {
            return false
        }
        // Final lock re-check immediately before the unlink: a delete that
        // parked across an await aborts here leaving selection and file intact.
        guard !importLockActive else { return false }
        if resolved.artifact == choice.currentArtifact, !choice.legacyArtifacts.isEmpty {
            // Deleting the current target must never resurrect a legacy sibling.
            legacyRetirement.retireLegacyArtifacts(of: choice)
        }
        do {
            try modelRemove(resolved)
        } catch {
            toasts.post(
                key: ToastKey.modelDelete,
                style: .yellowAuto,
                title: "Couldn't delete \(choice.displayName) model",
                body: "The model is still installed. \(error.localizedDescription)"
            )
            return false
        }

        // A pass that started before the unlink could still publish this path;
        // the tombstone keeps the deleted files out of every later map.
        deletedModelURLs.insert(resolved.url)
        if resolved.artifact == choice.currentArtifact {
            for legacy in choice.legacyArtifacts {
                deletedModelURLs.insert(
                    modelFilesDirectory.appendingPathComponent(legacy.ggufFileName)
                )
            }
        }
        modelAvailability.removeValue(forKey: choice)
        clearStickyFailedRecordsIfNeeded()
        if wasSelected, let replacement {
            // Point the active model at its replacement from the published map
            // before any render can start a session from the path just unlinked.
            modelURL = modelAvailability[replacement]?.url
            selectModel(replacement)
            // A concurrent selection change owns the switch now; the card flip
            // is the feedback, and the toast must not claim a stale successor.
            if asrModelSettings.selected == replacement {
                toasts.post(
                    key: ToastKey.modelDelete,
                    style: .info,
                    title: "Deleted \(choice.displayName) model",
                    body: "Switched to \(replacement.displayName)."
                )
            }
        }
        return true
    }
}

// MARK: - Registry intents

extension AppModel {
    /// Starts a fresh download of `choice`'s current target. Only a settled,
    /// unresolved choice may start one: a resolved model has nothing to
    /// download, and a verified app-owned legacy Haas must use Update instead.
    func startModelDownload(_ choice: ASRModelChoice) {
        beginFreshModelDownload(choice, replacingFailedRecord: false)
    }

    /// Starts the one-way Balanced update. Only `.haas`, only from a settled
    /// verified app-owned legacy resolution, and only while idle and outside an
    /// import. The gate is claimed synchronously before any await.
    func startModelUpdate(_ choice: ASRModelChoice) {
        beginModelUpdate(choice, replacingFailedRecord: false)
    }

    /// Retries `choice`'s failed transfer with the kind its record carries.
    /// Quarantine refuses both retries.
    func retryModelTransfer(_ choice: ASRModelChoice) {
        guard let record = modelTransfers.record(for: choice),
              case .failed = record.state else { return }
        switch record.kind {
        case .update:
            beginModelUpdate(choice, replacingFailedRecord: true)
        case .freshDownload:
            beginFreshModelDownload(choice, replacingFailedRecord: true)
        }
    }

    /// Cancels the current transfer. During `.preparing` the epoch token is
    /// retired at once while the record and its gate stay held until
    /// preparation returns; during `.downloading` the record clears immediately
    /// and the downloader is cancelled. Cancel is ignored while `.installing`
    /// and after a failure.
    func cancelModelTransfer(_ choice: ASRModelChoice) {
        guard let record = modelTransfers.record(for: choice) else { return }
        switch record.state {
        case .preparing:
            modelTransfers.retireEpoch(record.epoch, for: choice)
        case .downloading:
            guard let downloader = modelTransfers.cancelDownloading(
                record.epoch, for: choice
            ) else { return }
            downloader.cancel()
            if record.kind == .update {
                sessionController.releaseUpdateHold()
                spawnModelAvailabilityRefresh()
            }
        case .installing, .failed:
            return
        }
    }
}

// MARK: - Fresh download flow

extension AppModel {
    private func beginFreshModelDownload(
        _ choice: ASRModelChoice, replacingFailedRecord: Bool
    ) {
        guard hasSettledModelAvailability, !isCheckingModel else { return }
        if let record = modelTransfers.record(for: choice) {
            guard replacingFailedRecord, case .failed = record.state else { return }
            // Retry of a failed transfer refuses a poisoned runtime; a fresh
            // first download is still allowed.
            guard !isRuntimeQuarantined else { return }
        } else {
            guard !replacingFailedRecord else { return }
        }
        // Classification from the settled snapshot: a resolved model has
        // nothing to download, and a resolved legacy Haas must update.
        guard modelAvailability[choice] == nil else { return }
        let artifact = choice.currentArtifact
        let record = modelTransfers.begin(.freshDownload, for: choice)
        let epoch = record.epoch
        Task { @MainActor [weak self] in
            await self?.runFreshModelDownload(choice: choice, artifact: artifact, epoch: epoch)
        }
    }

    private func runFreshModelDownload(
        choice: ASRModelChoice, artifact: ASRModelArtifact, epoch: UUID
    ) async {
        let destination = ModelLocator.downloadedURL(for: artifact, in: modelFilesDirectory)
        let preflight = await modelTransfers.hooks.prepareDestination(
            destination, artifact, modelVerdictStore
        )
        guard modelTransfers.isLiveEpoch(epoch, for: choice) else {
            // Cancelled while preparing: clean idle, nothing staged, no adopt.
            modelTransfers.clearPreparing(epoch, for: choice)
            return
        }
        switch preflight {
        case .alreadyVerified:
            guard modelTransfers.clearPreparing(epoch, for: choice) else { return }
            await completeFreshModelInstall(choice)
        case .absent:
            guard let downloader = modelTransfers.attachFreshDownloader(
                for: choice, epoch: epoch, artifact: artifact, destination: destination
            ) else {
                modelTransfers.clearPreparing(epoch, for: choice)
                return
            }
            downloader.start()
        }
    }

    /// Fresh completion tail: retire any legacy artifacts of the choice before
    /// adopting the newly installed target, then verify, select, and warm it
    /// through the normal adopt path. Defense in depth: even a legacy sibling
    /// that appeared out of band is retired and removed.
    func completeFreshModelInstall(_ choice: ASRModelChoice) async {
        if !choice.legacyArtifacts.isEmpty {
            await modelTransfers.hooks.retireLegacyAndCleanUp(
                choice, modelFilesDirectory, legacyRetirement, modelVerdictStore
            )
        }
        await adoptDownloadedModel(choice)
    }

    /// Spawns one normal availability pass (the failure and cancel re-warm
    /// paths).
    func spawnModelAvailabilityRefresh() {
        Task { @MainActor [weak self] in
            await self?.refreshModelAvailability()
        }
    }
}

// MARK: - Registry host callbacks

extension AppModel {
    /// A downloader reported failure for its current live epoch; the record is
    /// already `.failed`. An update releases its engine hold and re-resolves so
    /// the intact legacy model warms again. A fresh failure only shows its card
    /// while the choice is unresolved; if availability already resolved the
    /// choice (for example a model dropped in while the download was running),
    /// the failure record is stale and is cleared instead of hiding behind a
    /// resolved card.
    func modelTransferDidFail(choice: ASRModelChoice, kind: ModelTransferKind) {
        if kind == .update {
            sessionController.releaseUpdateHold()
            spawnModelAvailabilityRefresh()
            return
        }
        if modelAvailability[choice] != nil {
            modelTransfers.clearFailedRecord(for: choice)
        }
    }

    /// A fresh download finished and its epoch's record already cleared: retire
    /// legacy artifacts, then adopt the new model.
    func modelTransferDidInstallFresh(choice: ASRModelChoice) {
        Task { @MainActor [weak self] in
            await self?.completeFreshModelInstall(choice)
        }
    }

    /// The current live update epoch staged its verified file; the registry
    /// already moved the record to the commit point `.installing`. Run the
    /// serialized commit.
    func modelTransferDidStageUpdate(choice: ASRModelChoice, epoch: UUID, stagingURL: URL) {
        Task { @MainActor [weak self] in
            await self?.runModelUpdateCommit(choice: choice, epoch: epoch, stagingURL: stagingURL)
        }
    }
}
