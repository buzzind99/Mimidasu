@testable import Mimidasu
import Testing

/// Tests the file-import UI's pure copy and state mappings: the probe
/// failure table, the duration/size/count spellings, the step timeline,
/// the run rail's tags and readouts, and the two prompts' wording.
@Suite("File import surface copy and mapping", Tier2Trait())
struct FileImportSurfaceTests {

    /// One expected probe-failure rendering in the table below.
    private struct FailureExpectation {
        let failure: FileProbeFailure
        let title: String
        let body: String
    }

    // MARK: - Probe failures

    @Test("unsupported container interpolates the extension")
    func unsupportedContainerCopy() {
        let copy = FileImportUICopy.failureCopy(for: .unsupportedContainer(ext: "mkv"))
        #expect(copy.title == "Unsupported file format")
        #expect(copy.body == "Mimidasu can’t read .mkv files. Convert the file to a "
            + "supported format such as MP4, M4A, or MP3, then choose it again.")
    }

    @Test("unsupported container without an extension names the file")
    func unsupportedContainerWithoutExtCopy() {
        let copy = FileImportUICopy.failureCopy(for: .unsupportedContainer(ext: nil))
        #expect(copy.title == "Unsupported file format")
        #expect(copy.body == "Mimidasu can’t read this file. Convert the file to a "
            + "supported format such as MP4, M4A, or MP3, then choose it again.")
    }

    @Test("each remaining probe failure reads its own reason")
    func otherFailureCopy() {
        let cases: [FailureExpectation] = [
            FailureExpectation(
                failure: .undecodableCodec, title: "Unsupported audio format",
                body: "The audio in this file uses a format Mimidasu can’t decode. "
                    + "Convert the file to MP4, M4A, or MP3, then try again."
            ),
            FailureExpectation(
                failure: .noAudioTrack, title: "No audio track",
                body: "This file doesn’t contain an audio track to transcribe."
            ),
            FailureExpectation(
                failure: .protectedContent, title: "Protected file",
                body: "This file is protected and can’t be read. Choose an unprotected copy "
                    + "of the file, then try again."
            ),
            FailureExpectation(
                failure: .overDurationCap, title: "File too long",
                body: "This file is longer than the 6-hour limit. Split it into shorter "
                    + "files and import each part."
            ),
            FailureExpectation(
                failure: .durationUnknown, title: "Duration unavailable",
                body: "Mimidasu can’t determine how long this file is, so it can’t be "
                    + "imported. Re-export the file, then try again."
            ),
            FailureExpectation(
                failure: .emptyFile, title: "File is empty",
                body: "This file contains no data."
            ),
            FailureExpectation(
                failure: .unreadable, title: "Couldn’t read file",
                body: "Mimidasu can’t read this file. Check that it still exists and that you "
                    + "have permission to open it, then try again."
            ),
            FailureExpectation(
                failure: .directory, title: "Folders can’t be imported",
                body: "Choose a single audio or video file instead."
            ),
            FailureExpectation(
                failure: .japaneseTrackUndecodable, title: "Japanese audio can’t be decoded",
                body: "The Japanese audio track in this file uses a format Mimidasu can’t "
                    + "decode. Convert the file to MP4, M4A, or MP3, then try again."
            )
        ]
        for expected in cases {
            let copy = FileImportUICopy.failureCopy(for: expected.failure)
            #expect(copy.title == expected.title)
            #expect(copy.body == expected.body)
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
        ) == "Add an English translation once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .deepl, targetName: "English"
        ) == "Add an English translation with DeepL once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .appleFast, targetName: "German"
        ) == "Add a German translation once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .appleFast, targetName: "Ukrainian"
        ) == "Add a Ukrainian translation once the transcript is saved.")
        #expect(FileImportUICopy.toggleHelper(
            translateAfter: true, provider: .deepl, targetName: "Ukrainian"
        ) == "Add a Ukrainian translation with DeepL once the transcript is saved.")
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
        #expect(FileImportUICopy.stepOneSubtitle(model: .haas)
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

    // MARK: - Run rail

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

    private func progress(
        processedMS: Int, totalMS: Int, saved: Int?, eta: Int?, elapsed: Int
    ) -> FileImportProgress {
        FileImportProgress(
            jobState: .transcribing, processedMS: processedMS, totalMS: totalMS,
            sentencesSaved: saved, etaSeconds: eta,
            isIndeterminate: false, elapsedSeconds: elapsed
        )
    }

    @Test("transcribing readouts clamp the processed pair and add the estimate")
    func transcribingReadouts() {
        let snapshot = progress(processedMS: 728_000, totalMS: 1_720_000, saved: 128, eta: 180, elapsed: 168)
        let readouts = FileImportUICopy.runReadouts(
            jobState: .transcribing, progress: snapshot, modelName: "Haas-ja-v1.0"
        )
        #expect(readouts.left == "12:08 / 28:40 · 42%")
        #expect(readouts.right == "128 sentences saved · About 3 min left")

        let unharvested = progress(processedMS: 728_000, totalMS: 1_720_000, saved: nil, eta: nil, elapsed: 168)
        let batchReadouts = FileImportUICopy.runReadouts(
            jobState: .transcribing, progress: unharvested, modelName: "Haas-ja-v1.0"
        )
        #expect(batchReadouts.right == "Sentences saved —")
    }

    @Test("preparing and cancelling readouts follow the harvest")
    func preparingAndCancellingReadouts() {
        let preparing = FileImportUICopy.runReadouts(
            jobState: .preparing,
            progress: progress(processedMS: 0, totalMS: 0, saved: nil, eta: nil, elapsed: 4),
            modelName: "Haas-ja-v1.0"
        )
        #expect(preparing.left == "Elapsed 0:04")
        #expect(preparing.right == "Sentences saved —")

        let harvest = FileImportUICopy.runReadouts(
            jobState: .cancelling,
            progress: progress(processedMS: 0, totalMS: 0, saved: 312, eta: nil, elapsed: 171),
            modelName: "Haas-ja-v1.0"
        )
        #expect(harvest.left == "312 sentences saved")
        #expect(harvest.right == "Quitting now keeps these sentences.")

        let loading = FileImportUICopy.runReadouts(
            jobState: .checkingOut, progress: nil, modelName: "Haas-ja-v1.0"
        )
        #expect(loading.left == "Loading Haas-ja-v1.0")
        #expect(loading.right == "No progress yet")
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

    // MARK: - Review-round branches
}
