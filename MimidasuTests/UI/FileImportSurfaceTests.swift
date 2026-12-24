import Foundation
@testable import Mimidasu
import Testing

/// Tests the file-import UI's pure copy and state mappings: the probe
/// failure table, the duration/size/count spellings, the step timeline,
/// the run shell's tags and strip readouts, and the two prompts' wording.
@Suite("File import surface copy and mapping", Tier2Trait())
struct FileImportSurfaceTests {

    /// One expected probe-failure rendering in the table below: the exact
    /// title, plus a fragment the body must carry — the distinguishing
    /// wording and, for the container case, the interpolated extension.
    private struct FailureExpectation {
        let failure: FileProbeFailure
        let title: String
        let bodyFragment: String
    }

    // MARK: - Probe failures

    @Test("unsupported container interpolates the extension")
    func unsupportedContainerCopy() {
        let copy = FileImportUICopy.failureCopy(for: .unsupportedContainer(ext: "mkv"))
        #expect(copy.title == "Unsupported file format")
        #expect(copy.body.contains(".mkv"), "the extension is interpolated into the body")
    }

    @Test("unsupported container without an extension names the file")
    func unsupportedContainerWithoutExtCopy() {
        let copy = FileImportUICopy.failureCopy(for: .unsupportedContainer(ext: nil))
        #expect(copy.title == "Unsupported file format")
        #expect(copy.body.contains("can’t read this file"))
        #expect(!copy.body.contains(".mkv"), "no extension is interpolated when there is none")
    }

    @Test("each remaining probe failure reads its own reason")
    func otherFailureCopy() {
        let cases: [FailureExpectation] = [
            FailureExpectation(
                failure: .undecodableCodec, title: "Unsupported audio format",
                bodyFragment: "can’t decode"
            ),
            FailureExpectation(
                failure: .noAudioTrack, title: "No audio track",
                bodyFragment: "doesn’t contain an audio track"
            ),
            FailureExpectation(
                failure: .protectedContent, title: "Protected file",
                bodyFragment: "is protected"
            ),
            FailureExpectation(
                failure: .overDurationCap, title: "File too long",
                bodyFragment: "6-hour limit"
            ),
            FailureExpectation(
                failure: .durationUnknown, title: "Duration unavailable",
                bodyFragment: "can’t determine how long"
            ),
            FailureExpectation(
                failure: .emptyFile, title: "File is empty",
                bodyFragment: "contains no data"
            ),
            FailureExpectation(
                failure: .unreadable, title: "Couldn’t read file",
                bodyFragment: "still exists"
            ),
            FailureExpectation(
                failure: .directory, title: "Folders can’t be imported",
                bodyFragment: "Choose a single audio or video file"
            ),
            FailureExpectation(
                failure: .japaneseTrackUndecodable, title: "Japanese audio can’t be decoded",
                bodyFragment: "Japanese audio track"
            )
        ]
        for expected in cases {
            let copy = FileImportUICopy.failureCopy(for: expected.failure)
            #expect(copy.title == expected.title)
            #expect(copy.body.contains(expected.bodyFragment))
        }
    }

    // MARK: - Formatting

    @Test("durations read m:ss and h:mm:ss from milliseconds")
    func durationFormatting() {
        #expect(FileImportUICopy.durationText(milliseconds: 1_720_000) == "28:40")
        #expect(FileImportUICopy.durationText(milliseconds: 3_723_000) == "1:02:03")
        #expect(FileImportUICopy.durationText(milliseconds: 0) == "0:00")
        #expect(FileImportUICopy.durationText(milliseconds: -5) == "0:00")
    }

    @Test("sizes read in file-manager spelling")
    func byteCountFormatting() {
        #expect(FileImportUICopy.byteCount(41_300_000) == "41.3 MB")
        #expect(FileImportUICopy.byteCount(812_000_000) == "812 MB")
    }

