import Foundation

// The file-import surface of `AppModel`: the entry gates and host-side
// effects (toasts, overlays, the archive kick, model drains) around
// `StagedImport`, which owns the staged session, its control phase, the
// press preflight and the active run's lifecycle. Terminal handling lives
// in `AppModel+FileImportTerminal`.

extension AppModel {
    /// The import lock: held from staging appearance through every running
    /// and prompting state until a terminal outcome releases it.
    var importLockActive: Bool {
        stagedImport.isActive
    }

    // MARK: - Published state facades

    /// The staged import's one published state, or nil when no file holds
    /// the pane. Reading it observes the owner; assigning is a test seam
    /// that installs a hand-built snapshot into the owner.
    var importStaging: StagedImportState? {
        get { stagedImport.state }
        set { stagedImport.install(state: newValue) }
    }

    /// The staged file's URL; the setter is a test seam for fixtures that
    /// install a snapshot before naming its file.
    var importStagedURL: URL? {
        get { stagedImport.url }
        set { stagedImport.setStagedURL(newValue) }
    }

    /// The security-scoped grant currently held for the staged file.
    var importAccess: ScopedFileAccess? {
        stagedImport.access
    }

    /// The active run job, created when a prepared press proceeds and
    /// cleared at its terminal.
    var fileImportJob: FileImportJob? {
        stagedImport.activeJob
    }

    /// True while the phase-2 confirmation dwell retains a prepared press.
    var pendingImportPhase2Confirmation: Bool {
        stagedImport.isAwaitingConfirmation
    }

    /// The prepared press retained by the confirmation dwell.
    var pendingImportPress: PreparedPress? {
        stagedImport.pendingPress
    }

    /// The persisted sentence count awaiting a keep/discard answer, set
    /// while the import prompt is presented; nil otherwise.
    var pendingImportDiscardPromptCount: Int? {
        stagedImport.pendingPromptCount
    }

    /// Wires the owner's host reads and terminal callback; runs once the
    /// model is fully initialized.
    func wireFileImport() {
        stagedImport.isBulkRunBusy = { [weak self] in
            self?.archiveTranslationJob.isBusy ?? false
        }
        stagedImport.onTerminal = { [weak self] outcome in
            self?.handleImportTerminal(outcome)
        }
    }

    // MARK: - Staging

    /// Stages one chosen file behind the entry gates: no pending disclosure
    /// sheet, no existing import, a not-live-not-stopping phase, no model
    /// check in flight and at least one available model. The owner holds
    /// the access, seeds the picks and starts the eager probe.
    @discardableResult
    func stageImportedFile(url: URL, securityScoped: Bool) -> Bool {
        guard translationSession.providerAwaitingDisclosure == nil, !importLockActive else {
            return false
        }
        guard !hasActiveModelUpdate else {
            postEntryRefusal(FileImportCopy.entryModelUpdating)
            return false
        }
        guard !isRuntimeQuarantined else {
            postEntryRefusal(FileImportCopy.entryRuntimeQuarantined)
            return false
        }
        guard !SessionPhaseMachine.isLiveOrStopping(phase) else {
            postEntryRefusal(FileImportCopy.entryLiveSession)
            return false
        }
        guard !isCheckingModel else {
            postEntryRefusal(FileImportCopy.entryModelsLoading)
            return false
        }
        guard !modelAvailability.isEmpty else {
            postEntryRefusal(FileImportCopy.entryNoModel)
            return false
        }
        return stagedImport.stage(
            url: url, securityScoped: securityScoped, picks: seededImportPicks()
        )
    }

    /// Posts one transient entry-refusal card for a refused staging.
    private func postEntryRefusal(_ notice: FileImportCopy.Notice) {
        toasts.post(
            key: ToastKey.fileImportEntryRefused, style: .yellowAuto,
            title: notice.title, body: notice.body
        )
    }

    /// Replaces the staged file; the owner applies its legality and probe rules.
    func swapStagedFile(url: URL, securityScoped: Bool) {
        stagedImport.swap(url: url, securityScoped: securityScoped)
    }

