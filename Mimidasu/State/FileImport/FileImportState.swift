import Foundation

enum FileImportJobState: Equatable, Sendable {
    case staged
    case preflight
    case checkingOut
    case preparing
    case transcribing
    case cancelling
    case prompting
    case finalizing
}

struct FileImportPicks: Equatable, Sendable {
    var modelChoice: ASRModelChoice
    var translateAfter: Bool = true
    var targetLang: String
    var provider: RetranslateEngine
}

struct FileImportProgress: Equatable, Sendable {
    var jobState: FileImportJobState
    var processedMS: Int
    var totalMS: Int
    var sentencesSaved: Int?
    var etaSeconds: Int?
    var isIndeterminate: Bool
    var elapsedSeconds: Int
}

/// The authoritative control phase of one staged import. The run-shell
/// phases are the job's own; the confirmation dwell and an in-flight or
/// aborting press are distinct from a settled staged panel, so no surface
/// has to infer readiness from a stub state.
enum StagedImportControl: Equatable, Sendable {
    /// Pre-press: the staged panel is up; the probe may still be in flight.
    case staging
    /// The press completed preflight and waits on the phase-2 confirmation.
    case awaitingConfirmation
    /// The press preflight is running (stat, fresh re-probe, model resolve).
    case preflight
    case checkingOut
    case preparing
    case transcribing
    case cancelling
    case prompting
    case finalizing

    /// The run-shell projection the copy helpers render.
    var jobState: FileImportJobState {
        switch self {
        case .staging, .awaitingConfirmation:
            .staged
        case .preflight:
            .preflight
        case .checkingOut:
            .checkingOut
        case .preparing:
            .preparing
        case .transcribing:
            .transcribing
        case .cancelling:
            .cancelling
        case .prompting:
            .prompting
        case .finalizing:
            .finalizing
        }
    }

    /// The control phase for a job-reported run state; nil for the job's
    /// staged and preflight states, which belong to the owner.
    init?(runState: FileImportJobState) {
        switch runState {
        case .staged, .preflight:
            return nil
        case .checkingOut:
            self = .checkingOut
        case .preparing:
            self = .preparing
        case .transcribing:
            self = .transcribing
        case .cancelling:
            self = .cancelling
        case .prompting:
            self = .prompting
        case .finalizing:
            self = .finalizing
        }
    }
}

/// One staged import's published state: the staged-session facts, the
/// authoritative control phase and the capability answers the views render.
/// Written only by `StagedImport`; the run job contributes run-owned facts
/// through that owner and carries no staged-session copy of its own.
struct StagedImportState: Equatable, Sendable {
    var probeOutcome: FileProbeOutcome?
    var isProbing: Bool
    var picks: FileImportPicks
    var control: StagedImportControl
    var progress: FileImportProgress?
    var noticeTitle: String?
    var noticeBody: String?
    var phase2Running: Bool
    var failureReason: FileProbeFailure?
    var fileName: String
    var trackReadout: String?
    var formatReadout: String?
    var durationMS: Int?
    var fileSizeBytes: Int64?
    var swapRejection: FileProbeFailure?
}

/// The run-owned progress values a job reports. It carries no staged-session
/// facts; the owner fills the total from the staged duration.
struct FileImportRunProgress: Equatable, Sendable {
    var state: FileImportJobState
    var processedMS: Int
    var saved: Int?
    var eta: Int?
    var indeterminate: Bool
    var elapsedSeconds: Int
}

/// One run-owned fact the producer reports: its phase/progress, the
/// keep/discard prompt, or a restage back to the staged panel.
enum FileImportRunReport: Sendable {
    case progress(FileImportRunProgress)
    case prompting(savedCount: Int, notice: FileImportCopy.Notice?, elapsedSeconds: Int)
    case restage(FileImportCopy.Notice)
}

/// The owner's answer to whether the Transcribe press may engage now, and
/// the footer note when the picked external provider blocks it.
struct FileImportTranscribeReadiness: Equatable, Sendable {
    var canPress: Bool
    var providerUnavailableNote: String?
}

// MARK: - Published capability answers

extension StagedImportState {
    /// Which surface the import column shows.
    enum Panel: Equatable, Sendable {
        case probeError
        case staging
        case run
    }

