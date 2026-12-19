import Foundation

/// Pure copy and formatting for the audio-file import surfaces: every
/// user-facing string the staging panel, the run shell, and the prompts
/// render, plus the number/time spellings they share. Kept free of views
/// so the wording is unit-testable without rendering.
enum FileImportUICopy {

    // MARK: - Shared labels

    /// The sidebar's disabled reason while an import holds the pane.
    static let importLockReason = "Unavailable during audio import."

    /// The staging header caption above the file name.
    static let stagingEyebrow = "AUDIO FILE"

    /// The probe-error header caption above the file name.
    static let probeErrorEyebrow = "COULD NOT READ THIS FILE"

    /// The entry tile's titles.
    static let dropTileDetail = "Drop an audio or video file here, or click to choose."

    // MARK: - Probe failures

    /// The heading and body for one probe refusal, grouped by refusal
    /// kind so each mapping stays small.
    static func failureCopy(for failure: FileProbeFailure) -> (title: String, body: String) {
        if case let .unsupportedContainer(ext: ext) = failure {
            return ("Unsupported file format", unsupportedBody(ext: ext))
        }
        if let copy = formatFailureCopy(for: failure) {
            return copy
        }
        if let copy = blockedFailureCopy(for: failure) {
            return copy
        }
        return fileFailureCopy(for: failure)
    }

    /// The shared unreadable-file body.
    private static let unreadableBody =
        "Mimidasu can’t read this file. Check that it still exists and that you "
            + "have permission to open it, then try again."

    /// Format refusals: the chosen track cannot be decoded as audio.
    private static func formatFailureCopy(
        for failure: FileProbeFailure
    ) -> (title: String, body: String)? {
        switch failure {
        case .undecodableCodec:
            (
                "Unsupported audio format",
                "The audio in this file uses a format Mimidasu can’t decode. "
                    + "Convert the file to MP4, M4A, or MP3, then try again."
            )
        case .corruptAfterHeader:
            ("Couldn’t read file", unreadableBody)
        case .noAudioTrack:
            (
                "No audio track",
                "This file doesn’t contain an audio track to transcribe."
            )
        default:
            nil
        }
    }

    /// Availability refusals: the file is locked, overlong, or of
    /// unknowable length.
    private static func blockedFailureCopy(
        for failure: FileProbeFailure
    ) -> (title: String, body: String)? {
        switch failure {
        case .protectedContent:
            (
                "Protected file",
                "This file is protected and can’t be read. Choose an unprotected copy "
                    + "of the file, then try again."
            )
        case .overDurationCap:
            (
                "File too long",
                "This file is longer than the 6-hour limit. Split it into shorter "
                    + "files and import each part."
            )
        case .durationUnknown:
            (
                "Duration unavailable",
                "Mimidasu can’t determine how long this file is, so it can’t be "
                    + "imported. Re-export the file, then try again."
            )
        default:
            nil
        }
    }

    /// File refusals: the chosen path itself cannot be read as one file.
    private static func fileFailureCopy(
        for failure: FileProbeFailure
    ) -> (title: String, body: String) {
        switch failure {
        case .emptyFile:
            ("File is empty", "This file contains no data.")
        case .unreadable:
            ("Couldn’t read file", unreadableBody)
        case .directory:
            (
                "Folders can’t be imported",
                "Choose a single audio or video file instead."
            )
        case .japaneseTrackUndecodable:
            (
                "Japanese audio can’t be decoded",
                "The Japanese audio track in this file uses a format Mimidasu can’t "
                    + "decode. Convert the file to MP4, M4A, or MP3, then try again."
            )
        default:
            fileFailureCopy(for: .unreadable)
        }
    }