    /// The staging seed picks: the Settings model when it is on disk,
    /// else the preference order Balanced, Lite, Full; the persisted
    /// session engine resolves to the live session provider (Apple fast
    /// when that provider is Apple), and an explicit persisted engine
    /// seeds itself.
    func seededImportPicks() -> FileImportPicks {
        let selected = asrModelSettings.selected
        let preference: [ASRModelChoice] = [.haas, .lite, .full]
        let modelChoice = modelAvailability[selected] != nil
            ? selected
            : (preference.first { candidate in modelAvailability[candidate] != nil } ?? selected)
        let persisted = translationSettings.retranslateEngine
        return FileImportPicks(
            modelChoice: modelChoice,
            translateAfter: true,
            targetLang: translationSettings.targetLanguage.code,
            provider: persisted == .session
                ? (RetranslateEngine(provider: translationSettings.selectedProvider) ?? .appleFast)
                : persisted
        )
    }

    /// Applies panel pick edits; the owner freezes them outside a settled
    /// staged panel and while a probe is in flight.
    func updateStagingPicks(_ picks: FileImportPicks) {
        stagedImport.updatePicks(picks)
    }

    /// Panel/X cancel and Escape before the run: the owner abandons staging
    /// from the staged panel, or aborts the press from preflight and the
    /// confirmation dwell. An abandoned staging releases the lock cards and
    /// drains deferred model work here.
    func cancelStaging() {
        if stagedImport.cancelStaging() {
            dismissImportLockCards()
            spawnDeferredModelDrain()
        }
    }

    // MARK: - Press

    /// The owner's Press-readiness answer, folding the environment facts
    /// outside the staged import (target catalog, resolved model, provider
    /// options) into the published control gate, and gated by the owner's
    /// run handoff so it agrees with when a press can be claimed. The
    /// provider note comes from the base answer either way.
    func importPressReadiness(
        for staging: StagedImportState
    ) -> FileImportTranscribeReadiness {
        let plan = retranslate.plan(
            surface: .archive,
            target: TargetLanguage(code: staging.picks.targetLang),
            selection: staging.picks.provider
        )
        let base = staging.transcribeReadiness(
            catalogLoaded: appleTranslationAvailability.isLoaded,
            providerOptions: plan.options,
            resolvedModelURL: resolvedModelURL(for: staging.picks.modelChoice)
        )
        guard stagedImport.acceptsPress, !hasActiveModelUpdate, !isRuntimeQuarantined else {
            return FileImportTranscribeReadiness(
                canPress: false,
                providerUnavailableNote: base.providerUnavailableNote
            )
        }
        return base
    }

    /// The Transcribe press: claims the attempt through the owner, runs
    /// its side-effect-free preflight (fresh stat, re-probe, model resolve),
    /// then either gates on the phase-2 confirmation or proceeds into the run.
    func pressTranscribe() async {
        guard !hasActiveModelUpdate, !isRuntimeQuarantined, let attempt = stagedImport.claimPress(
            settingsTarget: translationSettings.targetLanguage.code,
            archiveDegraded: archive.isDegraded
        ) else { return }
        let seams = fileImportSeams ?? productionImportSeams()
        let preparation = await stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        switch preparation {
        case .aborted, .refused:
            break
        case let .ready(prepared):
            guard stagedImport.isCurrentPress(attempt) else { return }
            if let notice = importModelGateNotice {
                stagedImport.abortPress(notice: notice)
                return
            }
            if archiveTranslationJob.isBusy {
                stagedImport.awaitConfirmation(
                    attempt: attempt, prepared: prepared, seams: seams
                )
                return
            }
            proceedImport(prepared, seams: seams, attempt: attempt)
        }
    }

    /// Runs the press-time surface resets (mirroring a live begin's
    /// clears, without any pane takeover) and hands the press to the owner
    /// to start its run job.
    private func proceedImport(
        _ prepared: PreparedPress, seams: FileImportJobSeams, attempt: Int
    ) {
        if let notice = importModelGateNotice {
            stagedImport.abortPress(notice: notice)
            return
        }
        tapLookup.clear()
        hideOverlays()
        toasts.dismiss(key: ToastKey.sessionFailed)
        toasts.dismiss(key: ToastKey.dictionaryFailed)
        retranslate.sessionWillBegin()
        translationQueue.resetForNewSession()
        sessionStartedAt = nil
        sessionEndedAt = nil
        captureLostAt = nil
        stagedImport.proceed(attempt: attempt, prepared: prepared, seams: seams)
    }

