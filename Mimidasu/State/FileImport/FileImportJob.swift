import Foundation
import Synchronization

/// Where an import run ended, reported to the owning app model once the
/// producer has drained and classified it. The model performs the terminal
/// stretch (lock release, auto-open, phase-2 kick) from these outcomes.
enum FileImportTerminal: Equatable, Sendable {
    case completed(sessionID: Int64)
    case interruptedKeep(sessionID: Int64)
    case failedWithLanded(sessionID: Int64)
    case discarded
    case finalizeLost
    case restaged
}

/// Why a producer died mid-run. Each kind maps to its own re-staged copy;
/// the split by persisted count happens in the classifier.
enum FileImportCauseKind: Equatable, Sendable {
    case decode
    case spanDecode
    case store
    case backstop

    var notice: FileImportCopy.Notice {
        switch self {
        case .decode:
            FileImportCopy.decodeFailed
        case .spanDecode:
            FileImportCopy.processingFailed
        case .store:
            FileImportCopy.storeFailed
        case .backstop:
            FileImportCopy.backstopExceeded
        }
    }
}

/// The press-time snapshot: everything the run reads is frozen here, so a
/// settings change after the press can never reach into a running import.
struct PreparedPress: Equatable, Sendable {
    var picks: FileImportPicks
    /// The target stored on the record: the staging target when the
    /// translate toggle is on, the press-time settings target when off.
    var storedTarget: String
    var probe: FileProbeResult
    var route: FileRoute
    var modelURL: URL
    var stat: FileImportFileStat
    var pressedAt: Date
}

/// The fresh probe facts a press gathers before the model resolves.
struct PressFacts: Sendable {
    let result: FileProbeResult
    let route: FileRoute
    let picks: FileImportPicks
    let settingsTarget: String
    let stat: FileImportFileStat
    let pressedAt: Date
}

/// The preflight verdict handed back to the press handler.
enum PressPreparation: Equatable, Sendable {
    case ready(PreparedPress)
    case refused
    case aborted
}

/// One progress publication's values, gathered before the staging
/// mutation so the builder never reads staging mid-publish.
struct FileImportProgressDraft: Sendable {
    let state: FileImportJobState
    let processedMS: Int
    let totalMS: Int
    let saved: Int?
    let eta: Int?
    let indeterminate: Bool
}

/// The producer-shared latches: cancellation, quit, preflight abort, and
/// the keep/discard prompt continuation. One box because the producer task
/// reads them off-main while the main actor writes them.
final class FileImportRunFlags: Sendable {
    private let cancelled = Mutex(false)
    private let quitRequested = Mutex(false)
    private let pressAborted = Mutex(false)
    private let promptContinuation = Mutex<CheckedContinuation<Bool, Never>?>(nil)

    func latchCancel() {
        cancelled.withLock { current in current = true }
    }

    var isCancelled: Bool {
        cancelled.withLock { current in current }
    }

    func latchQuit() {
        quitRequested.withLock { current in current = true }
    }

    var isQuitRequested: Bool {
        quitRequested.withLock { current in current }
    }

    func abortPress() {
        pressAborted.withLock { current in current = true }
    }

    var isPressAborted: Bool {
        pressAborted.withLock { current in current }
    }

    func setPromptContinuation(_ continuation: CheckedContinuation<Bool, Never>) {
        promptContinuation.withLock { current in current = continuation }
    }

    func takePromptContinuation() -> CheckedContinuation<Bool, Never>? {
        promptContinuation.withLock { current in
            let taken = current
            current = nil
            return taken
        }
    }
}

/// A take-once resume cell for the quit race: the producer-finished arm
/// and the budget-expiry arm race to resume the waiting continuation;
/// whichever arrives first wins and the loser finds the cell empty. The
/// race is unstructured on purpose — a structured group would wait for
/// both arms at scope exit, and the producer arm cannot be cancelled.
private final class FinishRaceBox: Sendable {
    private let continuation = Mutex<CheckedContinuation<Bool, Never>?>(nil)

    func arm(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation.withLock { current in current = continuation }
    }

    func resume(_ value: Bool) {
        let taken = continuation.withLock { current -> CheckedContinuation<Bool, Never>? in
            let taken = current
            current = nil
            return taken
        }
        taken?.resume(returning: value)
    }
}

