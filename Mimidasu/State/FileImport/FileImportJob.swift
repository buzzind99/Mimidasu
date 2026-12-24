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

/// Why the decode loop stopped early: the user's cancel token, or a
/// producer death the classifier splits by persisted count.
enum FileImportRunSignal: Error, Equatable, Sendable {
    case cancelled
    case producerDied(FileImportCauseKind)
}

/// Smoothed throughput over completed speech windows. The ETA appears
/// only once five speech windows have been measured, so a leading-silence
/// start never quotes a rate the run cannot sustain.
struct FileImportETA {
    private var speechWindows = 0
    private var rateMediaSecondsPerSecond: Double?

    mutating func update(
        mediaSeconds: Double, elapsed: Duration, isSpeechWindow: Bool,
        remainingSeconds: Double
    ) -> Int? {
        if isSpeechWindow {
            speechWindows += 1
            let elapsedSeconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            if elapsedSeconds > 0 {
                let rate = mediaSeconds / elapsedSeconds
                let smoothed = rateMediaSecondsPerSecond.map { prior in
                    prior * 0.7 + rate * 0.3
                } ?? rate
                rateMediaSecondsPerSecond = smoothed
            }
        }
        guard speechWindows >= 5, let rate = rateMediaSecondsPerSecond, rate > 0 else {
            return nil
        }
        return Int(max(0, remainingSeconds / rate))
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
    var modelID: String
    var stat: FileImportFileStat
    var pressedAt: Date
}

/// The preflight verdict handed back to the press handler.
enum PressPreparation: Equatable, Sendable {
    case ready(PreparedPress)
    case refused
    case aborted
}

/// The producer-shared latches: cancellation, quit, and the keep/discard
/// prompt continuation. One box because the producer task reads them
/// off-main while the main actor writes them. The press snapshot is not a
/// job latch: the press preflight and its abort belong to `StagedImport`.
final class FileImportRunFlags: Sendable {
    private let cancelled = Mutex(false)
    private let quitRequested = Mutex(false)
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

/// One file import run: engine checkout, the streaming decode loop, and
/// terminal classification. The job owns only run-owned facts (its phase,
/// progress, prompt request, restage notices, and terminal outcome); the
/// staged session, press preflight and control phase belong to
/// `StagedImport`, which applies these facts only for its active job.
/// Sentences persist hidden through the sibling writer — the pane is never
/// touched here.
@MainActor
final class FileImportJob {
    let url: URL
    let securityScoped: Bool
    let seams: FileImportJobSeams

    /// The phase-2 kick seeded by the press snapshot, when the toggle is
    /// on. Read by the app model at the completed terminal.
    private(set) var importKick: (target: String, provider: RetranslateEngine)?

    /// The producer failure that raced a cancellation, surfaced after the
    /// prompt (or direct discard) resolves. Internal setter: the producer
    /// classification lives in the run extension.
    var pendingFailureNotice: FileImportCopy.Notice?

    /// Run-owned facts reported to the owner: progress, prompt, restage.
    var onRunReport: (@MainActor (FileImportRunReport) -> Void)?
    var onTerminal: (@MainActor (FileImportTerminal) -> Void)?
    var onPromptRequest: (@MainActor (Int) -> Void)?

    let flags = FileImportRunFlags()
    /// The checked-out import lease release, installed by the producer
    /// once checkout succeeds. Terminal reporting awaits it first so the
    /// owner's lock-release sweep never observes a finished run while its
    /// import lease is still held.
    nonisolated let leaseRelease = Mutex<(@Sendable () async -> Void)?>(nil)
    private var producerTask: Task<Void, Never>?
    private var pressStartedAt: ContinuousClock.Instant?
    /// The probe's media duration: the progress denominator and the clamp
    /// for the processed numerator.
    private var durationMS = 0
    /// The last clamped numerator reported, kept for the finalizing reports.
    var currentProcessedMS = 0

    init(url: URL, securityScoped: Bool, seams: FileImportJobSeams) {
        self.url = url
        self.securityScoped = securityScoped
        self.seams = seams
    }

    // MARK: - Reporting run-owned facts

    private func elapsedSeconds() -> Int {
        guard let pressStartedAt else { return 0 }
        let elapsed = ContinuousClock.now - pressStartedAt
        return Int(max(0, elapsed.components.seconds))
    }

    /// Reports one phase/progress publication. The processed numerator is
    /// clamped to the media duration here, exactly as the published progress shows.
    func showProgress(
        state: FileImportJobState, processedMS: Int, saved: Int?, eta: Int?,
        indeterminate: Bool
    ) {
        let clamped = min(max(processedMS, 0), durationMS)
        currentProcessedMS = clamped
        onRunReport?(.progress(FileImportRunProgress(
            state: state,
            processedMS: clamped,
            saved: saved,
            eta: eta,
            indeterminate: indeterminate,
            elapsedSeconds: elapsedSeconds()
        )))
    }

