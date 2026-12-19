import Foundation
@testable import Mimidasu
import Testing

// The review-round branches of the file-import surface copy: the archive
// refusal hint under the import lock, the banner pill gate, provider
// option reasons, the HUD summary, and the second-import confirmation.

@Suite("FileImportSurface run", Tier2Trait())
struct FileImportSurfaceRunTests {

    private func progress(
        processedMS: Int, totalMS: Int, saved: Int?, eta: Int?, elapsed: Int
    ) -> FileImportProgress {
        FileImportProgress(
            jobState: .transcribing, processedMS: processedMS, totalMS: totalMS,
            sentencesSaved: saved, etaSeconds: eta,
            isIndeterminate: false, elapsedSeconds: elapsed
        )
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

    @Test("the indefinite article follows the sound of the target name")
    func articleSelection() {
        #expect(FileImportUICopy.article(for: "English") == "an")
        #expect(FileImportUICopy.article(for: "Arabic") == "an")
        #expect(FileImportUICopy.article(for: "Italian") == "an")
        #expect(FileImportUICopy.article(for: "German") == "a")
        #expect(FileImportUICopy.article(for: "French") == "a")
        #expect(FileImportUICopy.article(for: "Spanish") == "a")
        #expect(FileImportUICopy.article(for: "Ukrainian") == "a")
        #expect(FileImportUICopy.article(for: "ukrainian") == "a")
        #expect(FileImportUICopy.article(for: "") == "a")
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

    @Test("cancelling and finalizing with nothing saved promise no keep-on-quit")
    func zeroSavedReadouts() {
        let zero = progress(processedMS: 0, totalMS: 0, saved: 0, eta: nil, elapsed: 12)
        let cancelling = FileImportUICopy.runReadouts(
            jobState: .cancelling, progress: zero, modelName: "Haas-ja-v1.0"
        )
        #expect(cancelling.left == "Elapsed 0:12")
        #expect(cancelling.right == "Sentences saved —")

        let finalizing = FileImportUICopy.runReadouts(
            jobState: .finalizing, progress: zero, modelName: "Haas-ja-v1.0"
        )
        #expect(finalizing.left == "Elapsed 0:12")
        #expect(finalizing.right == "Sentences saved —")

        let unknown = progress(processedMS: 0, totalMS: 0, saved: nil, eta: nil, elapsed: 12)
        let finalizingUnknown = FileImportUICopy.runReadouts(
            jobState: .finalizing, progress: unknown, modelName: "Haas-ja-v1.0"
        )
        #expect(finalizingUnknown.left == "Elapsed 0:12")
        #expect(finalizingUnknown.right == "Sentences saved —")

        let kept = progress(processedMS: 0, totalMS: 0, saved: 312, eta: nil, elapsed: 171)
        let finalizingKept = FileImportUICopy.runReadouts(
            jobState: .finalizing, progress: kept, modelName: "Haas-ja-v1.0"
        )
        #expect(finalizingKept.left == "312 sentences saved")
        #expect(finalizingKept.right == "Quitting now keeps these sentences.")
    }

    private func staging(
        failureReason: FileProbeFailure?,
        probeFailure: FileProbeFailure?,
        swapRejection: FileProbeFailure?
    ) -> FileImportStaging {
        FileImportStaging(
            probeOutcome: probeFailure.map { failure in FileProbeOutcome.failed(failure) },
            isProbing: false,
            picks: FileImportPicks(
                modelChoice: .haas, translateAfter: true,
                targetLang: "en", provider: .appleFast
            ),
            jobState: .staged,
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
}
