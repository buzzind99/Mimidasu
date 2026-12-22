import Foundation
import Observation

/// The one in-process owner of a staged file import: the staged session
/// (security-scoped file access, eager and replacement probes, picks,
/// notices), the authoritative control phase and its capability answers.
/// `AppModel`, the views and the HUD read the single published `state`;
/// `FileImportJob` contributes run-owned facts only (progress, prompt,
/// restage), so a late publication from an abandoned press can never
/// overwrite newer picks or a replaced file.
@Observable
@MainActor
final class StagedImport {
    /// The single published state every surface renders. Nil when no import
    /// holds the pane. Written only by the owner's own transitions.
    var state: StagedImportState?

    /// The persisted sentence count whose keep/discard prompt awaits an
    /// answer; nil otherwise. Written only by the owner's own transitions.
    var pendingPromptCount: Int?

    /// The staged file's URL and scope flag, retained across re-stage exits
    /// so a retry press re-probes the same file.
    @ObservationIgnored private(set) var url: URL?
    @ObservationIgnored private(set) var securityScoped = false
    /// The security-scoped grant for the staged file, held from staging
    /// until a terminal state (or an abandon) releases it.
    @ObservationIgnored private(set) var access: ScopedFileAccess?

    /// Bumped by every staging probe; a probe publishes only while its
    /// generation is current, so the last file chosen wins over the last
    /// probe to finish.
    @ObservationIgnored private var probeGeneration = 0
    /// Bumped by every press claim; the press attempt id is also the fence
    /// that drops a late preflight result after a cancel or newer press.
    @ObservationIgnored var pressGeneration = 0

    /// The live job of the current run, from its start until its terminal.
    /// Written only by the owner's own transitions. Observable so the
    /// published press readiness follows the run handoff when the job
    /// attaches or detaches.
    var activeJob: FileImportJob?
    /// The current press attempt: its identity fences preflight results and
    /// the run start against a cancel or a newer press.
    @ObservationIgnored var press: ActivePress?
    /// The prepared press retained while the phase-2 confirmation dwell waits.
    @ObservationIgnored var pendingConfirmation: PendingImportConfirmation?

    /// Called when the active job reaches a terminal outcome (after the
    /// run-owned fact reported before it landed on the owner).
    var onTerminal: (@MainActor (FileImportTerminal) -> Void)?

    /// The probe the staging and swap transitions run. Injectable so tests
    /// can gate and script it; the default is the production probe.
    @ObservationIgnored var probeFn: @Sendable (URL, Bool) async -> FileProbeOutcome = { url, scoped in
        await FileProbe.probe(url: url, securityScoped: scoped)
    }

    /// Whether another transcript's bulk translation currently holds the
    /// slot; wired by the app model to the bulk job.
    @ObservationIgnored var isBulkRunBusy: () -> Bool = { false }

    // MARK: - Published reads

    var isActive: Bool {
        state != nil
    }

    var isAwaitingConfirmation: Bool {
        guard state?.control == .awaitingConfirmation else { return false }
        return pendingConfirmation != nil
    }

    var pendingPress: PreparedPress? {
        pendingConfirmation?.prepared
    }

    /// The seams of the in-flight press, retained through preflight and the
    /// confirmation dwell until the run starts from them.
    var activePressSeams: FileImportJobSeams? {
        press?.seams
    }

    /// Whether the owner can accept a new Transcribe press: no run job is
    /// attached. Reads the tracked `activeJob`, so an observer of this
    /// answer re-evaluates when the run attaches or detaches.
    var acceptsPress: Bool {
        activeJob == nil
    }

    // MARK: - Staging

    /// Stages one chosen file: holds its security-scoped access, seeds the
    /// picks and starts the eager probe. Refused while staging is already
    /// active (replacement goes through `swap`).
    @discardableResult
    func stage(url: URL, securityScoped: Bool, picks: FileImportPicks) -> Bool {
        guard state == nil else { return false }
        self.url = url
        self.securityScoped = securityScoped
        access = ScopedFileAccess(url: url, securityScoped: securityScoped)
        state = StagedImportState(
            probeOutcome: nil,
            isProbing: true,
            picks: picks,
            control: .staging,
            progress: nil,
            noticeTitle: nil,
            noticeBody: nil,
            phase2Running: isBulkRunBusy(),
            failureReason: nil,
            fileName: url.lastPathComponent,
            trackReadout: nil,
            formatReadout: nil,
            durationMS: nil,
            fileSizeBytes: nil,
            swapRejection: nil
        )
        probeGeneration &+= 1
        runProbe(
            url: url, securityScoped: securityScoped,
            generation: probeGeneration, isSwap: false
        )
        return true
    }

