import Foundation

/// User-facing copy for a committed update whose availability publication
/// could not be observed.
enum ModelUpdateCopy {
    static let unconfirmedMessage =
        "The update could not be confirmed. Restart Mimidasu and try again."
    static let unconfirmedRetryReason = "Restart Mimidasu to finish the update."
}

/// The update coordinator's lifecycle: synchronous gate claim, target-scoped
/// engine settlement, epoch-bound download/stage, the serialized MainActor
/// commit, and commit-owned availability publication.
extension AppModel {

    /// Starts (or retries) the one-way Balanced update. Every eligibility
    /// rule is re-checked synchronously, and `.preparing` plus the engine hold
    /// are published before this function suspends: no session, import,
    /// selection, or warm-up can slip in between the check and the claim.
    func beginModelUpdate(_ choice: ASRModelChoice, replacingFailedRecord: Bool) {
        guard let resolved = updateStartCandidate(
            choice: choice, replacingFailedRecord: replacingFailedRecord
        ) else { return }
        let record = modelTransfers.begin(.update, for: choice)
        sessionController.holdUpdateTarget(resolved.url.path)
        Task { @MainActor [weak self] in
            await self?.runModelUpdatePreparation(
                choice: choice, epoch: record.epoch, legacy: resolved
            )
        }
    }

    /// The synchronous eligibility check for starting or retrying an update.
    /// Returns the verified app-owned legacy resolution it would update.
    private func updateStartCandidate(
        choice: ASRModelChoice, replacingFailedRecord: Bool
    ) -> ResolvedASRModel? {
        guard choice == .haas, hasSettledModelAvailability, !isCheckingModel,
              !isRuntimeQuarantined, !SessionPhaseMachine.isLiveOrStopping(phase),
              !importLockActive
        else { return nil }
        if let existing = modelTransfers.record(for: choice) {
            switch existing.kind {
            case .update:
                guard replacingFailedRecord, case .failed = existing.state else { return nil }
            case .freshDownload:
                // A failed fresh download is stale once the legacy target is
                // resolved and offered for update; it must not make the
                // enabled Update arrow silently inert.
                guard case .failed = existing.state else { return nil }
            }
        } else {
            guard !replacingFailedRecord else { return nil }
        }
        guard let resolved = modelAvailability[choice],
              isResolvedLegacyAppOwned(resolved, for: choice),
              isUpdateOffered(for: choice, resolved: resolved)
        else { return nil }
        return resolved
    }

    /// Settlement and preflight. The epoch token can be retired by Cancel
    /// while this suspends: a clean settlement then returns the record to
    /// idle, while a refusal/leak/failure still becomes `.failed`.
    private func runModelUpdatePreparation(
        choice: ASRModelChoice, epoch: UUID, legacy: ResolvedASRModel
    ) async {
        let outcome = await modelTransfers.hooks.prepareEviction(legacy.url.path)
        switch outcome {
        case .refusedByLeaseOrCheckout:
            finishUpdateFailure(
                choice: choice, epoch: epoch,
                message: "Couldn't start the update because the speech engine is in use. "
                    + "End the session or wait for the import to finish, then try again."
            )
            return
        case .closeLeaked, .runtimePoisoned:
            finishUpdateFailure(
                choice: choice, epoch: epoch, message: ASRRuntimeQuarantine.restartMessage
            )
            return
        case .ready, .evicted:
            break
        }
        guard stillLiveForUpdate(choice: choice, epoch: epoch) else { return }
        guard !isRuntimeQuarantined else {
            finishUpdateFailure(
                choice: choice, epoch: epoch, message: ASRRuntimeQuarantine.restartMessage
            )
            return
        }
        let artifact = choice.currentArtifact
        let canonical = ModelLocator.downloadedURL(for: artifact, in: modelFilesDirectory)
        let preflight = await modelTransfers.hooks.prepareDestination(
            canonical, artifact, modelVerdictStore
        )
        guard stillLiveForUpdate(choice: choice, epoch: epoch) else { return }
        switch preflight {
        case .alreadyVerified:
            await finishAlreadyInstalledUpdate(choice: choice, epoch: epoch)
        case .absent:
            guard let downloader = modelTransfers.attachUpdateDownloader(
                for: choice, epoch: epoch, artifact: artifact
            ) else {
                finishCancelledPreparation(choice: choice, epoch: epoch)
                return
            }
            downloader.start()
        }
    }

    /// Whether `epoch` is still the current live update epoch. A current but
    /// retired epoch is a clean Cancel during preparation and clears here.
    private func stillLiveForUpdate(choice: ASRModelChoice, epoch: UUID) -> Bool {
        guard modelTransfers.isCurrentEpoch(epoch, for: choice) else { return false }
        if modelTransfers.isLiveEpoch(epoch, for: choice) { return true }
        finishCancelledPreparation(choice: choice, epoch: epoch)
        return false
    }

    /// Clean settlement/preflight after Cancel retired a `.preparing` epoch:
    /// only the same preparing record clears, the hold releases, and the
    /// intact legacy model is re-resolved and warmed.
    private func finishCancelledPreparation(choice: ASRModelChoice, epoch: UUID) {
        guard modelTransfers.clearPreparing(epoch, for: choice) else { return }
        sessionController.releaseUpdateHold()
        spawnModelAvailabilityRefresh()
    }