    @Test("the facts line joins the present parts")
    func factsLineFormatting() {
        #expect(FileImportUICopy.factsLine(
            durationMS: 1_720_000, format: "M4A", fileSizeBytes: 41_300_000,
            track: "Japanese · AAC"
        ) == "28:40 · M4A · 41.3 MB · Japanese · AAC")
        #expect(FileImportUICopy.factsLine(
            durationMS: nil, format: nil, fileSizeBytes: nil, track: nil
        ) == "—")
    }

    @Test("the facts builder labels duration format size and track with fallbacks")
    func factsBuilder() {
        let facts = FileImportUICopy.facts(durationMS: 1_720_000, format: "M4A", fileSizeBytes: 41_300_000, track: "Japanese · AAC")
        #expect(facts.map(\.label) == ["Duration", "Format", "Size", "Audio track"])
        #expect(facts.map(\.value) == ["28:40", "M4A", "41.3 MB", "Japanese · AAC"])
        let missing = FileImportUICopy.facts(durationMS: nil, format: nil, fileSizeBytes: nil, track: nil)
        #expect(missing.map(\.value) == ["—", "—", "—", "—"])
    }

    @Test("the archive source text uppercases the extension and sizes it")
    func sourceTextFormatting() {
        #expect(FileImportUICopy.sourceText(ext: "m4a", fileSizeBytes: 41_300_000)
            == "M4A · 41.3 MB")
        #expect(FileImportUICopy.sourceText(ext: nil, fileSizeBytes: 41_300_000) == nil)
        #expect(FileImportUICopy.metaSuffix(ext: "mp3", fileSizeBytes: 18_900_000)
            == " · MP3 · 18.9 MB")
        #expect(FileImportUICopy.metaSuffix(ext: nil, fileSizeBytes: nil) == "")
    }

    @Test("counts carry thousands separators")
    func countFormatting() {
        #expect(FileImportUICopy.countText(1204) == "1,204")
        #expect(FileImportUICopy.sentencesSavedText(count: 1204) == "1,204 sentences saved")
        #expect(FileImportUICopy.sentencesSavedText(count: 1) == "1 sentence saved")
        #expect(FileImportUICopy.sentencesSavedText(count: nil) == "Sentences saved —")
    }

    @Test("the progress fraction clamps to 0...1")
    func fractionClamping() {
        #expect(FileImportUICopy.progressFraction(processedMS: 50, totalMS: 100) == 0.5)
        #expect(FileImportUICopy.progressFraction(processedMS: 150, totalMS: 100) == 1)
        #expect(FileImportUICopy.progressFraction(processedMS: -5, totalMS: 100) == 0)
        #expect(FileImportUICopy.progressFraction(processedMS: 50, totalMS: 0) == 0)
    }

    @Test("estimates read in minutes, then seconds")
    func etaFormatting() {
        #expect(FileImportUICopy.etaText(seconds: 180) == "About 3 min left")
        #expect(FileImportUICopy.etaText(seconds: 45) == "About 45 sec left")
    }

    // MARK: - Staging copy

    @Test("the toggle helper follows the toggle and the provider kind")
    func toggleHelperCopy() {
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .appleFast, targetName: "English"
        ) == "Add English translation once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .deepl, targetName: "English"
        ) == "Add English translation with DeepL once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .appleFast, targetName: "German"
        ) == "Add German translation once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .appleFast, targetName: "Ukrainian"
        ) == "Add Ukrainian translation once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .deepl, targetName: "Ukrainian"
        ) == "Add Ukrainian translation with DeepL once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: false, provider: .deepl, targetName: "English"
        ) == "This transcript will be saved in Japanese only. "
            + "You can add a translation later from the archive.")
    }

    @Test("the session pick resolves to the on-device row")
    func sessionProviderMapping() {
        #expect(FileImportUICopy.effectiveProvider(.session) == .appleFast)
        #expect(FileImportUICopy.providerName(.session) == "Apple (NMT)")
        #expect(!FileImportUICopy.isExternal(.session))
        #expect(FileImportUICopy.isExternal(.deepl))
        #expect(FileImportUICopy.natureTag(for: .appleFast) == "On-device")
        #expect(FileImportUICopy.natureTag(for: .deepl) == "External cloud service")
    }

    @Test("the consent block interpolates provider and target")
    func consentBlockCopy() {
        let consent = FileImportUICopy.consentBlock(provider: .deepl, targetName: "English")
        #expect(consent.title == "Translation with DeepL")
        #expect(consent.paragraphs == [
            "DeepL is an external cloud service. After transcription finishes and "
                + "the transcript is saved, each Japanese sentence is sent separately "
                + "to DeepL over the internet and translated into English. "
                + "Sentences are not batched into a single request.",
            "The transcript does not exist yet, so you cannot review it before "
                + "sending starts. The number of sentences is unknown until "
                + "transcription finishes.",
            "By pressing Transcribe, you consent to these requests for this file only."
        ])
    }

    @Test("step subtitles name the model, the archive, and the translation")
    func stepSubtitleCopy() {
        #expect(FileImportUICopy.stepOneSubtitle(model: .haas, modelName: "Haas-ja-v1.0")
            == "Transcribes Japanese speech from the audio track using the "
            + "Balanced (Haas-ja-v1.0) model.")
        #expect(FileImportUICopy.stepTwoSubtitle
            == "Mimidasu saves the transcript to your archive, leaving your original "
            + "audio or video file untouched.")
        #expect(FileImportUICopy.stepThreeSubtitle(
            translateAfter: true, provider: .appleFast, targetName: "English"
        ) == "After the transcript is saved, Mimidasu translates it into English "
            + "on this Mac with Apple (NMT).")
        #expect(FileImportUICopy.stepThreeSubtitle(
            translateAfter: true, provider: .deepl, targetName: "English"
        ) == "After transcription finishes and the transcript is saved, each Japanese "
            + "sentence is sent to DeepL for translation into English.")
        #expect(FileImportUICopy.stepThreeSubtitle(
            translateAfter: false, provider: .appleFast, targetName: "English"
        ) == "Skipped. The transcript will be saved in Japanese only; you can "
            + "translate it later from the archive.")
    }

    // MARK: - Step timeline

    @Test("staging leaves every step pending, the skipped one dimmed")
    func stagingStepStates() {
        #expect(FileImportStepsView.states(jobState: .staged, translateAfter: true)
            == [.pending, .pending, .pending])
        #expect(FileImportStepsView.states(jobState: .preflight, translateAfter: false)
            == [.pending, .pending, .dimmed])
    }

    @Test("the run activates steps in order")
    func runStepStates() {
        #expect(FileImportStepsView.states(jobState: .checkingOut, translateAfter: true)
            == [.active, .pending, .pending])
        #expect(FileImportStepsView.states(jobState: .transcribing, translateAfter: false)
            == [.active, .pending, .dimmed])
        #expect(FileImportStepsView.states(jobState: .cancelling, translateAfter: true)
            == [.active, .pending, .pending])
        #expect(FileImportStepsView.states(jobState: .finalizing, translateAfter: true)
            == [.done, .active, .pending])
        #expect(FileImportStepsView.states(jobState: .prompting, translateAfter: true)
            == [.done, .pending, .pending])
    }

    // MARK: - Run shell

    @Test("each run state wears its tag")
    func runTags() {
        #expect(FileImportUICopy.runTag(for: .checkingOut) == "PREPARING MODEL")
        #expect(FileImportUICopy.runTag(for: .preparing) == "PREPARING AUDIO")
        #expect(FileImportUICopy.runTag(for: .transcribing) == "TRANSCRIBING")
        #expect(FileImportUICopy.runTag(for: .cancelling) == "CANCELLING")
        #expect(FileImportUICopy.runTag(for: .finalizing) == "FINISHING")
        #expect(FileImportUICopy.runTag(for: .prompting) == "TRANSCRIPTION STOPPED")
    }

    @Test("the run brief follows the job state and the saved count")
    func runBriefCopy() {
        let checkingOut = FileImportUICopy.runBrief(
            jobState: .checkingOut, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: nil
        )
        #expect(checkingOut.title == "Preparing the model")
        #expect(checkingOut.body == "Mimidasu is loading Haas-ja-v1.0. Transcription "
            + "will start as soon as the model is ready.")

        // The loop wording holds from the first window: no saved count
        // yet still reads as saved-as-they-finish, never as saved-at-end.
        let early = FileImportUICopy.runBrief(
            jobState: .transcribing, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: nil
        )
        #expect(early.title == "Transcribing ep05.m4a")
        #expect(early.body == "Sentences are saved as they finish. The full transcript "
            + "will open here when transcription ends.")

        let loop = FileImportUICopy.runBrief(
            jobState: .transcribing, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: 128
        )
        #expect(loop.body == "Sentences are saved as they finish. The full transcript "
            + "will open here when transcription ends.")

        let stopping = FileImportUICopy.runBrief(
            jobState: .cancelling, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: nil
        )
        #expect(stopping.title == "Stopping transcription")
        #expect(stopping.body == "Mimidasu will stop as soon as the current window "
            + "finishes. If any sentences have been saved by then, you will choose "
            + "whether to keep them.")

        let stoppingZero = FileImportUICopy.runBrief(
            jobState: .cancelling, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: 0
        )
        #expect(stoppingZero.body == stopping.body)

        let harvest = FileImportUICopy.runBrief(
            jobState: .cancelling, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: 312
        )
        #expect(harvest.title == "Saving the transcript")
        #expect(harvest.body == "Mimidasu is saving the sentences from this run. "
            + "If any sentences are saved, you will choose whether to keep them when "
            + "saving finishes.")

        let prompting = FileImportUICopy.runBrief(
            jobState: .prompting, fileName: "ep05.m4a",
            modelName: "Haas-ja-v1.0", sentencesSaved: 312
        )
        #expect(prompting.title == "Transcription stopped")
        #expect(prompting.body == "Choose what to do with the sentences already saved.")
    }

    private func progress(processedMS: Int, totalMS: Int, saved: Int?, eta: Int?, elapsed: Int) -> FileImportProgress {
        FileImportProgress(
            jobState: .transcribing, processedMS: processedMS, totalMS: totalMS,
            sentencesSaved: saved, etaSeconds: eta, isIndeterminate: false, elapsedSeconds: elapsed
        )
    }

    @Test("the strip readouts follow each run scene")
    func stripReadouts() {
        for stripCase in stripCases {
            let readouts = FileImportUICopy.runStripReadouts(
                jobState: stripCase.jobState, progress: stripCase.progress,
                modelName: "Haas-ja-v1.0"
            )
            #expect(readouts == stripCase.expected)
        }
    }

    @Test("the bar is indeterminate only while preparing the run")
    func indeterminateStates() {
        let snapshot = progress(processedMS: 0, totalMS: 100, saved: nil, eta: nil, elapsed: 0)
        #expect(FileImportUICopy.showsIndeterminate(jobState: .checkingOut, progress: snapshot))
        #expect(FileImportUICopy.showsIndeterminate(jobState: .preparing, progress: snapshot))
        #expect(!FileImportUICopy.showsIndeterminate(jobState: .transcribing, progress: snapshot))
    }

    // MARK: - Prompts

    @Test("the discard prompt counts the persisted sentences")
    func discardPromptCopy() {
        #expect(FileImportUICopy.discardTitle(count: 312) == "Keep the 312 saved sentences?")
        #expect(FileImportUICopy.discardBody(count: 312)
            == "Transcription was cancelled with 312 sentences saved. Keep them as an "
            + "interrupted transcript, or discard them. If you quit the app now, "
            + "the saved sentences will be kept.")
        #expect(FileImportUICopy.keepButtonTitle(count: 312) == "Keep 312 sentences")
        #expect(FileImportUICopy.discardTitle(count: 1) == "Keep the 1 saved sentence?")
        #expect(FileImportUICopy.keepButtonTitle(count: 1) == "Keep 1 sentence")
    }
}

