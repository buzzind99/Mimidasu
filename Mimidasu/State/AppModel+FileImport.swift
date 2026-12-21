import Foundation

// The file-import surface of `AppModel`: staging, the Transcribe press,
// the phase-2 confirmation gate, prompt answers, and the deferred model
// refresh drain. The run itself lives in `FileImportJob`; the terminal
// stretch (lock release, auto-open, kick) lives in the terminal surface.

extension AppModel {
    /// The import lock: held from staging appearance through every
    /// running and prompting state until a terminal outcome releases it.
    /// Folded into Start, archive-open, model selection/delete/adopt, and
    /// the archive-translation kick gates.
    var importLockActive: Bool {
        importStaging != nil
    }

    // MARK: - Staging

    /// Stages one chosen file: seeds the picks, holds security-scoped
    /// access, and starts the eager probe. Refused while an import is
    /// already staged (replacement goes through `swapStagedFile`) or
    /// while a live session owns the pane phases. Returns whether
    /// staging engaged; every refusal returns false.
    @discardableResult
    func stageImportedFile(url: URL, securityScoped: Bool) -> Bool {
        // A pending disclosure sheet is modal: refuse silently behind it.
        guard translationSession.providerAwaitingDisclosure == nil, importStaging == nil else {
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
        importStagedURL = url
        importStagedScoped = securityScoped
        importAccess = ScopedFileAccess(url: url, securityScoped: securityScoped)
        importStaging = FileImportStaging(
            probeOutcome: nil,
            isProbing: true,
            picks: seededImportPicks(),
            jobState: .staged,
            progress: nil,
            noticeTitle: nil,
            noticeBody: nil,
            phase2Running: archiveTranslationJob.isBusy,
            failureReason: nil,
            fileName: url.lastPathComponent,
            trackReadout: nil,
            formatReadout: nil,
            durationMS: nil,
            fileSizeBytes: nil,
            swapRejection: nil
        )
        importProbeGeneration += 1
        runStagingProbe(
            url: url, securityScoped: securityScoped,
            generation: importProbeGeneration, isSwap: false
        )
        return true
    }

    /// Posts one transient entry-refusal card for a refused staging.
    private func postEntryRefusal(_ notice: FileImportCopy.Notice) {
        toasts.post(
            key: ToastKey.fileImportEntryRefused, style: .yellowAuto,
            title: notice.title, body: notice.body
        )
    }

    /// Replaces the staged file while still staged; picks carry over. An
    /// invalid swap keeps the prior staging untouched and records the
    /// rejection inline; the prior file's access stays held until the
    /// replacement probes ready. Frozen while a phase-2 confirmation
    /// retains its press snapshot.
    func swapStagedFile(url: URL, securityScoped: Bool) {
        guard let staging = importStaging, staging.jobState == .staged,
              !pendingImportPhase2Confirmation,
              staging.probeOutcome != nil || !staging.isProbing
        else { return }
        importProbeGeneration += 1
        importStaging?.isProbing = true
        importStaging?.swapRejection = nil
        runStagingProbe(
            url: url, securityScoped: securityScoped,
            generation: importProbeGeneration, isSwap: true
        )
    }

    private func runStagingProbe(
        url: URL, securityScoped: Bool, generation: Int, isSwap: Bool
    ) {
        Task { @MainActor [weak self] in
            let outcome = await FileProbe.probe(url: url, securityScoped: securityScoped)
            guard let self, generation == importProbeGeneration else { return }
            applyStagingProbeOutcome(outcome, url: url, securityScoped: securityScoped, isSwap: isSwap)
        }
    }

    func applyStagingProbeOutcome(
        _ outcome: FileProbeOutcome, url: URL, securityScoped: Bool, isSwap: Bool
    ) {
        guard var staging = importStaging else { return }
        staging.isProbing = false
        staging.phase2Running = archiveTranslationJob.isBusy
        switch outcome {
        case let .ready(result, _):
            staging.probeOutcome = outcome
            staging.failureReason = nil
            staging.swapRejection = nil
            staging.noticeTitle = nil
            staging.noticeBody = nil
            staging.fileName = result.url.lastPathComponent
            staging.trackReadout = result.trackReadout
            staging.formatReadout = result.formatReadout
            staging.durationMS = result.durationMS
            staging.fileSizeBytes = result.fileSizeBytes
            importStaging = staging
            adoptProbedFile(url: url, securityScoped: securityScoped)
        case let .failed(failure):
            if failure == .cancelled {
                // A cancelled probe publishes no failure: the prior
                // staging stands with probing cleared. With no prior probe
                // outcome to stand on, surface the unreadable refusal so the
                // panel leaves its empty probing state.
                if !isSwap, staging.probeOutcome == nil {
                    staging.probeOutcome = .failed(.unreadable)
                    staging.failureReason = .unreadable
                    staging.swapRejection = nil
                    staging.trackReadout = nil
                    staging.formatReadout = nil
                    staging.durationMS = nil
                    staging.fileSizeBytes = nil
                }
                importStaging = staging
                return
            }
            if isSwap {
                staging.swapRejection = failure
            } else {
                staging.probeOutcome = outcome
                staging.failureReason = failure
                staging.trackReadout = nil
                staging.formatReadout = nil
                staging.durationMS = nil
                staging.fileSizeBytes = nil
            }
            importStaging = staging
        }
    }

    /// Moves staging ownership to a newly probed-ready file: the prior
    /// grant releases and the new file's grant is held from here on.
    private func adoptProbedFile(url: URL, securityScoped: Bool) {
        importAccess?.stop()
        importAccess = ScopedFileAccess(url: url, securityScoped: securityScoped)
        importStagedURL = url
        importStagedScoped = securityScoped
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

    /// Applies panel pick edits. Frozen outside the staged state (and
    /// while a probe is in flight, and while a phase-2 confirmation
    /// retains its press snapshot): a pick change mid-press would race
    /// the press snapshot.
    func updateStagingPicks(_ picks: FileImportPicks) {
        guard let staging = importStaging,
              staging.jobState == .staged, !staging.isProbing,
              !pendingImportPhase2Confirmation
        else { return }
        importStaging?.picks = picks
    }

    /// Panel/X cancel: pre-press it abandons staging to the empty pane;
    /// during preflight it aborts the press back to staged with the press
    /// snapshot discarded (a running bulk translation is untouched).
    func cancelStaging() {
        guard let staging = importStaging else { return }
        switch staging.jobState {
        case .staged:
            abandonStaging()
        case .preflight:
            fileImportJob?.abortPress()
            importStaging?.jobState = .staged
            importStaging?.progress = nil
        default:
            break
        }
    }

    private func abandonStaging() {
        importProbeGeneration += 1
        pendingImportPhase2Confirmation = false
        pendingImportPress = nil
        fileImportJob?.latchCancel()
        fileImportJob?.abortPress()
        fileImportJob = nil
        pendingImportDiscardPromptCount = nil
        importStaging = nil
        importAccess?.stop()
        importAccess = nil
        importStagedURL = nil
        dismissImportLockCards()
        spawnDeferredModelDrain()
    }

    // MARK: - Press

    /// The Transcribe press: refuses while probing or failed, snapshots
    /// the picks, runs the side-effect-free preflight, then either gates
    /// on the phase-2 confirmation or proceeds into the run.
    func pressTranscribe() async {
        guard let staging = importStaging,
              staging.jobState == .staged, !staging.isProbing,
              !pendingImportPhase2Confirmation, fileImportJob == nil,
              case .ready = staging.probeOutcome
        else { return }
        // A rejection from an earlier swap belongs to the staging panel's
        // last interaction, never to this press's refusal or restage.
        importStaging?.swapRejection = nil
        guard !archive.isDegraded else {
            importStaging?.noticeTitle = FileImportCopy.archiveUnavailable.title
            importStaging?.noticeBody = FileImportCopy.archiveUnavailable.body
            return
        }
        let picks = staging.picks
        let settingsTarget = translationSettings.targetLanguage.code
        let pressedAt = Date()
        let job = makeFileImportJob()
        fileImportJob = job
        let preparation = await job.preparePress(
            picks: picks, settingsTarget: settingsTarget, pressedAt: pressedAt
        )
        switch preparation {
        case .aborted, .refused:
            if fileImportJob === job {
                fileImportJob = nil
            }
        case let .ready(prepared):
            guard fileImportJob === job else { return }
            if archiveTranslationJob.isBusy {
                pendingImportPress = prepared
                pendingImportPhase2Confirmation = true
                job.showRestageForConfirmationGate()
                return
            }
            proceedImport(prepared)
        }
    }

    /// Runs the press-time surface resets (mirroring a live begin's
    /// clears, without any pane takeover) and starts the producer.
    private func proceedImport(_ prepared: PreparedPress) {
        tapLookup.clear()
        hideOverlays()
        toasts.dismiss(key: ToastKey.sessionFailed)
        toasts.dismiss(key: ToastKey.dictionaryFailed)
        retranslate.sessionWillBegin()
        translationQueue.resetForNewSession()
        sessionStartedAt = nil
        sessionEndedAt = nil
        captureLostAt = nil
        fileImportJob?.proceedAfterPreflight(prepared)
    }

    /// The confirmation's confirm answer: revalidates the file identity
    /// against preflight before anything is cancelled — a mismatch aborts
    /// to the staged panel with the running translation untouched. Only
    /// then is the running bulk job cancelled and the press proceeded.
    func confirmImportPhase2Cancellation() async {
        guard pendingImportPhase2Confirmation,
              let prepared = pendingImportPress,
              let job = fileImportJob, let url = importStagedURL
        else { return }
        let current = job.seams.statFn(url)
        pendingImportPhase2Confirmation = false
        pendingImportPress = nil
        guard current == prepared.stat else {
            job.showRestage(notice: FileImportCopy.fileUnavailable)
            fileImportJob = nil
            return
        }
        cancelArchiveTranslation()
        proceedImport(prepared)
    }

    /// The confirmation's decline answer: the press snapshot is discarded
    /// and the file stays staged; the running translation keeps running.
    func declineImportPhase2Cancellation() {
        pendingImportPhase2Confirmation = false
        pendingImportPress = nil
        fileImportJob = nil
    }

    // MARK: - Run controls

    /// The rail Cancel (and Esc outside the prompt): latches the producer
    /// token and acknowledges the stop immediately in every active state so
    /// a pre-start cancel shows its pending restage and a transcribing stop
    /// moves to cancelling. The prompt state itself is Esc=Keep, handled by
    /// `respondImportPrompt`.
    func cancelImportRun() {
        guard let staging = importStaging else { return }
        switch staging.jobState {
        case .checkingOut, .preparing, .transcribing, .cancelling:
            fileImportJob?.latchCancel()
            var current = staging
            current.jobState = .cancelling
            if var progress = current.progress {
                progress.jobState = .cancelling
                current.progress = progress
            } else {
                current.progress = FileImportProgress(
                    jobState: .cancelling,
                    processedMS: 0,
                    totalMS: staging.durationMS ?? 0,
                    sentencesSaved: staging.progress?.sentencesSaved,
                    etaSeconds: nil,
                    isIndeterminate: true,
                    elapsedSeconds: 0
                )
            }
            importStaging = current
        default:
            break
        }
    }

    /// The keep/discard prompt's answer. Keep finalizes the landed
    /// sentences interrupted; discard deletes the partial record.
    func respondImportPrompt(keep: Bool) {
        guard pendingImportDiscardPromptCount != nil else { return }
        pendingImportDiscardPromptCount = nil
        fileImportJob?.resolvePrompt(keep: keep)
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
              !SessionPhaseMachine.isLiveOrStopping(phase)
        else { return }
        sessionController.scheduleWarmUpIfNeeded(modelURL: modelURL)
    }

    // MARK: - Job factory

    /// Builds the press's job with its seams (the injected test seams when
    /// set, else production) and wires the staging/terminal callbacks.
    private func makeFileImportJob() -> FileImportJob {
        guard let staging = importStaging, let url = importStagedURL else {
            preconditionFailure("Transcribe press without a staged file")
        }
        let seams = fileImportSeams ?? productionImportSeams()
        let job = FileImportJob(
            url: url, securityScoped: importStagedScoped,
            staging: staging, seams: seams
        )
        job.onStagingChange = { [weak self, weak job] snapshot in
            guard let self, let job, fileImportJob === job else { return }
            importStaging = snapshot
        }
        job.onPromptRequest = { [weak self, weak job] count in
            guard let self, let job, fileImportJob === job else { return }
            pendingImportDiscardPromptCount = count
        }
        job.onTerminal = { [weak self, weak job] outcome in
            guard let self, let job, fileImportJob === job else { return }
            handleImportTerminal(outcome)
        }
        return job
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
                return try await sessionController.checkoutWarmEngine(
                    modelURL: modelURL, shouldContinue: shouldContinue
                )
            },
            resolveModel: modelResolve,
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
