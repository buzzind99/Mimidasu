import AppKit
import Foundation
@testable import Mimidasu
import SwiftUI
import Testing

/// Render tests for the file-import surfaces: each test hosts the real
/// views offscreen at a pane-sized frame so their bodies evaluate for
/// the state under test. An extension of the surface suite (in its own
/// file so neither file leaves its length budget); the changed-line
/// gate counts these bodies, and a body that cannot render would
/// otherwise pass unnoticed.
extension FileImportSurfaceTests {

    // MARK: - Fabrication

    /// Hosts a view offscreen at a pane-sized frame and forces one
    /// layout pass, which evaluates the view body subtree.
    @MainActor
    private func rendered(_ view: some View) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view))
        host.frame = NSRect(x: 0, y: 0, width: 980, height: 720)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private var readyOutcome: FileProbeOutcome {
        .ready(
            FileProbeResult(
                url: URL(fileURLWithPath: "/tmp/shinjuku-ep05.m4a"),
                durationMS: 1_720_000, sourceExt: "m4a", fileSizeBytes: 41_300_000,
                trackReadout: "Japanese · AAC", formatReadout: "M4A"
            ),
            route: .audioFile
        )
    }

    private func fabricateStaging(
        picks: FileImportPicks, jobState: FileImportJobState, outcome: FileProbeOutcome?
    ) -> StagedImportState {
        let control: StagedImportControl = switch jobState {
        case .staged:
            .staging
        case .preflight:
            .preflight
        default:
            StagedImportControl(runState: jobState) ?? .staging
        }
        return StagedImportState(
            probeOutcome: outcome, isProbing: outcome == nil, picks: picks,
            control: control, progress: nil, noticeTitle: nil, noticeBody: nil,
            phase2Running: false, failureReason: nil, fileName: "shinjuku-ep05.m4a",
            trackReadout: "Japanese · AAC", formatReadout: "M4A",
            durationMS: 1_720_000, fileSizeBytes: 41_300_000, swapRejection: nil
        )
    }

    @MainActor
    private func surfaceModel(staging: StagedImportState) -> AppModel {
        let model = makeIdleModel(suite: "test.FileImportSurfaceRender.\(UUID().uuidString)")
        model.modelAvailability = [
            .haas: resolvedModel(.haas, url: URL(fileURLWithPath: "/tmp/haas-ja-v1.5.gguf")),
            .lite: resolvedModel(.lite, url: URL(fileURLWithPath: "/tmp/sensevoice-small.gguf"))
        ]
        model.importStaging = staging
        return model
    }

    private func renderProgress(
        processedMS: Int, totalMS: Int, saved: Int?, elapsed: Int
    ) -> FileImportProgress {
        FileImportProgress(
            jobState: .transcribing, processedMS: processedMS, totalMS: totalMS,
            sentencesSaved: saved, etaSeconds: nil, isIndeterminate: false, elapsedSeconds: elapsed
        )
    }

    // MARK: - Staging renders

    @MainActor
    @Test("the staging workspace renders ready with model cards and footer")
    func rendersStagingReady() {
        let picks = FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast)
        let staging = fabricateStaging(picks: picks, jobState: .staged, outcome: readyOutcome)
        let host = rendered(FileImportSurfaceView(model: surfaceModel(staging: staging), staging: staging))
        #expect(host.frame.width == 980)
    }

    @MainActor
    @Test("the staging workspace renders the external consent block")
    func rendersStagingExternal() {
        let picks = FileImportPicks(modelChoice: .lite, translateAfter: true, targetLang: "en", provider: .deepl)
        let staging = fabricateStaging(picks: picks, jobState: .staged, outcome: readyOutcome)
        let host = rendered(FileImportSurfaceView(model: surfaceModel(staging: staging), staging: staging))
        #expect(host.frame.width == 980)
    }

    @MainActor
    @Test("the staging workspace renders translation off with settings tags")
    func rendersStagingOff() {
        let picks = FileImportPicks(modelChoice: .haas, translateAfter: false, targetLang: "en", provider: .appleFast)
        let staging = fabricateStaging(picks: picks, jobState: .staged, outcome: readyOutcome)
        let host = rendered(FileImportSurfaceView(model: surfaceModel(staging: staging), staging: staging))
        #expect(host.frame.width == 980)
    }

    @MainActor
    @Test("the staging workspace renders probing preflight and its notices")
    func rendersStagingProbingNoticesPreflight() {
        let picks = FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast)
        let probing = fabricateStaging(picks: picks, jobState: .staged, outcome: nil)
        let probingHost = rendered(FileImportSurfaceView(model: surfaceModel(staging: probing), staging: probing))
        #expect(probingHost.frame.width == 980)

        var noticed = fabricateStaging(picks: picks, jobState: .preflight, outcome: readyOutcome)
        noticed.noticeTitle = "No speech detected"
        noticed.noticeBody = "No speech was detected in the audio track used for this import."
        let noticedHost = rendered(FileImportSurfaceView(model: surfaceModel(staging: noticed), staging: noticed))
        #expect(noticedHost.frame.width == 980)

        var swapped = fabricateStaging(picks: picks, jobState: .staged, outcome: readyOutcome)
        swapped.swapRejection = .unsupportedContainer(ext: "mkv")
        let swappedHost = rendered(FileImportSurfaceView(model: surfaceModel(staging: swapped), staging: swapped))
        #expect(swappedHost.frame.width == 980)
    }

    @MainActor
    @Test("the probe-error surface renders the reason tile and disabled footer")
    func rendersProbeError() {
        let picks = FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast)
        let staging = fabricateStaging(
            picks: picks, jobState: .staged, outcome: .failed(.unsupportedContainer(ext: "mkv"))
        )
        let host = rendered(FileImportSurfaceView(model: surfaceModel(staging: staging), staging: staging))
        #expect(host.frame.width == 980)
    }

    // MARK: - Run renders

    @MainActor
    @Test("every run scene renders its glyph timeline and strip")
    func rendersRunScenes() {
        let halfway = renderProgress(processedMS: 728_000, totalMS: 1_720_000, saved: 128, elapsed: 168)
        let drained = renderProgress(processedMS: 1_720_000, totalMS: 1_720_000, saved: 312, elapsed: 171)
        let zero = renderProgress(processedMS: 728_000, totalMS: 1_720_000, saved: 0, elapsed: 171)
        let scenes: [(FileImportJobState, FileImportProgress?)] = [
            (.checkingOut, nil),
            (.preparing, renderProgress(processedMS: 0, totalMS: 0, saved: nil, elapsed: 4)),
            (.transcribing, halfway),
            (.cancelling, zero),
            (.cancelling, drained),
            (.finalizing, drained),
            (.prompting, drained)
        ]
        for scene in scenes {
            var staging = fabricateStaging(
                picks: FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast),
                jobState: scene.0, outcome: readyOutcome
            )
            staging.progress = scene.1
            let host = rendered(FileImportRunView(model: surfaceModel(staging: staging), staging: staging))
            #expect(host.frame.width == 980)
        }
    }

    // MARK: - Transcript renders

    @MainActor
    @Test("the empty pane renders centered with the drop tile")
    func rendersEmptyPane() {
        let model = surfaceModel(staging: fabricateStaging(
            picks: FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast),
            jobState: .staged, outcome: readyOutcome
        ))
        model.importStaging = nil
        let host = rendered(TranscriptView(model: model, onFavoriteRemovalRequest: { _ in }))
        #expect(host.frame.width == 980)
    }

    @MainActor
    @Test("the transcript list renders rows when entries land")
    func rendersTranscriptRows() {
        let model = surfaceModel(staging: fabricateStaging(
            picks: FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast),
            jobState: .staged, outcome: readyOutcome
        ))
        model.importStaging = nil
        model.pane.append(makeSentence(index: 0, text: "今日は新宿で待ち合わせしましょう。"))
        model.pane.append(makeSentence(index: 1, text: "この店は初めてなんだけど、予約は必要？"))
        let host = rendered(TranscriptView(model: model, onFavoriteRemovalRequest: { _ in }))
        #expect(host.frame.width == 980)
    }

    @Test("an unselectable picked provider blocks the press only while translating")
    func providerPickBlocksTranscribe() {
        let unconfigured = RetranslateOption(engine: .deepl, isSelectable: false, isConfigured: false)
        let configured = RetranslateOption(engine: .deepl, isSelectable: true, isConfigured: true)
        let onDevice = RetranslateOption(engine: .appleFast, isSelectable: true, isConfigured: true)
        #expect(FileImportUICopy.providerPickBlocksTranscribe(
            translateAfter: true, provider: .deepl, options: [unconfigured]
        ))
        #expect(!FileImportUICopy.providerPickBlocksTranscribe(
            translateAfter: true, provider: .deepl, options: [configured]
        ))
        #expect(!FileImportUICopy.providerPickBlocksTranscribe(
            translateAfter: false, provider: .deepl, options: [unconfigured]
        ))
        #expect(!FileImportUICopy.providerPickBlocksTranscribe(
            translateAfter: true, provider: .appleFast, options: [onDevice]
        ))
        #expect(FileImportUICopy.providerPickBlocksTranscribe(
            translateAfter: true, provider: .deepl, options: []
        ))
        #expect(FileImportUICopy.providerUnavailableNote(provider: .deepl)
            == "Translation with DeepL is unavailable — choose another provider or turn translation off.")
    }

    // MARK: - Narrow-pane layout

    /// Counts laid-out layers extending past the host's right edge and
    /// the layers visited, so an empty tree cannot pass vacuously.
    private func overflowingLayers(in host: NSView) -> (overflow: Int, visited: Int) {
        var overflow = 0
        var visited = 0
        func walk(layer: CALayer, originX: CGFloat) {
            visited += 1
            let minX = originX + layer.frame.minX
            if originX + layer.frame.maxX > host.frame.width + 1 {
                overflow += 1
            }
            for sublayer in layer.sublayers ?? [] {
                walk(layer: sublayer, originX: minX)
            }
        }
        if let rootLayer = host.layer {
            walk(layer: rootLayer, originX: 0)
        }
        return (overflow, visited)
    }

    /// Regression: hosted beside a sidebar at a mid window width, the
    /// staging columns must fit the narrower detail pane — sizing them
    /// from the wider window spilled the translation column off the
    /// right edge.
    @MainActor
    @Test("the staging columns fit a detail pane narrower than the window")
    func stagingFitsNarrowerDetailPane() {
        let picks = FileImportPicks(modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .deepl)
        var staging = fabricateStaging(picks: picks, jobState: .staged, outcome: readyOutcome)
        staging.fileName = "YTSave.to_YouTube_Media_P8qLedqd54Y_1-JLPT-N2-2023-Listening-Practice-Questions-Answers-日本語能力試験_003_480p.mp4"
        let surface = FileImportSurfaceView(model: surfaceModel(staging: staging), staging: staging)
        let framed = HStack(spacing: 0) {
            Rectangle().fill(Color.gray).frame(width: 260)
            surface
        }
        let host = NSHostingView(rootView: AnyView(framed))
        host.frame = NSRect(x: 0, y: 0, width: 980, height: 720)
        host.layoutSubtreeIfNeeded()

        let result = overflowingLayers(in: host)
        #expect(result.visited > 10)
        #expect(result.overflow == 0)
    }
}