/// The review-round branches of the file-import surface copy: the archive
/// refusal hint under the import lock, the banner pill gate, provider
/// option reasons, the HUD summary, and the second-import confirmation.
/// An extension of the surface suite so the type body stays in budget.
extension FileImportSurfaceTests {

    /// One expected strip readout: the job state and snapshot under
    /// test, plus the exact strip readouts.
    private struct StripCase {
        let jobState: FileImportJobState
        let progress: FileImportProgress?
        let expected: FileImportUICopy.StripReadouts
    }

    /// Every strip scene row: the preparing and transcribing rows plus
    /// the terminal rows, split so each builder stays in budget.
    private var stripCases: [StripCase] {
        stripCasesPreparing() + stripCasesTerminal()
    }

    /// One expected strip readout, emphasized leading by default.
    private func expected(
        _ time: String?, _ leading: String, _ trailing: String?, emphasized: Bool = true
    ) -> FileImportUICopy.StripReadouts {
        FileImportUICopy.StripReadouts(
            time: time, leading: leading, leadingEmphasized: emphasized, trailing: trailing
        )
    }

    private func stripCasesPreparing() -> [StripCase] {
        let preparing = progress(processedMS: 0, totalMS: 0, saved: nil, eta: nil, elapsed: 4)
        let halfway = progress(processedMS: 728_000, totalMS: 1_720_000, saved: nil, eta: nil, elapsed: 168)
        let savedHalfway = progress(processedMS: 728_000, totalMS: 1_720_000, saved: 128, eta: 180, elapsed: 168)
        let noTotal = progress(processedMS: 0, totalMS: 0, saved: nil, eta: nil, elapsed: 168)
        return [
            StripCase(jobState: .checkingOut, progress: nil,
                      expected: expected(nil, "Loading Haas-ja-v1.0", "No progress yet", emphasized: false)),
            StripCase(jobState: .preparing, progress: preparing,
                      expected: expected("Elapsed 0:04", "Sentences saved —", nil, emphasized: false)),
            StripCase(jobState: .transcribing, progress: savedHalfway,
                      expected: expected("12:08 / 28:40", "42%", "128 sentences saved · About 3 min left")),
            StripCase(jobState: .transcribing, progress: halfway,
                      expected: expected("12:08 / 28:40", "42%", "Sentences saved —")),
            StripCase(jobState: .transcribing, progress: noTotal,
                      expected: expected("Elapsed 2:48", "0%", "Sentences saved —"))
        ]
    }

