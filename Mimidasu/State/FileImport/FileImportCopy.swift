import Foundation

/// The user-facing strings for a file import run and its outcomes. Notice
/// pairs (title/body) feed the re-staged panel; card pairs feed toasts.
enum FileImportCopy {
    typealias Notice = (title: String, body: String)

    // MARK: - Re-stage notices

    static let noSpeech: Notice = (
        title: "No speech detected",
        body: "No speech was detected in the audio track used for this import, "
            + "so no transcript was saved. If the file contains speech on "
            + "another track, Mimidasu cannot choose that track in this version."
    )

    static let noJapaneseSpeech: Notice = (
        title: "No Japanese speech detected",
        body: "Speech was detected, but no Japanese sentences were found, "
            + "so no transcript was saved. The audio track used for this "
            + "import is shown above."
    )

    static let decodeFailed: Notice = (
        title: "Transcription failed",
        body: "The audio could not be decoded before any sentences were "
            + "saved. Check that the file plays correctly, then try again."
    )

    static let modelLoadFailed: Notice = (
        title: "Couldn’t prepare the model",
        body: "The selected model couldn’t be loaded. Check that it is "
            + "downloaded, or choose a different model, then try again."
    )

    static let storeFailed: Notice = (
        title: "Couldn’t save the transcript",
        body: "Mimidasu couldn’t save sentences to your archive, so nothing "
            + "was kept. Check that your archive is available and that this "
            + "Mac has free disk space, then try again."
    )

    static let processingFailed: Notice = (
        title: "Transcription failed",
        body: "Transcription stopped before any sentences were saved. "
            + "Try again; if it keeps failing, try a different model or "
            + "another file."
    )

    static let backstopExceeded: Notice = (
        title: "Transcription stopped",
        body: "This file went past the 6-hour limit while it was being "
            + "transcribed, so nothing was saved. Split it into shorter "
            + "files and import each part."
    )

    static let cancelledWhileLoading: Notice = (
        title: "Transcription cancelled",
        body: "Transcription was cancelled before it started. Nothing was "
            + "saved; adjust the settings and press Transcribe to try again."
    )

    static let fileUnavailable: Notice = (
        title: "File unavailable",
        body: "This file changed or moved after it was selected. "
            + "Choose it again to continue."
    )

    static let archiveUnavailable: Notice = (
        title: "Archive unavailable",
        body: "Mimidasu can’t save to your archive right now. Your file is "
            + "still staged; try again once storage is available."
    )

    /// The failure notice for a producer death split by persisted count:
    /// with nothing landed the cause's zero-saved copy stands; with landed
    /// sentences the same cause title stays while the body names how many
    /// were saved before it stopped.
    static func interruptionReason(
        _ cause: FileImportCauseKind, savedCount: Int
    ) -> Notice {
        guard savedCount > 0 else { return cause.notice }
        let saved = "\(grouped(savedCount)) "
            + noun(savedCount, singular: "sentence", plural: "sentences")
        let title = cause.notice.title
        switch cause {
        case .decode:
            return (
                title: title,
                body: "The audio could not be decoded after \(saved) had been "
                    + "saved. Check that the file plays correctly, then try again."
            )
        case .store:
            return (
                title: title,
                body: "Mimidasu couldn’t save sentences to your archive after "
                    + "\(saved) had been saved. Check that your archive is "
                    + "available and that this Mac has free disk space, then "
                    + "try again."
            )
        case .spanDecode:
            return (
                title: title,
                body: "Transcription stopped after \(saved) had been saved. Try "
                    + "again; if it keeps failing, try a different model or "
                    + "another file."
            )
        case .backstop:
            return (
                title: title,
                body: "This file went past the 6-hour limit while it was being "
                    + "transcribed; \(saved) had been saved before it stopped. "
                    + "Split it into shorter files and import each part."
            )
        }
    }

    // MARK: - Entry refusals

    static let entryModelsLoading: Notice = (
        title: "Audio import unavailable",
        body: "Wait a moment while models finish loading, then try again."
    )

    static let entryNoModel: Notice = (
        title: "Audio import unavailable",
        body: "Download a model to get started."
    )

    static let entryLiveSession: Notice = (
        title: "Audio import unavailable",
        body: "End the current session before importing a file."
    )

    static let entryModelUpdating: Notice = (
        title: "Model update in progress",
        body: "Wait for the Balanced model update to finish before importing a file."
    )

    static let entryRuntimeQuarantined: Notice = (
        title: "Restart Mimidasu",
        body: "Restart Mimidasu to use speech models again."
    )

    static let manualKickLocked: Notice = (
        title: "Translation unavailable during import",
        body: "Mimidasu is transcribing an imported file. Translation will "
            + "be available after the import finishes."
    )

