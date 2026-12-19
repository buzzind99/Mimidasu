import Foundation

/// The run-shell and prompt copy for the import surface, split from the
/// staging copy so each declaration stays within its length budget.
extension FileImportUICopy {

    // MARK: - Run shell copy

    /// The progress rail's status tag for one run state.
    static func runTag(for jobState: FileImportJobState) -> String {
        switch jobState {
        case .checkingOut: "PREPARING MODEL"
        case .preparing: "PREPARING AUDIO"
        case .transcribing: "TRANSCRIBING"
        case .cancelling: "CANCELLING"
        case .finalizing: "FINISHING"
        case .prompting: "TRANSCRIPTION STOPPED"
        case .staged, .preflight: "TRANSCRIBING"
        }
    }

    /// The run brief's title and supporting line for one run state. The
    /// saved count decides only the cancelling variant: a known saved
    /// count reads as saving, while a zero or unknown count stays
    /// outcome-neutral because the published snapshot can lag what has
    /// already persisted. Finalizing covers every outcome's drain, so
    /// its copy promises no particular result.
    static func runBrief(
        jobState: FileImportJobState,
        fileName: String,
        modelName: String,
        sentencesSaved: Int?
    ) -> (title: String, body: String) {
        switch jobState {
        case .checkingOut:
            return (
                "Preparing the model",
                "Mimidasu is loading \(modelName). Transcription will start as soon "
                    + "as the model is ready."
            )
        case .preparing:
            return (
                "Preparing the audio",
                "Mimidasu is decoding the file before transcription starts. The "
                    + "transcript will open here when transcription finishes."
            )
        case .transcribing:
            return (
                "Transcribing \(fileName)",
                "Sentences are saved as they finish. The full transcript will "
                    + "open here when transcription ends."
            )
        case .cancelling:
            if let sentencesSaved, sentencesSaved > 0 {
                return (
                    "Saving the transcript",
                    "Mimidasu is saving the sentences from this run. If any sentences "
                        + "are saved, you will choose whether to keep them when saving "
                        + "finishes."
                )
            }
            return (
                "Stopping transcription",
                "Mimidasu will stop as soon as the current window finishes. If any "
                    + "sentences have been saved by then, you will choose whether to "
                    + "keep them."
            )
        case .finalizing:
            return (
                "Finishing up",
                "Mimidasu is finishing this import. The result will appear here in a "
                    + "moment."
            )
        case .prompting:
            return (
                "Transcription stopped",
                "Choose what to do with the sentences already saved."
            )
        case .staged, .preflight:
            return (
                "Transcribing \(fileName)",
                "Sentences are saved as they finish. The full transcript will "
                    + "open here when transcription ends."
            )
        }
    }

    /// The progress rail's left and right readouts for one run snapshot.
    static func runReadouts(
        jobState: FileImportJobState,
        progress: FileImportProgress?,
        modelName: String
    ) -> (left: String, right: String) {
        switch jobState {
        case .checkingOut:
            return ("Loading \(modelName)", "No progress yet")
        case .prompting:
            let count = progress?.sentencesSaved ?? 0
            return (sentencesSavedText(count: count), "Keep or Discard")
        case .cancelling, .finalizing:
            if let saved = progress?.sentencesSaved, saved > 0 {
                return (
                    sentencesSavedText(count: saved),
                    "Quitting now keeps these sentences."
                )
            }
            return (elapsedReadout(progress: progress), sentencesSavedText(count: nil))
        case .preparing:
            return (elapsedReadout(progress: progress), sentencesSavedText(count: nil))
        case .transcribing:
            return (processedReadout(progress: progress), savedAndEtaText(progress: progress))
        case .staged, .preflight:
            return (elapsedReadout(progress: progress), sentencesSavedText(count: nil))
        }
    }

    /// The transcribing left readout: clamped processed/total with its
    /// percent, or the elapsed form until a total exists.
    static func processedReadout(progress: FileImportProgress?) -> String {
        guard let progress else { return "Elapsed 0:00" }
        guard progress.totalMS > 0 else {
            return "Elapsed \(durationText(seconds: progress.elapsedSeconds))"
        }
        let processed = min(max(0, progress.processedMS), progress.totalMS)
        let percent = Int(progressFraction(processedMS: processed, totalMS: progress.totalMS) * 100)
        return "\(durationText(milliseconds: processed)) / "
            + "\(durationText(milliseconds: progress.totalMS)) · \(percent)%"
    }

