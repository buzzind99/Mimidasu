import Foundation
@testable import Mimidasu
import Testing

/// The stop-confirmation policy `AppModel.shouldConfirmStop`: a non-empty
/// transcript in a live-ish phase with a store that can persist the result
/// prompts; empty transcripts, cancel-during-start, stopping, idle-ish
/// phases, and an unavailable store stop directly. Pure policy — the alert
/// presentation is the window's (UI) side.
@MainActor
@Suite("AppModel stop confirmation")
struct AppModelStopConfirmationTests {

    private let livePhases: [SessionPhase] = [.running, .paused, .sourceLost]
    private let quietPhases: [SessionPhase] = [.needsModel, .idle, .starting, .stopping, .failed("boom")]

    private func makeModel(store: ArchiveStore = isolatedArchive()) async -> AppModel {
        let model = AppModel(
            favorites: isolatedFavorites(), archive: store,
            initialModelResolve: { _ in nil }
        )
        await model.initialModelCheck?.value
        return model
    }

    private func entry(_ text: String) -> SessionEntry {
        SessionEntry(
            sentence: Sentence(index: 0, startS: 0, endS: 1.5, lang: "ja", text: text)
        )
    }

    @Test("a live-ish session with rows and a healthy store prompts")
    func liveNonEmptyPrompts() async {
        let model = await makeModel()
        #expect(model.archiveAvailable, "the healthy store reads as available")
        #expect(!model.liveRecording.isFailed)
        model.pane.append(entry("こんにちは").sentence)

        for phase in livePhases {
            model.phase = phase
            #expect(model.shouldConfirmStop, "phase \(phase) must prompt")
        }
    }

    @Test("an empty transcript never prompts")
    func emptyTranscriptNeverPrompts() async {
        let model = await makeModel()
        model.pane.beginLiveSession()

        for phase in livePhases {
            model.phase = phase
            #expect(!model.shouldConfirmStop)
        }
    }

    @Test("quiet phases never prompt even with rows")
    func quietPhasesNeverPrompt() async {
        let model = await makeModel()
        model.pane.append(entry("こんにちは").sentence)

        for phase in quietPhases {
            model.phase = phase
            #expect(!model.shouldConfirmStop, "phase \(phase) must stop directly")
        }
    }

    @Test("a latched write failure skips the prompt")
    func writeFailureSkipsPrompt() async {
        let model = await makeModel()
        model.pane.append(entry("こんにちは").sentence)
        model.phase = .running
        model.liveRecording.latchFailure()

        #expect(!model.shouldConfirmStop)
    }

    @Test("a degraded store skips the prompt")
    func degradedStoreSkipsPrompt() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-stop-confirm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocker")
        try? Data().write(to: blocker)
        let store = ArchiveStore(location: blocker.appendingPathComponent("archives.sqlite"))
        #expect(store.isDegraded)

        let model = await makeModel(store: store)
        model.pane.append(entry("こんにちは").sentence)
        model.phase = .running

        #expect(!model.shouldConfirmStop)
        #expect(!model.archiveAvailable)
    }
}
