import Foundation

/// The press's in-flight claim: its identity, the picks and settings target
/// frozen at the press, and the seams its preflight uses.
struct ActivePress {
    let id: Int
    let picks: FileImportPicks
    let settingsTarget: String
    var seams: FileImportJobSeams?
}

/// The prepared press retained while the phase-2 confirmation dwell waits.
struct PendingImportConfirmation {
    let attempt: Int
    let prepared: PreparedPress
    let seams: FileImportJobSeams
    let url: URL
}

/// The press surface of `StagedImport`: the legal press claim, the
/// side-effect-free preflight, the confirmation dwell, the run start, and
/// the run-owned facts the job reports back.
extension StagedImport {

    // MARK: - Press claim

    /// Claims the Transcribe press: legal only on a settled staged panel
    /// with a ready probe, no probe in flight, and no active job. Clears an
    /// earlier swap rejection; a degraded archive refuses in place with its
    /// notice. Returns the attempt identity, nil when the press is refused.
    func claimPress(settingsTarget: String, archiveDegraded: Bool) -> Int? {
        guard var current = state, current.canBeginPress, activeJob == nil else { return nil }
        current.swapRejection = nil
        guard !archiveDegraded else {
            current.noticeTitle = FileImportCopy.archiveUnavailable.title
            current.noticeBody = FileImportCopy.archiveUnavailable.body
            state = current
            return nil
        }
        current.control = .preflight
        current.progress = FileImportProgress(
            jobState: .preflight, processedMS: 0, totalMS: current.durationMS ?? 0,
            sentencesSaved: nil, etaSeconds: nil, isIndeterminate: true, elapsedSeconds: 0
        )
        current.noticeTitle = nil
        current.noticeBody = nil
        state = current
        pressGeneration &+= 1
        press = ActivePress(
            id: pressGeneration, picks: current.picks, settingsTarget: settingsTarget
        )
        return pressGeneration
    }

    /// Whether `attempt` still owns the press: not cancelled, not superseded,
    /// and no run job attached yet.
    func isCurrentPress(_ attempt: Int) -> Bool {
        press?.id == attempt && activeJob == nil
    }

    // MARK: - Preflight

    /// The side-effect-free preflight of the claimed press: store check, file
    /// identity, fresh re-probe, and model resolve. A refusal returns the
    /// panel to staged with its own facts; a cancel (or a result arriving
    /// after one) returns `.aborted` without touching the current state.
    func preparePress(
        attempt: Int, seams: FileImportJobSeams, pressedAt: Date
    ) async -> PressPreparation {
        guard let current = press, current.id == attempt, let sessionURL = url,
              let staging = state, staging.control == .preflight
        else { return .aborted }
        press?.seams = seams
        guard !seams.isStoreDegraded() else {
            restoreAfterRefusal(attempt: attempt, notice: FileImportCopy.archiveUnavailable)
            return .refused
        }
        guard let stat = seams.statFn(sessionURL) else {
            restoreAfterProbeFailure(attempt: attempt, failure: .unreadable)
            return .refused
        }
        guard isCurrentPress(attempt) else { return .aborted }
        let outcome = await seams.probeFn(sessionURL, securityScoped)
        guard isCurrentPress(attempt), var latest = state, latest.control == .preflight else {
            return .aborted
        }
        switch outcome {
        case let .failed(failure):
            if failure == .cancelled {
                abortPress()
                return .aborted
            }
            restoreAfterProbeFailure(attempt: attempt, failure: failure)
            return .refused
        case let .ready(result, route):
            guard let resolved = seams.resolveModel(current.picks.modelChoice) else {
                restoreAfterRefusal(attempt: attempt, notice: FileImportCopy.modelLoadFailed)
                return .refused
            }
            latest.probeOutcome = .ready(result, route: route)
            latest.trackReadout = result.trackReadout
            latest.formatReadout = result.formatReadout
            latest.durationMS = result.durationMS
            latest.fileSizeBytes = result.fileSizeBytes
            state = latest
            return .ready(PreparedPress(
                picks: current.picks,
                storedTarget: current.picks.translateAfter
                    ? current.picks.targetLang : current.settingsTarget,
                probe: result, route: route, modelURL: resolved.url,
                modelID: resolved.artifact.modelID,
                stat: stat, pressedAt: pressedAt
            ))
        }
    }