    /// The confirmation's confirm answer: revalidates the file identity
    /// against preflight before anything is cancelled — a mismatch returns
    /// to the staged panel with the running translation untouched. Only then
    /// is the running bulk job cancelled and the press proceeded.
    func confirmImportPhase2Cancellation() async {
        guard let pending = stagedImport.takeConfirmation() else { return }
        if let notice = importModelGateNotice {
            stagedImport.abortPress(notice: notice)
            return
        }
        let current = pending.seams.statFn(pending.url)
        guard current == pending.prepared.stat else {
            stagedImport.refuseConfirmation(
                attempt: pending.attempt, notice: FileImportCopy.fileUnavailable
            )
            return
        }
        cancelArchiveTranslation()
        proceedImport(pending.prepared, seams: pending.seams, attempt: pending.attempt)
    }

    /// Why a model-level gate refuses an import press right now, or nil when
    /// neither an update in flight nor a quarantined runtime blocks it.
    private var importModelGateNotice: FileImportCopy.Notice? {
        if isRuntimeQuarantined { return FileImportCopy.entryRuntimeQuarantined }
        if hasActiveModelUpdate { return FileImportCopy.entryModelUpdating }
        return nil
    }

    /// The confirmation's decline answer: the press snapshot is discarded
    /// and the file stays staged; the running translation keeps running.
    func declineImportPhase2Cancellation() {
        stagedImport.declineConfirmation()
    }

    // MARK: - Run controls

    /// The rail Cancel (and Esc outside the prompt): the owner latches the
    /// producer token and acknowledges the stop immediately in every active
    /// run state.
    func cancelImportRun() {
        stagedImport.cancelRun()
    }

    /// The keep/discard prompt's answer. Keep finalizes the landed
    /// sentences interrupted; discard deletes the partial record.
    func respondImportPrompt(keep: Bool) {
        guard stagedImport.takePromptRequest() != nil else { return }
        stagedImport.resolvePrompt(keep: keep)
    }

    // MARK: - Deferred model work

    /// The lock-release drain, always spawned after the terminal stretch
    /// and never awaited inside it: one fresh availability pass re-runs
    /// the tail a locked refresh deferred. If the lock re-engaged during
    /// that pass, the refresh re-defers (`pendingModelRefresh` is set
    /// again) and the guard below stops the warm-up re-arm — the next
    /// release drains again. With nothing pending, the release still
    /// re-arms the warm-up a cross-model import checkout displaced —
    /// unless the lock or a live-or-stopping phase still owns the engine,
    /// in which case the guard skips the re-arm.
    func drainDeferredModelRefresh() async {
        if pendingModelRefresh {
            pendingModelRefresh = false
            await refreshModelAvailability()
        }
        guard !importLockActive,
              !SessionPhaseMachine.isLiveOrStopping(phase),
              !hasActiveModelUpdate,
              !isRuntimeQuarantined
        else { return }
        sessionController.scheduleWarmUpIfNeeded(modelURL: modelURL)
    }

    private func productionImportSeams() -> FileImportJobSeams {
        let projection = archiveProjection
        let archive = archive
        return FileImportJobSeams(
            probeFn: { url, scoped in
                await FileProbe.probe(url: url, securityScoped: scoped)
            },
            makeDecoder: { result, route, url in
                try await FileAudioDecoder(url: url, probe: result, route: route)
            },
            checkoutFn: { [weak self] modelURL, shouldContinue in
                guard let self else { throw CancellationError() }
                let controller = sessionController
                let loan = try await controller.checkoutWarmEngine(
                    modelURL: modelURL, shouldContinue: shouldContinue
                )
                return CheckedOutImportEngine(engine: loan.engine) {
                    await MainActor.run {
                        controller.releaseImportLease(loan.lease)
                    }
                }
            },
            resolveModel: { [weak self] choice in
                self?.resolvedModel(for: choice)
            },
            store: archive,
            appendFn: { sentences, sessionID, metadata in
                archive.appendBatch(
                    sentences: sentences, sessionID: sessionID, metadata: metadata
                )
            },
            statFn: FileImportFileStat.capture,
            isStoreDegraded: { archive.isDegraded },
            finalizeCompleteFn: { sessionID, durationMS in
                projection.finalize(session: sessionID, durationMS: durationMS, saved: false)
            },
            finalizeInterruptedFn: { sessionID in
                projection.finalizeInterrupted(session: sessionID)
            },
            deleteFn: { sessionID in
                projection.delete(id: sessionID)
            }
        )
    }
}