    /// What the surface's cancel key does in this control phase.
    enum EscapeAction: Equatable, Sendable {
        case cancelStaging
        case cancelRun
        case none
    }

    /// The warning under the staging header: a swap rejection outranks the
    /// recorded notice, and suppresses it.
    enum Warning: Equatable, Sendable {
        case swapRejected(FileProbeFailure)
        case notice(title: String, body: String)
    }

    /// The run-shell projection of the control phase.
    var jobState: FileImportJobState {
        control.jobState
    }

    var panel: Panel {
        if case .failed = probeOutcome {
            return .probeError
        }
        switch control {
        case .staging, .awaitingConfirmation, .preflight:
            return .staging
        case .checkingOut, .preparing, .transcribing, .cancelling, .prompting, .finalizing:
            return .run
        }
    }

    var escapeAction: EscapeAction {
        switch control {
        case .staging, .awaitingConfirmation, .preflight:
            .cancelStaging
        case .checkingOut, .preparing, .transcribing, .cancelling:
            .cancelRun
        case .prompting, .finalizing:
            .none
        }
    }

    /// Pick edits are legal only on a settled staged panel, with no probe in flight.
    var canEditPicks: Bool {
        control == .staging && !isProbing
    }

    /// A drop may replace the staged file while staged, unless only the
    /// initial probe is running (no probe outcome to stand on yet).
    var canSwapFile: Bool {
        control == .staging && (probeOutcome != nil || !isProbing)
    }

    var hasReadyProbe: Bool {
        if case .ready = probeOutcome {
            true
        } else {
            false
        }
    }

    /// The control-side gate of the Transcribe press: a settled staged
    /// panel, no probe in flight, and a ready probe.
    var canBeginPress: Bool {
        control == .staging && !isProbing && hasReadyProbe
    }

    /// Whether the run still takes a rail/Escape cancel.
    var canCancelRun: Bool {
        switch control {
        case .checkingOut, .preparing, .transcribing:
            true
        default:
            false
        }
    }

    var isAwaitingConfirmation: Bool {
        control == .awaitingConfirmation
    }

    /// The warning shown under the staging header.
    var warning: Warning? {
        if let swapRejection {
            return .swapRejected(swapRejection)
        }
        if let noticeTitle, let noticeBody {
            return .notice(title: noticeTitle, body: noticeBody)
        }
        return nil
    }

    /// Whether the running-translation info note stands: another
    /// transcript's translation was already running and still is.
    func showsPhase2RunningNotice(bulkTranslationRunning: Bool) -> Bool {
        phase2Running && bulkTranslationRunning
    }

    /// The refusal the probe-error panel names: a swap rejection outranks the
    /// failure the press recorded, else the probe outcome's own failure.
    var probeFailure: FileProbeFailure? {
        if let swapRejection {
            return swapRejection
        }
        if let failureReason {
            return failureReason
        }
        if case let .failed(failure) = probeOutcome {
            return failure
        }
        return nil
    }

    /// Whether the staged probe or the press-time probe refused the file.
    var probeRefused: Bool {
        if failureReason != nil {
            return true
        }
        if case .failed = probeOutcome {
            return true
        }
        return false
    }

    /// The one press-readiness rule: the control gate plus the environment
    /// facts outside the staged import — the target catalog loaded, the
    /// picked model's resolved file, and the provider options the archive
    /// plan offers for the picks.
    func transcribeReadiness(
        catalogLoaded: Bool,
        providerOptions: [RetranslateOption],
        resolvedModelURL: URL?
    ) -> FileImportTranscribeReadiness {
        let providerBlocked = FileImportUICopy.providerPickBlocksTranscribe(
            translateAfter: picks.translateAfter,
            provider: picks.provider,
            options: providerOptions
        )
        let catalogBlocked = picks.translateAfter && !catalogLoaded
        let canPress = canBeginPress && !catalogBlocked && !providerBlocked
            && resolvedModelURL != nil
        return FileImportTranscribeReadiness(
            canPress: canPress,
            providerUnavailableNote: providerBlocked
                ? FileImportUICopy.providerUnavailableNote(provider: picks.provider)
                : nil
        )
    }
}
