import Foundation
@testable import Mimidasu
import Testing

/// `AppModel`'s continuous persistence over a begin-driven live session
/// (scripted capture/engine): the lazy recording row, the stop-time
/// finalize + Recent toast, the empty-session no-op, pause persistence, and
/// the degraded-store latch (one warning toast, no finalize, no toast on
/// stop).
@MainActor
@Suite(
    "AppModel archive persistence",
    .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil)
)
struct AppModelArchivePersistenceTests {

    // MARK: - Fixtures

    private final class ScriptedASREngine: ASREngine, @unchecked Sendable {
        let isMock = true
        var onEngineError: ((String) -> Void)?
        var processedSamples = 0
        var pushedSamples = 0

        private var remaining: [ASREvent]

        init(finals: [ASREvent]) {
            remaining = finals
        }

        /// Appends one more final; the poll tick picks it up on its next fire
        /// — the deterministic way to place a sentence in a chosen session.
        func enqueue(_ event: ASREvent) {
            remaining.append(event)
        }

        func prepare() {}

        func openStream() {}

        func push(_ samples: [Float]) {}

        func poll() -> ASREvent? {
            remaining.isEmpty ? nil : remaining.removeFirst()
        }

        func finish() -> [ASREvent] {
            []
        }

        func flushUtterance() -> [ASREvent] {
            []
        }
    }

    private final class ScriptedCapture: AudioCapturing, @unchecked Sendable {
        var onChunk: ((AudioChunk) -> Void)?
        var onIOError: ((CaptureError) -> Void)?

        func start() async throws {}
        func stop() {}
        func pause() async {}
        func resume() async throws {}
    }

    private struct SUT {
        let model: AppModel
        let store: ArchiveStore
        let engine: ScriptedASREngine
    }

    /// A model whose session engine emits `finals` (one per poll) over
    /// scripted doubles, persisting into `store`.
    private func makeSUT(
        finals: [ASREvent] = [], store: ArchiveStore = isolatedArchive()
    ) async -> SUT {
        let engine = ScriptedASREngine(finals: finals)
        let capture = ScriptedCapture()
        let model = AppModel(
            makeSessionController: { live, latency, _, translationQueue in
                SessionController(
                    live: live, latency: latency, translationQueue: translationQueue,
                    makeEngine: { _, _ in ASREngineBuild(engine: engine) },
                    makeCapture: { capture },
                    warmUpEnabled: { false },
                    // No `.translationTask` host exists in tests, so a landed
                    // sentence never drains; the short bound keeps `stop` from
                    // waiting out the production 5 s window in every case.
                    translationDrainTimeout: 0.05
                )
            },
            translationSettings: isolatedTranslationSettings(suite: "test.AppModelArchivePersistence"),
            asrModelSettings: isolatedASRModelSettings(suite: "test.AppModelArchivePersistence"),
            favorites: isolatedFavorites(),
            archive: store,
            highFidelityProbe: { _ in false },
            initialModelResolve: { _ in nil },
            retireWarmEngine: {}
        )
        await model.initialModelCheck?.value
        await model.refreshModelAvailability(
            resolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        return SUT(model: model, store: store, engine: engine)
    }

    private func startRunning(_ sut: SUT) async {
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "session comes up")
    }

    private func stop(_ sut: SUT) async {
        sut.model.stop()
        // Stop's queue drain is normally bounded by `translationDrainTimeout`
        // (5 s): with a landed sentence and no hosted `.translationTask` in
        // tests, nothing consumes the backlog. `makeSUT` injects a short bound;
        // the stop still winds down through the same drain-expiry path.
        #expect(await pollUntil(timeout: 8) { sut.model.phase == .idle }, "stop winds down")
    }

    private let sentenceFinal = ASREvent.final(
        text: "こんにちは。", startSample: 0, endSample: 16000, lang: "ja"
    )

    /// A store whose database path sits under a regular file, so the open
    /// fails terminally and every write fails. Returns the temp root for the
    /// caller's cleanup.
    private func makeDegradedStore() -> (store: ArchiveStore, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-archive-degraded-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocker")
        try? Data().write(to: blocker)
        let store = ArchiveStore(location: blocker.appendingPathComponent("archives.sqlite"))
        return (store, root)
    }

