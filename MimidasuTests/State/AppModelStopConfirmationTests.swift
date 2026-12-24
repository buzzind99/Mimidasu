import Foundation
@testable import Mimidasu
import Testing

/// The stop-confirmation policy `AppModel.shouldConfirmStop`: a non-empty
/// transcript in a live-ish phase with a store that can persist the result
/// prompts; empty transcripts, cancel-during-start, stopping, idle-ish
/// phases, and an unavailable store stop directly. Pure policy — the alert
/// presentation is the window's (UI) side.
/// The clear-transcript policy (`canClearTranscript` /
/// `shouldConfirmClearTranscript` / `clearTranscript`) pins beside it below.
@MainActor
@Suite("AppModel stop confirmation", Tier2Trait())
struct AppModelStopConfirmationTests {

    private let livePhases: [SessionPhase] = [.running, .paused, .sourceLost]
    private let quietPhases: [SessionPhase] = [.needsModel, .idle, .starting, .stopping, .failed("boom")]

    private func makeModel(store: ArchiveStore = isolatedArchive()) async -> AppModel {
        let model = makeIdleModel(suite: "test.AppModelStopConfirmation", archive: store)
        await model.initialModelCheck?.value
        return model
    }

    private func entry(_ text: String) -> SessionEntry {
        SessionEntry(
            sentence: Sentence(index: 0, startS: 0, endS: 1.5, lang: "ja", text: text)
        )
    }

    /// One finalized stored session in `store`, mirroring the pane tests'
    /// seeding: one append creates the row, finalize closes it.
    private func seedStoredSession(_ store: ArchiveStore) -> Int64? {
        let id = store.append(
            sentence: testSentence(0, text: "こんにちは"),
            sessionID: nil,
            metadata: testMetadata()
        )
        guard let id else { return nil }
        store.finalize(session: id, durationMS: 1500, saved: false)
        return id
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
        model.liveRecording.status.latch()

        #expect(!model.shouldConfirmStop)
    }

    @Test("a degraded store skips the prompt")
    func degradedStoreSkipsPrompt() async {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore(
            prefix: "mimidasu-stop-confirm"
        )
        defer { cleanup() }
        #expect(store.isDegraded)

        let model = await makeModel(store: store)
        model.pane.append(entry("こんにちは").sentence)
        model.phase = .running

        #expect(!model.shouldConfirmStop)
        #expect(!model.archiveAvailable)
    }