    /// Reports the stopped-rail prompt state: the drained persist count the
    /// prompt asks about and the producer-death copy that raced the cancel.
    func showPrompting(savedCount: Int, notice: FileImportCopy.Notice?) {
        onRunReport?(.prompting(
            savedCount: savedCount, notice: notice, elapsedSeconds: elapsedSeconds()
        ))
    }

    /// Reports a return to the staged panel with a notice, retaining the file.
    func showRestage(notice: FileImportCopy.Notice) {
        onRunReport?(.restage(notice))
    }

    // MARK: - Run start

    /// Starts the producer for a prepared press. The press snapshot is
    /// frozen into `PreparedPress`; the phase-2 kick seeds from it here.
    func proceedAfterPreflight(_ prepared: PreparedPress) {
        pressStartedAt = .now
        durationMS = prepared.probe.durationMS
        currentProcessedMS = 0
        importKick = prepared.picks.translateAfter
            ? (target: prepared.picks.targetLang, provider: prepared.picks.provider)
            : nil
        showProgress(
            state: .checkingOut, processedMS: 0, saved: nil, eta: nil, indeterminate: true
        )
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

extension FileImportJob {
    /// A cancel or quit latched before the first window decodes: cancel the
    /// decoder when one opened, drain the writer with nothing enqueued, and
    /// restage the file for a cancel (or return silently for quit). Returns
    /// whether the run must stop before decoding.
    nonisolated func cancelBeforeTranscribing(
        decoder: (any FileImportDecoding)?, writer: FileImportWriter,
        flags: FileImportRunFlags
    ) async -> Bool {
        guard flags.isCancelled || flags.isQuitRequested else { return false }
        if let decoder {
            await decoder.cancel()
        }
        await writer.closeAndDrain()
        guard !flags.isQuitRequested else { return true }
        await hop { [weak self] in
            self?.showRestage(notice: FileImportCopy.cancelledWhileLoading)
        }
        await fireTerminal(.restaged)
        return true
    }

    /// Publishes `.preparing` unless a cancel or quit already latched; a
    /// stopped run takes the pre-start cancel path instead. Check and
    /// publish happen together on the main actor so a cancelled run never
    /// flashes the state.
    nonisolated func publishPreparingIfNotStopped(
        writer: FileImportWriter, flags: FileImportRunFlags
    ) async -> Bool {
        let started = await MainActor.run { [weak self] in
            guard let self, !flags.isCancelled, !flags.isQuitRequested else { return false }
            showProgress(
                state: .preparing, processedMS: 0, saved: nil, eta: nil,
                indeterminate: true
            )
            return true
        }
        if started { return true }
        _ = await cancelBeforeTranscribing(decoder: nil, writer: writer, flags: flags)
        return false
    }

    /// Publishes `.transcribing` unless a cancel or quit already latched; a
    /// stopped run cancels the opened decoder and takes the pre-start path.
    nonisolated func publishTranscribingIfNotStopped(
        decoder: (any FileImportDecoding)?, writer: FileImportWriter,
        flags: FileImportRunFlags
    ) async -> Bool {
        let started = await MainActor.run { [weak self] in
            guard let self, !flags.isCancelled, !flags.isQuitRequested else { return false }
            showProgress(
                state: .transcribing, processedMS: 0, saved: nil, eta: nil,
                indeterminate: false
            )
            return true
        }
        if started { return true }
        _ = await cancelBeforeTranscribing(decoder: decoder, writer: writer, flags: flags)
        return false
    }

    /// The stat-recheck mismatch exit: drain the writer and restage the
    /// unavailable file, silently when quit already owns teardown.
    nonisolated func restageFileUnavailable(
        writer: FileImportWriter, flags: FileImportRunFlags
    ) async {
        await writer.closeAndDrain()
        if !flags.isQuitRequested {
            await hop { [weak self] in
                self?.showRestage(notice: FileImportCopy.fileUnavailable)
            }
            await fireTerminal(.restaged)
        }
    }
}

/// Releases one import run's lease exactly once; later callers join the
/// same in-flight release so terminal delivery always follows it.
actor ImportLeaseRelease {
    private let release: @Sendable () async -> Void
    private var task: Task<Void, Never>?

    init(_ release: @escaping @Sendable () async -> Void) {
        self.release = release
    }

    func releaseOnce() async {
        if task == nil {
            let release = release
            task = Task { await release() }
        }
        await task?.value
    }
}