/// One file import run: preflight, engine checkout, the streaming decode
/// loop, and terminal classification. The job owns its staging snapshot
/// from creation; the app model assigns every published snapshot to its
/// observable state and performs the terminal stretch. Sentences persist
/// hidden through the sibling writer — the pane is never touched here.
@MainActor
final class FileImportJob {
    let url: URL
    let securityScoped: Bool
    let seams: FileImportJobSeams

    /// The run's staging mirror; mutated only on the main actor through
    /// `publish`, so every snapshot the UI sees is one coherent value.
    private(set) var staging: FileImportStaging

    /// The phase-2 kick seeded by the press snapshot, when the toggle is
    /// on. Read by the app model at the completed terminal.
    private(set) var importKick: (target: String, provider: RetranslateEngine)?

    /// The producer failure that raced a cancellation, surfaced after the
    /// prompt (or direct discard) resolves. Internal setter: the producer
    /// classification lives in the run extension.
    var pendingFailureNotice: FileImportCopy.Notice?

    var onStagingChange: (@MainActor (FileImportStaging) -> Void)?
    var onTerminal: (@MainActor (FileImportTerminal) -> Void)?
    var onPromptRequest: (@MainActor (Int) -> Void)?

    let flags = FileImportRunFlags()
    private var producerTask: Task<Void, Never>?
    private var pressStartedAt: ContinuousClock.Instant?

    init(url: URL, securityScoped: Bool, staging: FileImportStaging, seams: FileImportJobSeams) {
        self.url = url
        self.securityScoped = securityScoped
        self.staging = staging
        self.seams = seams
    }

    // MARK: - Publishing

    /// Applies one coherent staging mutation and publishes the snapshot.
    func publish(_ mutate: (inout FileImportStaging) -> Void) {
        mutate(&staging)
        onStagingChange?(staging)
    }

    private func elapsedSeconds() -> Int {
        guard let pressStartedAt else { return 0 }
        let elapsed = ContinuousClock.now - pressStartedAt
        return Int(max(0, elapsed.components.seconds))
    }

    func makeProgress(_ draft: FileImportProgressDraft) -> FileImportProgress {
        FileImportProgress(
            jobState: draft.state,
            processedMS: min(max(draft.processedMS, 0), draft.totalMS),
            totalMS: draft.totalMS,
            sentencesSaved: draft.saved,
            etaSeconds: draft.eta,
            isIndeterminate: draft.indeterminate,
            elapsedSeconds: elapsedSeconds()
        )
    }

    /// Moves the run shell to a named state with a fresh progress value.
    func showProgress(
        state: FileImportJobState, processedMS: Int, saved: Int?, eta: Int?,
        indeterminate: Bool
    ) {
        publish { current in
            current.jobState = state
            current.progress = self.makeProgress(FileImportProgressDraft(
                state: state,
                processedMS: processedMS,
                totalMS: current.durationMS ?? 0,
                saved: saved,
                eta: eta,
                indeterminate: indeterminate
            ))
        }
    }

    /// Returns the run to the staged panel with a notice, retaining the
    /// file, its access, and the user's picks for a retry.
    func showRestage(notice: FileImportCopy.Notice) {
        publish { current in
            current.jobState = .staged
            current.progress = nil
            current.failureReason = nil
            current.noticeTitle = notice.title
            current.noticeBody = notice.body
        }
    }

    /// Returns the run to the probe-error panel: the staging probe outcome
    /// itself failed at press re-probe, so the panel disables Transcribe.
    func showRestageProbeFailure(_ failure: FileProbeFailure) {
        publish { current in
            current.jobState = .staged
            current.progress = nil
            current.probeOutcome = .failed(failure)
            current.failureReason = failure
            current.trackReadout = nil
            current.formatReadout = nil
            current.durationMS = nil
            current.fileSizeBytes = nil
            current.noticeTitle = nil
            current.noticeBody = nil
        }
    }

    // MARK: - Press lifecycle