    // MARK: - Cards

    static let finalizeLost: Notice = (
        title: "Transcript could not be finalized",
        body: "Your sentences are saved on this Mac. The next time you open "
            + "Mimidasu, the transcript will appear in your archive as "
            + "interrupted, with a duration ending at its last saved "
            + "sentence. You can reopen it then."
    )

    static let openUnavailable: Notice = (
        title: "Transcript could not be opened",
        body: "Your transcript is saved in the archive, but Mimidasu "
            + "couldn’t open it just now. Open it from the archive window "
            + "when you are ready."
    )

    static func interrupted(savedCount: Int, opened: Bool = true) -> Notice {
        let saved = "\(grouped(savedCount)) "
            + noun(savedCount, singular: "sentence", plural: "sentences")
        guard opened else {
            return (
                title: "Transcription interrupted",
                body: "Mimidasu saved \(saved) before transcription stopped. "
                    + "The transcript is saved as interrupted; open it from "
                    + "the archive window and translate it any time."
            )
        }
        return (
            title: "Transcription interrupted",
            body: "Mimidasu saved \(saved) before transcription stopped. The "
                + "transcript is open as interrupted; translate it any time "
                + "from the toolbar above."
        )
    }

    static func kickBusy(targetName: String, opened: Bool = true) -> Notice {
        let action = opened
            ? "When that translation finishes, press Translate in the "
            + "toolbar above to start it."
            : "When that translation finishes, open the transcript from the "
            + "archive window and press Translate to start it."
        return (
            title: "\(targetName) translation did not start",
            body: "Another transcript is being translated, so \(targetName) "
                + "was not started automatically. Your transcript is "
                + "complete and saved. " + action
        )
    }

    static func kickKeyRemoved(
        providerName: String, targetName: String, opened: Bool = true
    ) -> Notice {
        let action = opened
            ? "press Translate in the toolbar above to start it."
            : "open the transcript from the archive window and press "
            + "Translate to start it."
        return (
            title: "\(targetName) translation did not start",
            body: "The \(providerName) API key was removed before translation "
                + "started, so nothing was sent. Your transcript is complete "
                + "and saved. Add a \(providerName) key in Settings, then "
                + action
        )
    }

    static func kickProviderUnavailable(
        providerName: String, targetName: String, opened: Bool = true
    ) -> Notice {
        let action = opened
            ? "press Translate in the toolbar above to start it."
            : "open the transcript from the archive window and press "
            + "Translate to start it."
        return (
            title: "\(targetName) translation did not start",
            body: "\(providerName) is no longer available, so nothing was "
                + "sent. Your transcript is complete and saved. Check the "
                + "\(providerName) connection in Settings, then " + action
        )
    }

    static func kickRecordUnavailable(targetName: String) -> Notice {
        (
            title: "\(targetName) translation did not start",
            body: "The saved transcript couldn’t be read from the archive, so "
                + "\(targetName) translation did not start automatically. Open "
                + "it from the archive window and press Translate to try again."
        )
    }

    static func translationRevoked(
        providerName: String, translated: Int, total: Int
    ) -> Notice {
        let remaining = max(0, total - translated)
        guard translated > 0 else {
            return (
                title: "\(providerName) translation stopped",
                body: "Your \(providerName) API key was removed or changed "
                    + "before any sentences were translated, so nothing was "
                    + "sent. Restore a valid \(providerName) key in Settings, "
                    + "then press Translate in the toolbar above to translate "
                    + "the \(grouped(total)) "
                    + "\(noun(total, singular: "sentence", plural: "sentences"))."
            )
        }
        return (
            title: "\(providerName) translation stopped",
            body: "Your \(providerName) API key was removed or changed while "
                + "translation was running, so sending stopped after "
                + "\(grouped(translated)) of \(grouped(total)) sentences. "
                + "Those \(grouped(translated)) "
                + "\(noun(translated, singular: "translation", plural: "translations")) "
                + "are saved. Restore a valid \(providerName) key in "
                + "Settings, then press Translate in the toolbar above to "
                + "translate the remaining \(grouped(remaining))."
        )
    }

    // MARK: - Counts

    /// Thousands-grouped count ("1,204"), built by hand so the grouping
    /// never depends on the current locale.
    static func grouped(_ count: Int) -> String {
        let negative = count < 0
        var digits = String(abs(count))
        var grouped = ""
        while digits.count > 3 {
            let cut = digits.index(digits.endIndex, offsetBy: -3)
            grouped = "," + digits[cut...] + grouped
            digits = String(digits[..<cut])
        }
        return (negative ? "-" : "") + digits + grouped
    }

    private static func noun(_ count: Int, singular: String, plural: String) -> String {
        count == 1 ? singular : plural
    }
}