    private func restoreAfterRefusal(attempt: Int, notice: FileImportCopy.Notice) {
        guard isCurrentPress(attempt), var current = state else { return }
        current.control = .staging
        current.progress = nil
        current.failureReason = nil
        current.swapRejection = nil
        current.noticeTitle = notice.title
        current.noticeBody = notice.body
        state = current
        press = nil
    }

    private func restoreAfterProbeFailure(attempt: Int, failure: FileProbeFailure) {
        guard isCurrentPress(attempt), var current = state else { return }
        current.control = .staging
        current.progress = nil
        current.probeOutcome = .failed(failure)
        current.failureReason = failure
        current.swapRejection = nil
        current.trackReadout = nil
        current.formatReadout = nil
        current.durationMS = nil
        current.fileSizeBytes = nil
        current.noticeTitle = nil
        current.noticeBody = nil
        state = current
        press = nil
    }

    // MARK: - Phase-2 confirmation dwell

    /// Retains the prepared press behind the phase-2 confirmation dwell: the
    /// shell reads staged again, edits/swaps/presses freeze, and only confirm
    /// or decline leaves the dwell.
    func awaitConfirmation(
        attempt: Int, prepared: PreparedPress, seams: FileImportJobSeams
    ) {
        guard isCurrentPress(attempt), let sessionURL = url, var current = state else { return }
        current.control = .awaitingConfirmation
        current.progress = nil
        current.noticeTitle = nil
        current.noticeBody = nil
        current.swapRejection = nil
        state = current
        pendingConfirmation = PendingImportConfirmation(
            attempt: attempt, prepared: prepared, seams: seams, url: sessionURL
        )
    }

    /// Declines the confirmation: the press snapshot is discarded and the
    /// file stays staged, unchanged.
    func declineConfirmation() {
        guard pendingConfirmation != nil else { return }
        pendingConfirmation = nil
        press = nil
        guard var current = state else { return }
        current.control = .staging
        current.progress = nil
        state = current
    }

    /// Takes the dwell's retained press for the user's confirm decision,
    /// ending the dwell. The caller validates the file identity, then either
    /// refuses or proceeds.
    func takeConfirmation() -> PendingImportConfirmation? {
        guard let pending = pendingConfirmation else { return nil }
        pendingConfirmation = nil
        return pending
    }

    /// The confirm decision refused because the file identity changed: the
    /// staged panel returns with the unavailable notice, nothing checked out
    /// or cancelled.
    func refuseConfirmation(attempt: Int, notice: FileImportCopy.Notice) {
        guard press?.id == attempt, pendingConfirmation == nil, var current = state else { return }
        current.control = .staging
        current.progress = nil
        current.failureReason = nil
        current.swapRejection = nil
        current.noticeTitle = notice.title
        current.noticeBody = notice.body
        state = current
        press = nil
    }

    /// Quit-time abort of an in-flight press that has no run job yet: drops
    /// the press identity so a late preflight result cannot start a run, and
    /// returns the panel to staged without publishing a failure.
    func abortPressForQuit() {
        guard let current = state,
              current.control == .preflight || current.control == .awaitingConfirmation
        else { return }
        press = nil
        pendingConfirmation = nil
        guard var updated = state else { return }
        updated.control = .staging
        updated.progress = nil
        state = updated
    }

    /// Aborts a press that a model-level gate refused after it was claimed
    /// (update started or runtime quarantined during preflight or the
    /// confirmation dwell): the panel returns to staged with the refusal
    /// notice, and the press identity and pending confirmation are dropped.
    func abortPress(notice: FileImportCopy.Notice) {
        guard let current = state,
              current.control == .preflight || current.control == .awaitingConfirmation
        else { return }
        press = nil
        pendingConfirmation = nil
        var updated = current
        updated.control = .staging
        updated.progress = nil
        updated.failureReason = nil
        updated.swapRejection = nil
        updated.noticeTitle = notice.title
        updated.noticeBody = notice.body
        state = updated
    }

    // MARK: - Run start

