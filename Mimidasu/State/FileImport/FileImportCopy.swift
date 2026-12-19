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

    static func interrupted(savedCount: Int) -> Notice {
        (
            title: "Transcription interrupted",
            body: "Mimidasu saved \(grouped(savedCount)) "
                + "\(noun(savedCount, singular: "sentence", plural: "sentences")) "
                + "before transcription stopped. The transcript is open as "
                + "interrupted; translate it any time from the toolbar above."
        )
    }

    static func kickBusy(targetName: String) -> Notice {
        (
            title: "\(targetName) translation did not start",
            body: "Another transcript is being translated, so \(targetName) "
                + "was not started automatically. Your transcript is complete "
                + "and saved. When that translation finishes, press Translate "
                + "in the toolbar above to start it."
        )
    }

    static func kickKeyRemoved(providerName: String, targetName: String) -> Notice {
        (
            title: "\(targetName) translation did not start",
            body: "The \(providerName) API key was removed before translation "
                + "started, so nothing was sent. Your transcript is complete "
                + "and saved. Add a \(providerName) key in Settings, then "
                + "press Translate in the toolbar above to start it."
        )
    }

    static func kickProviderUnavailable(providerName: String, targetName: String) -> Notice {
        (
            title: "\(targetName) translation did not start",
            body: "\(providerName) is no longer available, so nothing was "
                + "sent. Your transcript is complete and saved. Check the "
                + "\(providerName) connection in Settings, then press "
                + "Translate in the toolbar above to start it."
        )
    }

    static func translationRevoked(
        providerName: String, translated: Int, total: Int
    ) -> Notice {
        let remaining = max(0, total - translated)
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