    /// Turns the current epoch into `.failed` (even when Cancel already
    /// retired its token), releases the hold, and re-resolves so the intact
    /// legacy model is offered again when the runtime allows it.
    private func finishUpdateFailure(
        choice: ASRModelChoice, epoch: UUID, message: String
    ) {
        guard modelTransfers.isCurrentEpoch(epoch, for: choice),
              modelTransfers.failCurrentEpoch(epoch, for: choice, message: message)
        else { return }
        sessionController.releaseUpdateHold()
        spawnModelAvailabilityRefresh()
    }

    /// Serialized MainActor commit for the current live update epoch. The
    /// registry already moved the record to `.installing`, so Cancel is
    /// ignored from here on. A verified app-owned v1.5 is moved to canonical,
    /// recorded, and retired before cleanup; only after the commit-owned
    /// availability publication is observed does the gate clear or the toast
    /// post.
    func runModelUpdateCommit(
        choice: ASRModelChoice, epoch: UUID, stagingURL: URL
    ) async {
        guard choice == .haas, modelTransfers.isInstalling(epoch: epoch, for: choice) else {
            return
        }
        let artifact = choice.currentArtifact
        let canonical = ModelLocator.downloadedURL(for: artifact, in: modelFilesDirectory)
        do {
            try modelTransfers.hooks.commitStaged(
                stagingURL, canonical, artifact, modelVerdictStore
            )
        } catch {
            finishUpdateFailure(
                choice: choice, epoch: epoch,
                message: "Update failed: \(error.localizedDescription)"
            )
            return
        }
        legacyRetirement.retireLegacyArtifacts(of: choice)
        await modelTransfers.hooks.retireLegacyAndCleanUp(
            choice, modelFilesDirectory, legacyRetirement, modelVerdictStore
        )
        await publishCommittedUpdate(
            choice: choice, epoch: epoch, expectedURL: canonical, artifact: artifact
        )
    }

    /// A verified canonical target already exists when preparation reaches
    /// preflight (for example an out-of-band copy or a raced install): treat
    /// it as the completed update without downloading anything.
    private func finishAlreadyInstalledUpdate(choice: ASRModelChoice, epoch: UUID) async {
        guard modelTransfers.isCurrentEpoch(epoch, for: choice) else { return }
        guard modelTransfers.beginInstalling(epoch, for: choice) else {
            if !modelTransfers.isLiveEpoch(epoch, for: choice) {
                finishCancelledPreparation(choice: choice, epoch: epoch)
            }
            return
        }
        legacyRetirement.retireLegacyArtifacts(of: choice)
        await modelTransfers.hooks.retireLegacyAndCleanUp(
            choice, modelFilesDirectory, legacyRetirement, modelVerdictStore
        )
        let artifact = choice.currentArtifact
        let canonical = ModelLocator.downloadedURL(for: artifact, in: modelFilesDirectory)
        await publishCommittedUpdate(
            choice: choice, epoch: epoch, expectedURL: canonical, artifact: artifact
        )
    }

    /// Commit-owned publication: while the record stays `.installing`, no
    /// other pass may start or publish. This runs the non-deferred refresh and
    /// only completes the update once it observes the typed app-owned v1.5.
    private func publishCommittedUpdate(
        choice: ASRModelChoice, epoch: UUID, expectedURL: URL, artifact: ASRModelArtifact
    ) async {
        await performModelAvailabilityRefresh(resolve: modelResolve)
        guard modelTransfers.isInstalling(epoch: epoch, for: choice) else { return }
        let published = modelAvailability[choice]
        let confirmed = published?.source == .downloaded
            && published?.artifact == artifact
            && published?.url.standardizedFileURL == expectedURL.standardizedFileURL
            && FileManager.default.fileExists(atPath: expectedURL.path)
        guard confirmed else {
            // The file/marker stay; do not claim success, warm the model, or
            // release the gate. The report stays at the commit point so the
            // card surfaces the error instead of an enabled inert Retry.
            modelTransfers.failInstallingPublication(
                epoch, for: choice, message: ModelUpdateCopy.unconfirmedMessage
            )
            return
        }
        guard modelTransfers.clearRecord(epoch, for: choice) else { return }
        finishUpdateSuccess(choice: choice)
    }

    /// Clears the update gate, releases the queued coalesced refresh tails,
    /// re-arms the selected model's warm-up, and posts the single success
    /// toast. Selection was never changed by the update.
    private func finishUpdateSuccess(choice: ASRModelChoice) {
        sessionController.releaseUpdateHold()
        if pendingModelRefresh {
            pendingModelRefresh = false
            Task { @MainActor [weak self] in
                await self?.refreshModelAvailability()
                self?.scheduleSelectedWarmUpAfterUpdate()
            }
        } else {
            scheduleSelectedWarmUpAfterUpdate()
        }
        if choice == .haas {
            toasts.post(
                key: ToastKey.modelUpdate,
                style: .info,
                title: "Balanced updated",
                body: "Haas-ja-v1.5 is installed."
            )
        }
    }

    private func scheduleSelectedWarmUpAfterUpdate() {
        guard !isRuntimeQuarantined, !hasActiveModelUpdate else { return }
        let selected = asrModelSettings.selected
        sessionController.scheduleWarmUpIfNeeded(modelURL: modelAvailability[selected]?.url)
    }
}