    /// The side-effect-free phase of a Transcribe press: re-probe, fresh
    /// model resolution, and a file-identity stat. A refused or aborted
    /// press publishes its own restage and never checks an engine out.
    func preparePress(
        picks: FileImportPicks, settingsTarget: String, pressedAt: Date = Date()
    ) async -> PressPreparation {
        showProgress(
            state: .preflight, processedMS: 0, saved: nil, eta: nil, indeterminate: true
        )
        publish { current in
            current.noticeTitle = nil
            current.noticeBody = nil
        }
        guard !flags.isPressAborted else { return .aborted }
        guard !seams.isStoreDegraded() else {
            showRestage(notice: FileImportCopy.archiveUnavailable)
            return .refused
        }
        // Identity first: the stat captured here is the one the producer
        // revalidates after checkout, before any decode touches the file.
        guard let stat = seams.statFn(url) else {
            showRestageProbeFailure(.unreadable)
            return .refused
        }
        guard !flags.isPressAborted else { return .aborted }
        let outcome = await seams.probeFn(url, securityScoped)
        guard !flags.isPressAborted else { return .aborted }
        switch outcome {
        case let .failed(failure):
            // A cancelled probe is an abort, not a refusal: like the
            // abort latch above it publishes no failure state.
            if failure == .cancelled {
                return .aborted
            }
            showRestageProbeFailure(failure)
            return .refused
        case let .ready(result, route):
            return prepareReady(facts: PressFacts(
                result: result, route: route, picks: picks,
                settingsTarget: settingsTarget, stat: stat, pressedAt: pressedAt
            ))
        }
    }

    private func prepareReady(facts: PressFacts) -> PressPreparation {
        guard let modelURL = seams.resolveModel(facts.picks.modelChoice) else {
            showRestage(notice: FileImportCopy.modelLoadFailed)
            return .refused
        }
        publish { current in
            current.probeOutcome = .ready(facts.result, route: facts.route)
            current.trackReadout = facts.result.trackReadout
            current.formatReadout = facts.result.formatReadout
            current.durationMS = facts.result.durationMS
            current.fileSizeBytes = facts.result.fileSizeBytes
        }
        return .ready(PreparedPress(
            picks: facts.picks,
            storedTarget: facts.picks.translateAfter ? facts.picks.targetLang : facts.settingsTarget,
            probe: facts.result,
            route: facts.route,
            modelURL: modelURL,
            stat: facts.stat,
            pressedAt: facts.pressedAt
        ))
    }

    /// Starts the producer for a prepared press. The press snapshot is
    /// frozen into `PreparedPress`; the phase-2 kick seeds from it here.
    func proceedAfterPreflight(_ prepared: PreparedPress) {
        pressStartedAt = .now
        importKick = prepared.picks.translateAfter
            ? (target: prepared.picks.targetLang, provider: prepared.picks.provider)
            : nil
        let seams = seams
        let flags = flags
        let fileURL = url
        producerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await runProducer(
                prepared: prepared, url: fileURL, seams: seams, flags: flags
            )
        }
    }

    /// Panel Cancel during preflight: the press is abandoned and its
    /// snapshot discarded; nothing was checked out or cancelled elsewhere.
    func abortPress() {
        flags.abortPress()
    }

    /// The confirmation-gate restage: the press completed preflight but waits on
    /// the confirmation alert, so the shell reads staged again while the
    /// prepared press is retained by the app model.
    func showRestageForConfirmationGate() {
        publish { current in
            current.jobState = .staged
            current.progress = nil
            current.noticeTitle = nil
            current.noticeBody = nil
        }
    }

    func latchCancel() {
        flags.latchCancel()
    }

    /// Resolves the keep/discard prompt; a spurious answer with no prompt
    /// presented is a no-op.
    func resolvePrompt(keep: Bool) {
        flags.takePromptContinuation()?.resume(returning: keep)
    }

    // MARK: - Quit

    /// Quit hook: latch cancellation, wake a presented prompt as keep,
    /// and await the producer within the budget. The producer finalizes
    /// landed sentences itself when it winds down (or the launch sweep
    /// keeps them) and reports nothing to a terminating app model. The
    /// budget race is unstructured: on expiry this returns false while
    /// the producer keeps running abandoned, and the caller latches
    /// retirement without closing under it.
    func finishForQuit(timeout: Duration = .seconds(10)) async -> Bool {
        flags.latchQuit()
        flags.latchCancel()
        flags.takePromptContinuation()?.resume(returning: true)
        guard let producerTask else { return true }
        return await withCheckedContinuation { continuation in
            let box = FinishRaceBox()
            box.arm(continuation)
            Task {
                await producerTask.value
                box.resume(true)
            }
            Task {
                try? await Task.sleep(for: timeout)
                box.resume(false)
            }
        }
    }
}