    private func stripCasesTerminal() -> [StripCase] {
        let savedNoTotal = progress(processedMS: 0, totalMS: 0, saved: 312, eta: nil, elapsed: 171)
        let drained = progress(processedMS: 1_720_000, totalMS: 1_720_000, saved: 312, eta: nil, elapsed: 171)
        let zeroNoTotal = progress(processedMS: 0, totalMS: 0, saved: 0, eta: nil, elapsed: 12)
        let zeroHalfway = progress(processedMS: 728_000, totalMS: 1_720_000, saved: 0, eta: nil, elapsed: 168)
        let quitting = "Quitting now keeps these sentences."
        return [
            StripCase(jobState: .cancelling, progress: savedNoTotal,
                      expected: expected("Elapsed 2:51", "312 sentences saved", quitting)),
            StripCase(jobState: .cancelling, progress: drained,
                      expected: expected("28:40 / 28:40", "312 sentences saved", quitting)),
            StripCase(jobState: .cancelling, progress: zeroNoTotal,
                      expected: expected("Elapsed 0:12", "Sentences saved —", nil, emphasized: false)),
            StripCase(jobState: .cancelling, progress: zeroHalfway,
                      expected: expected("Elapsed 2:48", "42%", "Sentences saved —")),
            StripCase(jobState: .finalizing, progress: drained,
                      expected: expected("28:40 / 28:40", "312 sentences saved", quitting)),
            StripCase(jobState: .finalizing, progress: zeroNoTotal,
                      expected: expected("Elapsed 0:12", "Sentences saved —", nil, emphasized: false)),
            StripCase(jobState: .prompting, progress: drained,
                      expected: expected("28:40 / 28:40", "312 sentences saved", "Keep or Discard")),
            StripCase(jobState: .prompting, progress: savedNoTotal,
                      expected: expected(nil, "312 sentences saved", "Keep or Discard"))
        ]
    }