    /// Replaces the staged file while staged; picks carry over. An invalid
    /// swap keeps the prior staging untouched and records the rejection
    /// inline; the prior file's access stays held until the replacement
    /// probes ready. Refused outside the settled staged panel, including the
    /// confirmation dwell and a preflight press.
    func swap(url: URL, securityScoped: Bool) {
        guard let current = state, current.control == .staging,
              current.probeOutcome != nil || !current.isProbing
        else { return }
        probeGeneration &+= 1
        var updated = current
        updated.isProbing = true
        updated.swapRejection = nil
        state = updated
        runProbe(
            url: url, securityScoped: securityScoped,
            generation: probeGeneration, isSwap: true
        )
    }

    /// Applies panel pick edits. Frozen outside the settled staged panel and
    /// while a probe is in flight: a pick change mid-press would race the
    /// press snapshot.
    func updatePicks(_ picks: FileImportPicks) {
        guard let current = state, current.control == .staging, !current.isProbing else { return }
        var updated = current
        updated.picks = picks
        state = updated
    }

    private func runProbe(
        url: URL, securityScoped: Bool, generation: Int, isSwap: Bool
    ) {
        let probe = probeFn
        Task { @MainActor [weak self] in
            let outcome = await probe(url, securityScoped)
            guard let self, generation == probeGeneration else { return }
            applyProbeOutcome(
                outcome, url: url, securityScoped: securityScoped, isSwap: isSwap
            )
        }
    }

    func applyProbeOutcome(
        _ outcome: FileProbeOutcome, url: URL, securityScoped: Bool, isSwap: Bool
    ) {
        guard var staging = state else { return }
        staging.isProbing = false
        staging.phase2Running = isBulkRunBusy()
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
            state = staging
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
                state = staging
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
            state = staging
        }
    }

    /// Moves staging ownership to a newly probed-ready file: the prior
    /// grant releases and the new file's grant is held from here on.
    private func adoptProbedFile(url: URL, securityScoped: Bool) {
        access?.stop()
        access = ScopedFileAccess(url: url, securityScoped: securityScoped)
        self.url = url
        self.securityScoped = securityScoped
    }

    /// Panel/X cancel: from the settled staged panel it abandons staging to
    /// the empty pane (returns true so the host releases the lock cards and
    /// drains the deferred model work); during preflight or the confirmation
    /// dwell it aborts the press back to staged with the press snapshot
    /// discarded (returns false).
    @discardableResult
    func cancelStaging() -> Bool {
        guard let current = state else { return false }
        switch current.control {
        case .staging:
            abandon()
            return true
        case .preflight, .awaitingConfirmation:
            abortPress()
            return false
        default:
            return false
        }
    }

    private func abandon() {
        probeGeneration &+= 1
        pendingConfirmation = nil
        press = nil
        activeJob?.latchCancel()
        activeJob = nil
        pendingPromptCount = nil
        state = nil
        access?.stop()
        access = nil
        url = nil
        securityScoped = false
    }

    func abortPress() {
        press = nil
        pendingConfirmation = nil
        guard var current = state else { return }
        current.control = .staging
        current.progress = nil
        state = current
    }

    // MARK: - Test seams

    /// Installs one published snapshot directly for tests (and the staged URL
    /// when the snapshot names a probed file).
    func install(state newState: StagedImportState?) {
        guard let newState else {
            probeGeneration &+= 1
            press = nil
            pendingConfirmation = nil
            activeJob = nil
            pendingPromptCount = nil
            access?.stop()
            access = nil
            url = nil
            securityScoped = false
            state = nil
            return
        }
        probeGeneration &+= 1
        pressGeneration &+= 1
        press = nil
        pendingConfirmation = nil
        state = newState
        if url == nil, case let .ready(result, _) = newState.probeOutcome {
            url = result.url
            securityScoped = false
            access = ScopedFileAccess(url: result.url, securityScoped: false)
        }
    }

    /// Releases the staged file's grant and clears every session binding
    /// (used when a run ends or the session is abandoned).
    func releaseSessionStorage() {
        probeGeneration &+= 1
        pressGeneration &+= 1
        press = nil
        pendingConfirmation = nil
        pendingPromptCount = nil
        activeJob = nil
        state = nil
        access?.stop()
        access = nil
        url = nil
        securityScoped = false
    }

    /// Sets the staged URL/builds its access grant for tests that install a
    /// snapshot before naming its file.
    func setStagedURL(_ newURL: URL?) {
        access?.stop()
        access = nil
        url = newURL
        securityScoped = false
        if let newURL {
            access = ScopedFileAccess(url: newURL, securityScoped: false)
        }
    }
}