    // MARK: - Lazy recording row

    @Test("the first sentence creates the recording row; stop finalizes it")
    func firstSentenceCreatesAndStopFinalizes() async {
        let sut = await makeSUT(finals: [sentenceFinal])
        await startRunning(sut)
        #expect(sut.model.liveRecording.recordingID == nil)

        #expect(await pollUntil { sut.model.liveRecording.recordingID != nil }, "first sentence persists")
        #expect(sut.model.pane.entries.count == 1)
        #expect(((try? sut.store.loadSummaries().get()) ?? []).isEmpty, "a recording row is not listed")

        await stop(sut)

        // Wait out the stop-time finalize before reading the closed window:
        // the finish closes it, and the poll is the deterministic barrier.
        #expect(
            await pollUntil {
                sut.model.liveRecording.recordingID == nil && ((try? sut.store.loadSummaries().get()) ?? []).first != nil
            },
            "the stop drains the queued writes and finalizes the row"
        )
        #expect(!sut.model.liveRecording.isWritable, "the stop closes the session's write window")
        #expect(sut.model.liveRecording.recordingID == nil)
        guard let summary = ((try? sut.store.loadSummaries().get()) ?? []).first else {
            Issue.record("stop finalizes the session into the archive")
            return
        }
        #expect(summary.status == .complete)
        #expect(summary.saved == false)
        #expect(summary.sentenceCount == 1)
        #expect(summary.durationS != nil)
        #expect(sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent })
    }

    @Test("later sentences reuse the recording row and keep appending")
    func laterSentencesAppendToSameRow() async {
        let sut = await makeSUT(finals: [
            sentenceFinal,
            .final(text: "さようなら。", startSample: 16000, endSample: 32000, lang: "ja")
        ])
        await startRunning(sut)
        #expect(await pollUntil { sut.model.pane.entries.count == 2 }, "both sentences land")
        #expect(
            await pollUntil { sut.model.liveRecording.recordingID != nil },
            "the first sentence should resolve the recording row"
        )

        guard let id = sut.model.liveRecording.recordingID else {
            Issue.record("the first sentence should resolve the recording row")
            return
        }
        #expect(
            await pollUntil { ((try? sut.store.sessionResult(id: id).get()) ?? nil)?.entries.count == 2 },
            "both queued appends reach the store"
        )
        guard let loaded = ((try? sut.store.sessionResult(id: id).get()) ?? nil) else {
            Issue.record("recording session should load mid-flight")
            return
        }
        #expect(loaded.entries.count == 2)
        #expect(loaded.summary.status == .recording)

        await stop(sut)
        #expect(
            await pollUntil { ((try? sut.store.loadSummaries().get()) ?? []).first?.status == .complete },
            "the stop finalizes the recording row"
        )
        #expect(((try? sut.store.loadSummaries().get()) ?? []).first?.sentenceCount == 2)
    }

    @Test("a second session with sentences gets its own archive row")
    func secondSessionGetsOwnRow() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.engine.enqueue(sentenceFinal)
        #expect(await pollUntil { sut.model.liveRecording.recordingID != nil }, "the first sentence persists")
        guard let firstID = sut.model.liveRecording.recordingID else {
            Issue.record("the first session should own a recording row")
            return
        }
        await stop(sut)

        await startRunning(sut)
        sut.engine.enqueue(.final(text: "さようなら。", startSample: 16000, endSample: 32000, lang: "ja"))
        #expect(
            await pollUntil {
                sut.model.liveRecording.recordingID != nil && sut.model.liveRecording.recordingID != firstID
            },
            "the second session opens its own recording row"
        )
        guard let secondID = sut.model.liveRecording.recordingID else {
            Issue.record("the second session should own a recording row")
            return
        }
        await stop(sut)

        #expect(
            await pollUntil { ((try? sut.store.loadSummaries().get()) ?? []).count == 2 },
            "both stops finalize their rows"
        )
        let summaries = ((try? sut.store.loadSummaries().get()) ?? [])
        #expect(summaries.count == 2, "two stopped sessions, two rows")
        #expect(Set(summaries.map(\.id)) == Set([firstID, secondID]))
        #expect(summaries.allSatisfy { summary in summary.sentenceCount == 1 })
    }

    @Test("a session stopped without sentences persists nothing")
    func emptySessionPersistsNothing() async {
        let sut = await makeSUT()
        await startRunning(sut)

        await stop(sut)

        #expect(((try? sut.store.loadSummaries().get()) ?? []).isEmpty)
        #expect(!sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent })
    }

    // MARK: - Translation write-back

    @Test("a live translation persists mid-flight and survives the stop")
    func liveTranslationPersistsMidFlightAndAfterStop() async {
        let sut = await makeSUT(finals: [sentenceFinal])
        await startRunning(sut)
        #expect(await pollUntil { sut.model.liveRecording.recordingID != nil }, "the sentence creates the row")
        guard let id = sut.model.liveRecording.recordingID else {
            Issue.record("the recording row should exist")
            return
        }
        let translation = SentenceTranslation(lang: "en", text: "Hello", engine: .appleFast)

        sut.model.applyTranslation(index: 0, translation: translation)

        #expect(
            await pollUntil {
                ((try? sut.store.sessionResult(id: id).get()) ?? nil)?.entries.first?.translations == [translation]
            },
            "the recording row carries the landing from the queued upsert"
        )

        await stop(sut)

        #expect(
            await pollUntil { ((try? sut.store.sessionResult(id: id).get()) ?? nil)?.summary.status == .complete },
            "the finalize lands after the queued writes"
        )
        guard let reopened = ((try? sut.store.sessionResult(id: id).get()) ?? nil) else {
            Issue.record("the stopped session should still load")
            return
        }
        #expect(reopened.summary.status == .complete)
        #expect(
            reopened.entries.first?.translations == [translation],
            "the finalize keeps the translation"
        )
    }

    @Test("a latched session skips translation upserts")
    func latchedSessionSkipsTranslationUpserts() async {
        let sut = await makeSUT(finals: [sentenceFinal])
        await startRunning(sut)
        #expect(await pollUntil { sut.model.liveRecording.recordingID != nil })
        guard let id = sut.model.liveRecording.recordingID else {
            Issue.record("the recording row should exist")
            return
        }
        // A real latch also stops sentence appends and landings, so the row
        // would not stay healthy to receive a write; a healthy row plus the
        // silent latch isolates the guard itself.
        sut.model.liveRecording.latchFailure()

        sut.model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "en", text: "Hello")
        )

        #expect(
            ((try? sut.store.sessionResult(id: id).get()) ?? nil)?.entries.first?.translations.isEmpty == true,
            "no orphan upsert is attempted once the latch is set"
        )

        await stop(sut)
    }

    @Test("the write latch resets when the next session begins")
    func writeLatchResetsAtSessionBegin() async {
        let (store, root) = makeDegradedStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let sut = await makeSUT(finals: [sentenceFinal], store: store)
        await startRunning(sut)
        #expect(await pollUntil { sut.model.liveRecording.isFailed }, "the failed append latches")

        await stop(sut)
        #expect(sut.model.liveRecording.isFailed, "the latch outlives its own session")

        // The scripted engine's only final was consumed by the first session,
        // so the new session runs without sentences until the reset shows.
        await startRunning(sut)
        #expect(!sut.model.liveRecording.isFailed, "a new session clears the latch")
        await stop(sut)
    }

    // MARK: - Pause persistence

    @Test("stop from paused persists the final pause span and excludes it from the duration")
    func pausedStopPersistsSpanAndExcludesItFromDuration() async {
        let sut = await makeSUT(finals: [sentenceFinal])
        await startRunning(sut)
        #expect(await pollUntil { sut.model.liveRecording.recordingID != nil }, "the sentence creates the row")

        sut.model.pause()
        #expect(await pollUntil { sut.model.phase == .paused })
        try? await Task.sleep(for: .milliseconds(400))

        await stop(sut)

        #expect(
            await pollUntil { ((try? sut.store.loadSummaries().get()) ?? []).first?.status == .complete },
            "the stop finalizes the row after the pause ledger is queued"
        )
        #expect(sut.model.pauseStartedAt == nil, "the stop closes the open pause span")
        guard let summary = ((try? sut.store.loadSummaries().get()) ?? []).first,
              let started = sut.model.sessionStartedAt,
              let ended = sut.model.sessionEndedAt
        else {
            Issue.record("the stopped session should be stored with its clock anchors")
            return
        }
        #expect(summary.pausedMS >= 400, "the stored paused time carries the final pause span")
        let activeMS = AppModel.milliseconds(of: ended - started) - summary.pausedMS
        #expect(
            abs((summary.durationS ?? 0) * 1000 - activeMS) <= 1000,
            "the stored duration excludes the paused span"
        )
    }

    // MARK: - Degraded store

    @Test("a degraded store latches one warning toast and skips finalize")
    func degradedStoreLatchesOnce() async {
        let (store, root) = makeDegradedStore()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(store.isDegraded)

        let sut = await makeSUT(finals: [
            sentenceFinal,
            .final(text: "さようなら。", startSample: 16000, endSample: 32000, lang: "ja")
        ], store: store)
        await startRunning(sut)
        #expect(await pollUntil { sut.model.liveRecording.isFailed }, "the failed write latches")
        #expect(!sut.model.archiveAvailable)
        #expect(await pollUntil { sut.model.pane.entries.count == 2 }, "transcription continues regardless")

        let warnings = sut.model.toasts.toasts.filter { toast in toast.key == ToastKey.archiveUnavailable }
        #expect(warnings.count == 1, "one warning for the whole session")

        await stop(sut)
        #expect(((try? sut.store.loadSummaries().get()) ?? []).isEmpty)
        #expect(!sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent })
    }

    // MARK: - Lost finalize

    /// The one path that latches a session without a failed producer: the row
    /// exists and the writes landed, then the finalize itself is lost. The
    /// composition keeps the old copy, the one persistent card, and no Recent
    /// toast, and the row stays the live `recording` row for the launch sweep.
    @Test("a lost finalize latches the session with its own warning")
    func lostFinalizeLatchesWithItsOwnWarning() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-lost-finalize-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("archives.sqlite")
        let store = ArchiveStore(location: location)
        let sut = await makeSUT(finals: [sentenceFinal], store: store)
        await startRunning(sut)
        #expect(
            await pollUntil { sut.model.liveRecording.recordingID != nil },
            "the sentence creates the row"
        )
        let id = try #require(sut.model.liveRecording.recordingID, "the recording row exists")

        // Fail the row's UPDATE status: the finalize lands after the appends
        // drained but cannot complete.
        let connection = try SQLiteDatabase.writable(path: location.path)
        defer { connection.close() }
        try connection.execute(
            "CREATE TRIGGER inject_finalize_fault BEFORE UPDATE ON sessions "
                + "BEGIN SELECT RAISE(ABORT, 'injected'); END"
        )

        await stop(sut)

        #expect(await pollUntil { sut.model.liveRecording.isFailed }, "the lost finalize latches")
        #expect(!sut.model.archiveAvailable, "the latched session reads as unavailable")
        #expect(((try? sut.store.loadSummaries().get()) ?? []).isEmpty, "the rejected row never lists as finalized")
        #expect(
            ((try? sut.store.sessionResult(id: id).get()) ?? nil)?.summary.status == .recording,
            "the row stays the live recording for the launch sweep"
        )
        let warnings = sut.model.toasts.toasts.filter { toast in toast.key == ToastKey.archiveUnavailable }
        #expect(warnings.count == 1, "one warning for the lost finalize")
        #expect(warnings.first?.isClosable == false, "the live warning is a persistent condition")
        #expect(
            warnings.first?.body
                == "The session store couldn't be written to. "
                + "This session wasn't added to the archive.",
            "the lost-finalize copy survives"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent },
            "a rejected finalize announces nothing as saved"
        )
    }
}