    /// Starts the run for a prepared press: builds the job, makes it the
    /// active run of this owner and moves the shell into its first phase.
    /// Returns the job, or nil if the press attempt is no longer current.
    @discardableResult
    func proceed(
        attempt: Int, prepared: PreparedPress, seams: FileImportJobSeams
    ) -> FileImportJob? {
        guard let current = press, current.id == attempt, activeJob == nil,
              let sessionURL = url, let staging = state,
              staging.control == .preflight || staging.control == .awaitingConfirmation
        else { return nil }
        let job = FileImportJob(
            url: sessionURL, securityScoped: securityScoped, seams: seams
        )
        job.onRunReport = { [weak self, weak job] report in
            guard let self, let job else { return }
            apply(report, from: job)
        }
        job.onPromptRequest = { [weak self, weak job] count in
            guard let self, let job, activeJob === job else { return }
            pendingPromptCount = count
        }
        job.onTerminal = { [weak self, weak job] outcome in
            guard let self, let job, activeJob === job else { return }
            onTerminal?(outcome)
        }
        activeJob = job
        press = nil
        pendingConfirmation = nil
        pendingPromptCount = nil
        job.proceedAfterPreflight(prepared)
        return job
    }

    // MARK: - Run-owned facts

    /// Applies one run-owned fact from the active job. Facts from any other
    /// (abandoned or ended) job are dropped, so a late producer publication
    /// can never clobber newer staged state.
    func apply(_ report: FileImportRunReport, from job: FileImportJob) {
        guard activeJob === job, var current = state else { return }
        switch report {
        case let .progress(progress):
            guard let control = StagedImportControl(runState: progress.state) else { return }
            current.control = control
            current.progress = makeProgress(progress, durationMS: current.durationMS)
            state = current
        case let .prompting(savedCount, notice, elapsed):
            current.control = .prompting
            current.progress = FileImportProgress(
                jobState: .prompting,
                processedMS: current.progress?.processedMS ?? 0,
                totalMS: current.durationMS ?? 0,
                sentencesSaved: savedCount,
                etaSeconds: nil,
                isIndeterminate: false,
                elapsedSeconds: elapsed
            )
            current.noticeTitle = notice?.title
            current.noticeBody = notice?.body
            state = current
        case let .restage(notice):
            current.control = .staging
            current.progress = nil
            current.failureReason = nil
            current.swapRejection = nil
            current.noticeTitle = notice.title
            current.noticeBody = notice.body
            state = current
        }
    }

    private func makeProgress(
        _ progress: FileImportRunProgress, durationMS: Int?
    ) -> FileImportProgress {
        let total = durationMS ?? 0
        return FileImportProgress(
            jobState: progress.state,
            processedMS: min(max(progress.processedMS, 0), total),
            totalMS: total,
            sentencesSaved: progress.saved,
            etaSeconds: progress.eta,
            isIndeterminate: progress.indeterminate,
            elapsedSeconds: progress.elapsedSeconds
        )
    }

    // MARK: - Run controls and endings

    /// The rail Cancel/Escape during a run: latches the producer token and
    /// acknowledges the stop immediately in every cancelable run state.
    func cancelRun() {
        guard let current = state else { return }
        switch current.control {
        case .checkingOut, .preparing, .transcribing, .cancelling:
            activeJob?.latchCancel()
            var updated = current
            updated.control = .cancelling
            if var progress = updated.progress {
                progress.jobState = .cancelling
                updated.progress = progress
            } else {
                updated.progress = FileImportProgress(
                    jobState: .cancelling, processedMS: 0, totalMS: current.durationMS ?? 0,
                    sentencesSaved: current.progress?.sentencesSaved, etaSeconds: nil,
                    isIndeterminate: true, elapsedSeconds: 0
                )
            }
            state = updated
        default:
            break
        }
    }

    /// Consumes the pending keep/discard prompt request, returning its
    /// persisted count; nil when no prompt is requested.
    func takePromptRequest() -> Int? {
        guard let count = pendingPromptCount else { return nil }
        pendingPromptCount = nil
        return count
    }

    func clearPromptRequest() {
        pendingPromptCount = nil
    }

    /// Forwards the prompt answer to the active job.
    func resolvePrompt(keep: Bool) {
        activeJob?.resolvePrompt(keep: keep)
    }

    /// The run restaged: the staged session stays under the lock and only
    /// the finished job is detached.
    func detachRun(_ job: FileImportJob) {
        guard activeJob === job else { return }
        activeJob = nil
        pendingPromptCount = nil
    }

    /// Ends the staged session at a terminal outcome (or an abandon): the
    /// file grant releases and the panel, pending press and active job clear.
    func endSession(_ job: FileImportJob? = nil) {
        if let job, activeJob !== job { return }
        releaseSessionStorage()
    }
}