    @Test("clearing a stopped live transcript empties the pane and resets its chrome")
    func clearTranscriptEmptiesPaneAndResetsChrome() async {
        let model = await makeModel()
        model.phase = .idle
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.pane.append(testSentence(1, text: "さようなら", startS: 1.5))
        model.hudPinnedIndex = 0
        model.sessionStartedAt = .now
        model.sessionEndedAt = .now
        model.captureLostAt = .now
        model.showHUD()
        model.latency.seconds = 2.5
        #expect(model.anyOverlayVisible, "the fixture starts with an overlay up")
        #expect(model.canClearTranscript)
        #expect(!model.shouldConfirmClearTranscript, "a saved transcript clears in one click")
        let structural = model.pane.entriesRevision
        let liveFeed = model.pane.liveFeedRevision

        model.clearTranscript()

        #expect(model.pane.entries.isEmpty)
        #expect(model.pane.characterCount == 0)
        #expect(model.pane.entriesRevision == structural + 1)
        #expect(model.pane.liveFeedRevision == liveFeed, "clearing is not a live replacement")
        #expect(model.hudPinnedIndex == nil)
        #expect(model.sessionStartedAt == nil)
        #expect(model.sessionEndedAt == nil)
        #expect(model.captureLostAt == nil)
        #expect(!model.anyOverlayVisible)
        #expect(model.latency.seconds == 0)
        model.modelAvailability = [.haas: resolvedModel(.haas, url: URL(fileURLWithPath: "/tmp/haas-ja-v1.0.gguf"))]
        let stagingGate = EmptyPaneStagingGate(
            paneIsEmpty: model.pane.entries.isEmpty,
            hasOpenArchive: model.pane.openArchive != nil,
            isStaging: model.importStaging != nil,
            isLiveOrStopping: SessionPhaseMachine.isLiveOrStopping(model.phase),
            isCheckingModel: model.isCheckingModel,
            hasAvailableModel: !model.modelAvailability.isEmpty,
            awaitsProviderDisclosure: model.translationSession.providerAwaitingDisclosure != nil
        )
        #expect(
            stagingGate.isOpen,
            "the cleared pane reads as stageable on the model's own facts"
        )
    }

    @Test(
        "a stopped transcript with rows can clear; a live-ish one cannot",
        arguments: zip(
            [
                SessionPhase.idle, .needsModel, .failed("x"),
                .running, .paused, .sourceLost, .starting, .stopping
            ],
            [true, true, true, false, false, false, false, false]
        )
    )
    func canClearTranscriptPhaseMatrix(phase: SessionPhase, expectedCanClear: Bool) async {
        let model = await makeModel()
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.phase = phase

        #expect(
            model.canClearTranscript == expectedCanClear,
            "phase \(phase) must read \(expectedCanClear)"
        )
    }

    @Test("clearing refuses while a session is live")
    func clearTranscriptRefusesWhileLive() async {
        let model = await makeModel()
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.phase = .running
        let structural = model.pane.entriesRevision

        #expect(!model.canClearTranscript)
        model.clearTranscript()

        #expect(model.pane.entries.count == 1)
        #expect(model.pane.entriesRevision == structural)
    }

    @Test("clearing refuses while an archive fills the pane")
    func clearTranscriptRefusesWithArchiveOpen() async throws {
        let store = isolatedArchive()
        let sessionID = try #require(seedStoredSession(store))
        let model = await makeModel(store: store)
        model.phase = .idle
        model.latency.seconds = 2.5
        #expect(model.openArchiveSession(id: sessionID))
        #expect(model.latency.seconds == 0, "opening an archive resets the lag stat")
        let structural = model.pane.entriesRevision

        #expect(!model.canClearTranscript)
        model.clearTranscript()

        #expect(model.pane.openSessionID == sessionID, "the archive's own x owns closing it")
        #expect(model.pane.entries.count == 1)
        #expect(model.pane.entriesRevision == structural)
    }

    @Test("clearing refuses while an import holds the pane")
    func clearTranscriptRefusesWhileImportLocked() async {
        let model = await makeModel()
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.phase = .idle
        model.importStaging = StagedImportState(
            probeOutcome: nil, isProbing: false,
            picks: FileImportPicks(
                modelChoice: .haas, translateAfter: true, targetLang: "en", provider: .appleFast
            ),
            control: .staging, progress: nil, noticeTitle: nil, noticeBody: nil,
            phase2Running: false, failureReason: nil, fileName: "test.m4a",
            trackReadout: nil, formatReadout: nil, durationMS: nil,
            fileSizeBytes: nil, swapRejection: nil
        )
        let structural = model.pane.entriesRevision

        #expect(model.importLockActive)
        #expect(!model.canClearTranscript)
        model.clearTranscript()

        #expect(model.pane.entries.count == 1)
        #expect(model.pane.entriesRevision == structural)
    }

    @Test("clearing an empty pane is a no-op")
    func clearTranscriptOnEmptyPaneIsNoop() async {
        let model = await makeModel()
        model.phase = .idle
        let structural = model.pane.entriesRevision

        #expect(!model.canClearTranscript)
        #expect(!model.shouldConfirmClearTranscript)
        model.clearTranscript()

        #expect(model.pane.entries.isEmpty)
        #expect(model.pane.entriesRevision == structural)
    }

    @Test("an unsaved transcript asks before clearing when the store is degraded")
    func clearTranscriptAsksWhenStoreDegraded() async {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore(
            prefix: "mimidasu-clear-confirm"
        )
        defer { cleanup() }

        let model = await makeModel(store: store)
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.phase = .idle

        #expect(model.canClearTranscript)
        #expect(!model.archiveAvailable)
        #expect(model.shouldConfirmClearTranscript)
    }

    @Test("an unsaved transcript asks before clearing on a latched write failure")
    func clearTranscriptAsksOnLatchedWriteFailure() async {
        let model = await makeModel()
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.phase = .idle
        model.liveRecording.status.latch()

        #expect(model.canClearTranscript)
        #expect(model.shouldConfirmClearTranscript)
    }

    @Test("clearing never asks while live, even with rows")
    func clearTranscriptNeverAsksWhileLive() async {
        let model = await makeModel()
        model.pane.append(testSentence(0, text: "こんにちは"))
        model.phase = .running

        #expect(!model.canClearTranscript)
        #expect(!model.shouldConfirmClearTranscript)
    }
}