    /// The elapsed readout, with the percent appended once a total exists.
    static func elapsedReadout(progress: FileImportProgress?) -> String {
        guard let progress else { return "Elapsed 0:00" }
        let base = "Elapsed \(durationText(seconds: progress.elapsedSeconds))"
        guard progress.totalMS > 0 else { return base }
        let percent = Int(progressFraction(
            processedMS: progress.processedMS, totalMS: progress.totalMS
        ) * 100)
        return "\(base) · \(percent)%"
    }

    /// The transcribing right readout: the saved count once harvesting
    /// starts, plus the stable estimate when one exists.
    static func savedAndEtaText(progress: FileImportProgress?) -> String {
        guard let progress, let saved = progress.sentencesSaved else {
            return sentencesSavedText(count: nil)
        }
        var text = sentencesSavedText(count: saved)
        if let eta = progress.etaSeconds {
            text += " · \(etaText(seconds: eta))"
        }
        return text
    }

    /// Whether the progress bar renders indeterminate for one snapshot.
    static func showsIndeterminate(
        jobState: FileImportJobState, progress: FileImportProgress?
    ) -> Bool {
        if jobState == .checkingOut || jobState == .preparing {
            return true
        }
        return progress?.isIndeterminate ?? false
    }

    /// The HUD's one-line import summary while an import holds the pane:
    /// the state tag, the clamped percent when the bar is determinate,
    /// and the saved count once harvesting starts. While staged, the
    /// summary names the confirmation, refused-probe, and in-flight
    /// probe sub-states instead of claiming the file is ready to
    /// review; in preflight it says the file is being checked. The HUD
    /// keeps this import line rather than falling back to the live
    /// surfaces.
    static func hudSummary(
        jobState: FileImportJobState,
        progress: FileImportProgress?,
        isProbing: Bool = false,
        probeFailed: Bool = false,
        phase2Pending: Bool = false
    ) -> String? {
        switch jobState {
        case .staged:
            if phase2Pending {
                return "Audio file · confirm before transcribing"
            }
            if probeFailed {
                return "Audio file · couldn’t read this file"
            }
            if isProbing {
                return "Audio file · checking file…"
            }
            return "Audio file · ready to review"
        case .preflight:
            return "Checking the file"
        case .checkingOut, .preparing, .transcribing, .cancelling, .finalizing, .prompting:
            break
        }
        var parts = [runTag(for: jobState)]
        if !showsIndeterminate(jobState: jobState, progress: progress),
           let progress, progress.totalMS > 0
        {
            let percent = Int(progressFraction(
                processedMS: progress.processedMS, totalMS: progress.totalMS
            ) * 100)
            parts.append("\(percent)%")
        }
        if let saved = progress?.sentencesSaved, saved > 0 {
            parts.append(sentencesSavedText(count: saved))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Prompts

    /// The discard prompt's title for a persisted count.
    static func discardTitle(count: Int) -> String {
        count == 1
            ? "Keep the 1 saved sentence?"
            : "Keep the \(countText(count)) saved sentences?"
    }

    /// The discard prompt's body for a persisted count.
    static func discardBody(count: Int) -> String {
        if count == 1 {
            return "Transcription was cancelled with 1 sentence saved. Keep it as an "
                + "interrupted transcript, or discard it. If you quit the app now, the "
                + "saved sentence will be kept."
        }
        return "Transcription was cancelled with \(countText(count)) sentences saved. "
            + "Keep them as an interrupted transcript, or discard them. If you quit the "
            + "app now, the saved sentences will be kept."
    }

    /// The discard prompt's keep button title for a persisted count.
    static func keepButtonTitle(count: Int) -> String {
        count == 1 ? "Keep 1 sentence" : "Keep \(countText(count)) sentences"
    }

    /// The second-import confirmation's title for the staged file.
    static func phase2Title(fileName: String) -> String {
        "Stop the current translation and transcribe “\(fileName)”?"
    }

    /// The second-import confirmation's body.
    static let phase2Body =
        "Another transcript is still being translated. Stopping it keeps the "
            + "translations already finished; the sentence being translated may still "
            + "finish and be saved. You can translate the remaining sentences later "
            + "from the archive."
}