    /// The unsupported-container body, interpolating the extension when the
    /// probe named one.
    static func unsupportedBody(ext: String?) -> String {
        let cleaned = (ext ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let subject = cleaned.isEmpty ? "this file" : ".\(cleaned) files"
        return "Mimidasu can’t read \(subject). Convert the file to a supported format "
            + "such as MP4, M4A, or MP3, then choose it again."
    }

    // MARK: - Formatting

    /// Milliseconds as `m:ss` / `h:mm:ss`, clamped at zero.
    static func durationText(milliseconds: Int) -> String {
        DurationText.text(seconds: max(0, milliseconds) / 1000)
    }

    /// Seconds as `m:ss` / `h:mm:ss`, clamped at zero.
    static func durationText(seconds: Int) -> String {
        DurationText.text(seconds: max(0, seconds))
    }

    /// A byte count in the file-manager spelling ("41.3 MB"). The locale
    /// is pinned so sizes read the same in every region, matching the
    /// archive's existing size displays.
    static func byteCount(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(max(0, bytes))
        var unitIndex = 0
        while value >= 1000, unitIndex < units.count - 1 {
            value /= 1000
            unitIndex += 1
        }
        if unitIndex == 0 {
            return "\(value.rounded().formatted(.number.locale(Locale(identifier: "en_US")))) B"
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        let showsFraction = value < 100 && value.truncatingRemainder(dividingBy: 1) != 0
        formatter.minimumFractionDigits = showsFraction ? 1 : 0
        formatter.maximumFractionDigits = showsFraction ? 1 : 0
        let number = formatter.string(from: NSNumber(value: value)) ?? "\(value)"
        return "\(number) \(units[unitIndex])"
    }

    /// A count with thousands separators.
    static func countText(_ count: Int) -> String {
        count.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    /// The staging facts line: duration, format, size, and chosen track,
    /// joined by the shared separator; missing parts drop out.
    static func factsLine(
        durationMS: Int?, format: String?, fileSizeBytes: Int64?, track: String?
    ) -> String {
        var parts: [String] = []
        if let durationMS {
            parts.append(durationText(milliseconds: durationMS))
        }
        if let format, !format.isEmpty {
            parts.append(format)
        }
        if let fileSizeBytes {
            parts.append(byteCount(fileSizeBytes))
        }
        if let track, !track.isEmpty {
            parts.append(track)
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    /// The archive provenance spelling for one imported file.
    static func sourceText(ext: String?, fileSizeBytes: Int64?) -> String? {
        guard let ext, !ext.isEmpty else { return nil }
        let name = ext.uppercased()
        guard let fileSizeBytes else { return name }
        return "\(name) · \(byteCount(fileSizeBytes))"
    }

    /// The archive row meta suffix for one imported file.
    static func metaSuffix(ext: String?, fileSizeBytes: Int64?) -> String {
        guard let text = sourceText(ext: ext, fileSizeBytes: fileSizeBytes) else { return "" }
        return " · \(text)"
    }

    /// A processed fraction clamped to 0...1; a zero total reads zero.
    static func progressFraction(processedMS: Int, totalMS: Int) -> Double {
        guard totalMS > 0 else { return 0 }
        let fraction = Double(processedMS) / Double(totalMS)
        return min(1, max(0, fraction))
    }

    /// The remaining-time line, shown once an estimate is stable.
    static func etaText(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped >= 60 {
            return "About \(clamped / 60) min left"
        }
        return "About \(clamped) sec left"
    }

    /// The saved-sentences readout: the count once harvesting starts, the
    /// unavailable mark before it.
    static func sentencesSavedText(count: Int?) -> String {
        guard let count else { return "Sentences saved —" }
        return "\(countText(count)) \(count == 1 ? "sentence" : "sentences") saved"
    }

    // MARK: - Provider and target names

    /// The provider a pick names, with the session selection resolved to
    /// its on-device row: the staging picks never carry the session case.
    static func effectiveProvider(_ engine: RetranslateEngine) -> RetranslateEngine {
        engine == .session ? .appleFast : engine
    }

    /// Whether the pick sends sentences to an external cloud service.
    static func isExternal(_ engine: RetranslateEngine) -> Bool {
        effectiveProvider(engine).provider != nil
    }

    /// The provider row's display name for an engine, resolving the
    /// session selection to its on-device row.
    static func providerName(_ engine: RetranslateEngine) -> String {
        effectiveProvider(engine).displayName
    }

    /// The nature tag beside the provider value.
    static func natureTag(for engine: RetranslateEngine) -> String {
        isExternal(engine) ? "External cloud service" : "On-device"
    }

    /// The in-label reason suffix for an unselectable provider option: an
    /// external row that is not configured says so in the row itself, not
    /// only in its tooltip. Selectable rows and on-device rows (always
    /// selectable) carry no suffix.
    static func providerOptionReasonSuffix(_ option: RetranslateOption) -> String {
        guard !option.isSelectable, option.engine.provider != nil else { return "" }
        return " — Not configured"
    }

    /// The target language's display name for a persisted code.
    static func targetName(code: String) -> String {
        TargetLanguage(code: code).displayName
    }

    /// "English" takes "an" and consonant-initial names take "a";
    /// "Ukrainian" and its localized "-ukrain-" spellings take "a"
    /// because the initial "u" sounds like "you".
    static func article(for name: String) -> String {
        guard let first = name.first else { return "a" }
        if name.lowercased().hasPrefix("ukrain") {
            return "a"
        }
        return "aeiouAEIOU".contains(first) ? "an" : "a"
    }

    // MARK: - Staging copy

    /// The translate toggle's helper line for the current picks.
    static func toggleHelper(
        translateAfter: Bool, provider: RetranslateEngine, targetName: String
    ) -> String {
        guard translateAfter else {
            return "This transcript will be saved in Japanese only. "
                + "You can add a translation later from the archive."
        }
        let article = article(for: targetName)
        if isExternal(provider) {
            return "Add \(article) \(targetName) translation with \(providerName(provider)) "
                + "once the transcript is saved."
        }
        return "Add \(article) \(targetName) translation once the transcript is saved."
    }

    /// The running-translation notice shown while another transcript's
    /// translation is still going.
    static let phase2RunningNotice =
        "Another transcript is being translated. If it is still running when you press "
            + "Transcribe, Mimidasu will ask whether to stop it first."

    /// The external-provider consent block shown under the provider row.
    static func consentBlock(
        provider: RetranslateEngine, targetName: String
    ) -> (title: String, paragraphs: [String]) {
        let name = providerName(provider)
        return (
            "Translation with \(name)",
            [
                "\(name) is an external cloud service. After transcription finishes and "
                    + "the transcript is saved, each Japanese sentence is sent separately "
                    + "to \(name) over the internet and translated into \(targetName). "
                    + "Sentences are not batched into a single request.",
                "The transcript does not exist yet, so you cannot review it before "
                    + "sending starts. The number of sentences is unknown until "
                    + "transcription finishes.",
                "By pressing Transcribe, you consent to these requests for this file only."
            ]
        )
    }

    // MARK: - Steps copy

    /// Step one's subtitle, naming the picked model.
    static func stepOneSubtitle(model: ASRModelChoice) -> String {
        "Transcribes Japanese speech from the audio track using the "
            + "\(model.displayName) (\(model.modelName)) model."
    }

    /// Step two's subtitle.
    static let stepTwoSubtitle =
        "Mimidasu saves the transcript to your archive, leaving your original audio "
            + "or video file untouched."

    /// Step three's subtitle for the current toggle, displayed engine,
    /// and target.
    static func stepThreeSubtitle(
        translateAfter: Bool, provider: RetranslateEngine, targetName: String
    ) -> String {
        guard translateAfter else {
            return "Skipped. The transcript will be saved in Japanese only; you can "
                + "translate it later from the archive."
        }
        if isExternal(provider) {
            return "After transcription finishes and the transcript is saved, each "
                + "Japanese sentence is sent to \(providerName(provider)) for translation "
                + "into \(targetName)."
        }
        return "After the transcript is saved, Mimidasu translates it into \(targetName) "
            + "on this Mac with \(providerName(provider))."
    }
}