    @Test("the archive refusal hint names the import while locked")
    func openRefusalHintCopy() {
        #expect(ArchiveWindowView.openRefusalHintText(importLocked: true)
            == "Unavailable during audio import.")
        #expect(ArchiveWindowView.openRefusalHintText(importLocked: false)
            == "**Live session in progress** — stop the session to open transcripts.")
    }

    @Test("the Open button's help follows the import lock")
    func openButtonHelp() {
        #expect(ArchiveSessionRow.openHelp(canOpen: true, importLocked: false)
            == "Open this transcript")
        #expect(ArchiveSessionRow.openHelp(canOpen: true, importLocked: true)
            == "Open this transcript")
        #expect(ArchiveSessionRow.openHelp(canOpen: false, importLocked: true)
            == "Unavailable during audio import.")
        #expect(ArchiveSessionRow.openHelp(canOpen: false, importLocked: false)
            == "Stop the session to open transcripts")
    }

    @Test("the banner pill shows only for interrupted audio records")
    func bannerInterruptedPillGate() {
        #expect(ArchiveBannerView.showsInterruptedPill(status: .interrupted, isFileImport: true))
        #expect(!ArchiveBannerView.showsInterruptedPill(status: .interrupted, isFileImport: false))
        #expect(!ArchiveBannerView.showsInterruptedPill(status: .complete, isFileImport: true))
        #expect(!ArchiveBannerView.showsInterruptedPill(status: .complete, isFileImport: false))
    }

    @Test("an unconfigured external option carries its reason in the label")
    func providerOptionReasonSuffixes() {
        let configured = RetranslateOption(engine: .deepl, isSelectable: true, isConfigured: true)
        let unconfigured = RetranslateOption(engine: .deepl, isSelectable: false, isConfigured: false)
        let onDevice = RetranslateOption(engine: .appleFast, isSelectable: true, isConfigured: true)
        #expect(FileImportUICopy.providerOptionReasonSuffix(configured) == "")
        #expect(FileImportUICopy.providerOptionReasonSuffix(unconfigured) == " — Not configured")
        #expect(FileImportUICopy.providerOptionReasonSuffix(onDevice) == "")
    }

    @Test("the HUD summary carries tag, clamped percent, and saved count")
    func hudSummaryText() {
        let running = progress(processedMS: 728_000, totalMS: 1_720_000, saved: 128, eta: nil, elapsed: 168)
        #expect(FileImportUICopy.hudSummary(jobState: .transcribing, progress: running)
            == "TRANSCRIBING · 42% · 128 sentences saved")

        let overrun = progress(processedMS: 9_999_999, totalMS: 1_720_000, saved: nil, eta: nil, elapsed: 168)
        #expect(FileImportUICopy.hudSummary(jobState: .transcribing, progress: overrun)
            == "TRANSCRIBING · 100%")

        #expect(FileImportUICopy.hudSummary(jobState: .checkingOut, progress: nil)
            == "PREPARING MODEL")
        #expect(FileImportUICopy.hudSummary(
            jobState: .preparing,
            progress: progress(processedMS: 5, totalMS: 100, saved: nil, eta: nil, elapsed: 4)
        ) == "PREPARING AUDIO")
        #expect(FileImportUICopy.hudSummary(jobState: .staged, progress: nil)
            == "Audio file · ready to review")
        #expect(FileImportUICopy.hudSummary(jobState: .preflight, progress: nil)
            == "Checking the file")

        let zeroSaved = progress(
            processedMS: 728_000, totalMS: 1_720_000, saved: 0, eta: nil, elapsed: 168
        )
        #expect(FileImportUICopy.hudSummary(jobState: .transcribing, progress: zeroSaved)
            == "TRANSCRIBING · 42%")
    }

    @Test("the HUD names the staged probe and confirmation sub-states")
    func hudStagedSubstates() {
        #expect(FileImportUICopy.hudSummary(
            jobState: .staged, progress: nil, isProbing: true
        ) == "Audio file · checking file…")
        #expect(FileImportUICopy.hudSummary(
            jobState: .staged, progress: nil, probeFailed: true
        ) == "Audio file · couldn’t read this file")
        #expect(FileImportUICopy.hudSummary(
            jobState: .staged, progress: nil, isProbing: true, probeFailed: true
        ) == "Audio file · couldn’t read this file")
        #expect(FileImportUICopy.hudSummary(
            jobState: .staged, progress: nil, phase2Pending: true
        ) == "Audio file · confirm before transcribing")
        #expect(FileImportUICopy.hudSummary(
            jobState: .staged, progress: nil, probeFailed: true, phase2Pending: true
        ) == "Audio file · confirm before transcribing")
        #expect(FileImportUICopy.hudSummary(
            jobState: .staged, progress: nil,
            isProbing: false, probeFailed: false, phase2Pending: false
        ) == "Audio file · ready to review")
    }

    @Test("the empty-pane staging gate folds every entry refusal")
    func emptyPaneStagingGate() {
        var gate = EmptyPaneStagingGate(
            paneIsEmpty: true,
            hasOpenArchive: false,
            isStaging: false,
            isLiveOrStopping: false,
            isCheckingModel: false,
            hasAvailableModel: true,
            awaitsProviderDisclosure: false
        )
        #expect(gate.isOpen)
        gate.paneIsEmpty = false
        #expect(!gate.isOpen)
        gate.paneIsEmpty = true
        gate.hasOpenArchive = true
        #expect(!gate.isOpen)
        gate.hasOpenArchive = false
        gate.isStaging = true
        #expect(!gate.isOpen)
        gate.isStaging = false
        gate.isLiveOrStopping = true
        #expect(!gate.isOpen)
        gate.isLiveOrStopping = false
        gate.isCheckingModel = true
        #expect(!gate.isOpen)
        gate.isCheckingModel = false
        gate.hasAvailableModel = false
        #expect(!gate.isOpen)
        gate.hasAvailableModel = true
        gate.awaitsProviderDisclosure = true
        #expect(!gate.isOpen)
    }

    @Test("a filtered high-fidelity pick displays the fallback engine")
    func filteredHighFidelityDisplay() {
        var filtered = RetranslatePlanFixture()
        filtered.surface = .archive
        filtered.selection = .appleHighFidelity
        filtered.highFidelityOffered = false
        let filteredEngine = filtered.plan().displayedEngine
        #expect(filteredEngine == .appleFast)
        #expect(FileImportUICopy.providerName(filteredEngine) == "Apple (NMT)")
        #expect(FileImportUICopy.stepThreeSubtitle(
            translateAfter: true, provider: filteredEngine, targetName: "English"
        ) == "After the transcript is saved, Mimidasu translates it into English "
            + "on this Mac with Apple (NMT).")

        var offered = RetranslatePlanFixture()
        offered.surface = .archive
        offered.selection = .appleHighFidelity
        offered.highFidelityOffered = true
        let offeredEngine = offered.plan().displayedEngine
        #expect(offeredEngine == .appleHighFidelity)
        #expect(FileImportUICopy.providerName(offeredEngine) == "Apple Intelligence")
    }

    @Test("the second-import confirmation names the staged file")
    func phase2PromptCopy() {
        #expect(FileImportUICopy.phase2Title(fileName: "shinjuku-ep05.m4a")
            == "Stop the current translation and transcribe “shinjuku-ep05.m4a”?")
        #expect(FileImportUICopy.phase2Body
            == "Another transcript is still being translated. Stopping it keeps the "
            + "translations already finished; the sentence being translated may "
            + "still finish and be saved. You can translate the remaining "
            + "sentences later from the archive.")
    }

    @Test("finalizing copy promises no outcome for any saved count")
    func finalizingBriefCopy() {
        for saved in [nil, 0, 312] as [Int?] {
            let brief = FileImportUICopy.runBrief(
                jobState: .finalizing, fileName: "ep05.m4a",
                modelName: "Haas-ja-v1.0", sentencesSaved: saved
            )
            #expect(brief.title == "Finishing up")
            #expect(brief.body == "Mimidasu is finishing this import. The result "
                + "will appear here in a moment.")
        }
    }

    private func staging(
        failureReason: FileProbeFailure?,
        probeFailure: FileProbeFailure?,
        swapRejection: FileProbeFailure?
    ) -> StagedImportState {
        StagedImportState(
            probeOutcome: probeFailure.map { failure in FileProbeOutcome.failed(failure) },
            isProbing: false,
            picks: FileImportPicks(
                modelChoice: .haas, translateAfter: true,
                targetLang: "en", provider: .appleFast
            ),
            control: .staging,
            progress: nil,
            noticeTitle: nil,
            noticeBody: nil,
            phase2Running: false,
            failureReason: failureReason,
            fileName: "ep05.m4a",
            trackReadout: nil,
            formatReadout: nil,
            durationMS: nil,
            fileSizeBytes: nil,
            swapRejection: swapRejection
        )
    }

    @Test("a swap rejection outranks the recorded and probe failures")
    func failurePreference() {
        let swapWins = staging(
            failureReason: .unreadable, probeFailure: .emptyFile, swapRejection: .noAudioTrack
        )
        #expect(FileImportProbeErrorView.failure(for: swapWins) == .noAudioTrack)

        let recordedWins = staging(
            failureReason: .unreadable, probeFailure: .emptyFile, swapRejection: nil
        )
        #expect(FileImportProbeErrorView.failure(for: recordedWins) == .unreadable)

        let probeOnly = staging(
            failureReason: nil, probeFailure: .emptyFile, swapRejection: nil
        )
        #expect(FileImportProbeErrorView.failure(for: probeOnly) == .emptyFile)

        let none = staging(failureReason: nil, probeFailure: nil, swapRejection: nil)
        #expect(FileImportProbeErrorView.failure(for: none) == nil)
    }

    @Test("the strip tone and glyph follow the run state and saved count")
    func runToneAndGlyph() {
        #expect(FileImportUICopy.runStripTone(jobState: .checkingOut) == .calm)
        #expect(FileImportUICopy.runStripTone(jobState: .preparing) == .calm)
        #expect(FileImportUICopy.runStripTone(jobState: .transcribing) == .coral)
        #expect(FileImportUICopy.runStripTone(jobState: .cancelling) == .amber)
        #expect(FileImportUICopy.runStripTone(jobState: .finalizing) == .green)
        #expect(FileImportUICopy.runStripTone(jobState: .prompting) == .amber)
        #expect(FileImportUICopy.runGlyphKind(jobState: .checkingOut, sentencesSaved: nil) == .calm)
        #expect(FileImportUICopy.runGlyphKind(jobState: .preparing, sentencesSaved: nil) == .calm)
        #expect(FileImportUICopy.runGlyphKind(jobState: .transcribing, sentencesSaved: nil) == .coral)
        #expect(FileImportUICopy.runGlyphKind(jobState: .cancelling, sentencesSaved: nil) == .amber)
        #expect(FileImportUICopy.runGlyphKind(jobState: .cancelling, sentencesSaved: 0) == .amber)
        #expect(FileImportUICopy.runGlyphKind(jobState: .cancelling, sentencesSaved: 312) == .green)
        #expect(FileImportUICopy.runGlyphKind(jobState: .finalizing, sentencesSaved: nil) == .green)
        #expect(FileImportUICopy.runGlyphKind(jobState: .prompting, sentencesSaved: 312) == .amber)
        #expect(FileImportUICopy.runGlyphIcon(jobState: .prompting) == "info.circle")
        #expect(FileImportUICopy.runGlyphIcon(jobState: .transcribing) == "waveform")
    }
}
