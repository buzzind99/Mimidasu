import Foundation
@testable import Mimidasu
import Testing

// The review-round branches of the file-import surface copy: the archive
// refusal hint under the import lock, the banner pill gate, provider
// option reasons, the HUD summary, and the second-import confirmation.

@Suite("FileImportSurface run")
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
        #expect(FileImportUICopy.hudSummary(jobState: .staged, progress: nil) == nil)
        #expect(FileImportUICopy.hudSummary(jobState: .preflight, progress: nil) == nil)
        #expect(FileImportUICopy.hudSummary(jobState: .done, progress: nil) == nil)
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
}
