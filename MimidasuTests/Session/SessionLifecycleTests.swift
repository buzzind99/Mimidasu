import Foundation
@testable import Mimidasu
import Testing

/// The ordered end seam: every collaborator appends to one shared log so a
/// single happy-path run pins the whole sequence, and the duration /
/// finalize pair decides whether the archive toast follows. The host cases
/// at the end of the suite drive the same seam through the real `AppModel`:
/// the host completion stamps the end anchor and clears the chrome, the
/// Recent toast stays gated on a finalized row, and the finalize observes
/// the controller drain.
@MainActor
@Suite("SessionLifecycle end sequence", Tier2Trait())
struct SessionLifecycleTests {

    // MARK: - SUT

    private struct SUT {
        let lifecycle: SessionLifecycle
        let host: SpyLifecycleHost
    }

    private func makeSUT(
        log: LifecycleLog,
        durationMS: Int?,
        finalizeResult: Bool
    ) -> SUT {
        SUT(
            lifecycle: SessionLifecycle(
                controller: SpyStopping(log: log),
                translationSession: SpyBoundaryEnding(log: log, label: "live.end"),
                retranslate: SpyBoundaryEnding(log: log, label: "lane.end")
            ),
            host: SpyLifecycleHost(log: log, durationMS: durationMS, finalizeResult: finalizeResult)
        )
    }

    // MARK: - Order

    @Test("the end sequence runs every step in one fixed order")
    func endRunsInFixedOrder() async {
        let log = LifecycleLog()
        let sut = makeSUT(log: log, durationMS: 1234, finalizeResult: true)

        await sut.lifecycle.end(host: sut.host)

        #expect(
            log.entries == [
                "pause.close",
                "controller.stop",
                "live.end",
                "lane.end",
                "teardown.finish",
                "duration",
                "finalize",
                "toast"
            ],
            "got \(log.entries)"
        )
        #expect(sut.host.finalizeDurationsMS == [1234], "the finalize receives the measured duration")
    }

    // MARK: - Duration / finalize branches

    @Test("no session duration skips both the finalize and the toast")
    func nilDurationSkipsFinalizeAndToast() async {
        let log = LifecycleLog()
        let sut = makeSUT(log: log, durationMS: nil, finalizeResult: true)

        await sut.lifecycle.end(host: sut.host)

        #expect(
            log.entries == [
                "pause.close",
                "controller.stop",
                "live.end",
                "lane.end",
                "teardown.finish",
                "duration"
            ],
            "got \(log.entries)"
        )
        #expect(!log.entries.contains("finalize"), "no duration means no recording row")
        #expect(sut.host.finalizeDurationsMS.isEmpty, "no duration means no finalize call")
        #expect(!log.entries.contains("toast"), "no recording row means no toast")
    }

    @Test("a duration with a rejected finalize skips only the toast")
    func finalizeFalseSkipsToastOnly() async {
        let log = LifecycleLog()
        let sut = makeSUT(log: log, durationMS: 900, finalizeResult: false)

        await sut.lifecycle.end(host: sut.host)

        #expect(
            log.entries == [
                "pause.close",
                "controller.stop",
                "live.end",
                "lane.end",
                "teardown.finish",
                "duration",
                "finalize"
            ],
            "got \(log.entries)"
        )
        #expect(!log.entries.contains("toast"), "a rejected finalize must not announce itself")
    }

    @Test("a duration with an accepted finalize posts the toast")
    func finalizeTruePostsToast() async {
        let log = LifecycleLog()
        let sut = makeSUT(log: log, durationMS: 42000, finalizeResult: true)

        await sut.lifecycle.end(host: sut.host)

        #expect(log.entries.suffix(2) == ["finalize", "toast"], "got \(log.entries)")
    }

    // MARK: - Ended-at plumbing

    @Test("teardown and duration see the same ended-at instant")
    func teardownAndDurationShareEndedAt() async throws {
        let log = LifecycleLog()
        let sut = makeSUT(log: log, durationMS: 1000, finalizeResult: true)

        await sut.lifecycle.end(host: sut.host)

        let teardownEndedAt = try #require(sut.host.teardownEndedAt, "teardown never ran")
        let durationEndedAt = try #require(sut.host.durationEndedAt, "duration never ran")
        #expect(teardownEndedAt == durationEndedAt, "one ended-at instant, not two clocks")
    }

    // MARK: - AppModel host cases

    private struct HostSUT {
        let model: AppModel
        let store: ArchiveStore
        let engine: ScriptedASREngine
    }

    private func makeHostSUT(
        polled: [ASREvent] = [],
        drained: [ASREvent] = [],
        store: ArchiveStore = isolatedArchive()
    ) async -> HostSUT {
        let engine = ScriptedASREngine(poll: polled, finish: drained, finishConsumes: true)
        let capture = ScriptedCapture()
        let model = makeIdleModel(
            suite: "test.AppModelSessionLifecycle",
            makeSessionController: { live, latency, _, translationQueue in
                SessionController(
                    live: live, latency: latency, translationQueue: translationQueue,
                    makeEngine: { _, _ in ASREngineBuild(engine: engine) },
                    makeCapture: { capture },
                    warmUpEnabled: { false },
                    // No `.translationTask` host exists in tests, so a landed
                    // sentence never drains; the short bound keeps `stop` from
                    // waiting out the production 5 s window.
                    translationDrainTimeout: 0.05
                )
            },
            archive: store,
            retireWarmEngine: {}
        )
        await model.initialModelCheck?.value
        await model.refreshModelAvailability(
            resolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        return HostSUT(model: model, store: store, engine: engine)
    }

    private func startRunning(_ sut: HostSUT) async {
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "session comes up")
    }

    private func stopAndWait(_ sut: HostSUT) async {
        sut.model.stop()
        #expect(await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle }, "stop winds down")
    }

    private let sentenceFinal = ASREvent.final(
        text: "こんにちは。", startSample: 0, endSample: 16000
    )
    private let preStopToastKey = "test.lifecycle.preStop"
    private let postStopToastKey = "test.lifecycle.postStop"

    @Test(
        "a stop stamps the end anchor, clears the chrome, and never repeats",
        .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil)
    )
    func stopRunsTheHostCompletionOnce() async {
        let sut = await makeHostSUT()
        await startRunning(sut)
        sut.model.toasts.post(
            key: preStopToastKey, style: .yellowPersistent,
            title: "Pre-stop", body: "posted before the teardown"
        )
        sut.model.notices.post(message: "Pre-stop notice")

        await stopAndWait(sut)

        #expect(sut.model.sessionEndedAt != nil, "the host completion stamped the end anchor")
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == preStopToastKey },
            "the chrome clear removed the pre-stop card"
        )
        #expect(sut.model.notices.message == nil, "the notice pill cleared with the chrome")

        // A stop from `.idle` is refused by the machine: no second teardown
        // may restamp the anchor or sweep chrome posted after the first one.
        let stamped = sut.model.sessionEndedAt
        sut.model.toasts.post(
            key: postStopToastKey, style: .yellowPersistent,
            title: "Post-stop", body: "posted after the teardown"
        )
        sut.model.stop()

        #expect(sut.model.phase == .idle, "the refused stop leaves the phase alone")
        #expect(sut.model.sessionEndedAt == stamped, "the refused stop must not restamp")
        #expect(
            sut.model.toasts.toasts.contains { toast in toast.key == postStopToastKey },
            "no second chrome clear ran"
        )
    }

    @Test(
        "a stop without a recording row posts no archived-recent toast",
        .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil)
    )
    func stopWithoutRecordingRowPostsNoRecentToast() async {
        let sut = await makeHostSUT()
        await startRunning(sut)

        await stopAndWait(sut)

        #expect(sut.store.requireSummaries().isEmpty, "an empty session persists nothing")
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent },
            "no finalize, no Recent toast"
        )
    }

    @Test(
        "a stop whose finalize fails posts no archived-recent toast",
        .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil)
    )
    func failedFinalizePostsNoRecentToast() async {
        let sut = await makeHostSUT(polled: [sentenceFinal])
        await startRunning(sut)
        #expect(await pollUntil { sut.model.liveRecording.status.recordingID != nil }, "the sentence creates the row")
        // A latched write makes `finalizeLiveSession` refuse the row while
        // the rest of the teardown still runs.
        sut.model.liveRecording.status.latch()

        await stopAndWait(sut)

        #expect(sut.model.sessionEndedAt != nil, "the host completion runs regardless")
        #expect(sut.store.requireSummaries().isEmpty, "the latched row is never finalized")
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent },
            "a rejected finalize must not announce itself"
        )
    }

    @Test(
        "the finalize observes the drain, and its toast outlives the chrome clear",
        .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil)
    )
    func finalizeObservesDrainAndKeepsItsToast() async {
        // The only sentence in this session comes out of the teardown drain:
        // the poll script is empty, so nothing persists until `stop()`
        // flushes the engine. The finalized row below exists only if the
        // drain ran (and persisted) before the archive finalize.
        let sut = await makeHostSUT(drained: [sentenceFinal])
        await startRunning(sut)
        #expect(sut.model.liveRecording.status.recordingID == nil, "nothing persisted before the stop")
        sut.model.toasts.post(
            key: preStopToastKey, style: .yellowPersistent,
            title: "Pre-stop", body: "posted before the teardown"
        )
        sut.model.notices.post(message: "Pre-stop notice")

        await stopAndWait(sut)

        // The phase reaches idle when the host completion runs, one step
        // before the archive finalize: the row shows up only after the
        // writer's drain and the finalize that follows it.
        #expect(
            await pollUntil { ((try? sut.store.loadSummaries().get()) ?? []).first?.status == .complete },
            "the drain-flushed sentence should finalize into a Recent row"
        )
        guard let summary = ((try? sut.store.loadSummaries().get()) ?? []).first else {
            Issue.record("the drain-flushed sentence should finalize into a Recent row")
            return
        }
        #expect(summary.status == .complete)
        #expect(summary.sentenceCount == 1, "the drain-flushed sentence is in the finalized row")
        #expect(sut.model.pane.entries.count == 1)
        #expect(sut.model.sessionEndedAt != nil, "the end anchor is stamped")
        #expect(
            sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.archiveRecent },
            "the finalize posted the Recent toast"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == preStopToastKey },
            "the chrome clear ran before the finalize's toast survived it"
        )
        #expect(sut.model.notices.message == nil, "the notice pill cleared with the chrome")
    }
}

// MARK: - Shared log

/// Ordered record shared by every spy in a test: one array decides the
/// expected end sequence, so a reorder fails the equality check outright.
@MainActor
final class LifecycleLog {
    private(set) var entries: [String] = []

    func record(_ entry: String) {
        entries.append(entry)
    }
}

// MARK: - Spies

@MainActor
final class SpyStopping: SessionStopping {
    private let log: LifecycleLog

    init(log: LifecycleLog) {
        self.log = log
    }

    func stop() async {
        log.record("controller.stop")
    }
}

@MainActor
final class SpyBoundaryEnding: SessionBoundaryEnding {
    private let log: LifecycleLog
    private let label: String

    init(log: LifecycleLog, label: String) {
        self.log = log
        self.label = label
    }

    func sessionDidEnd() {
        log.record(label)
    }
}

@MainActor
final class SpyLifecycleHost: SessionLifecycleHost {
    private let log: LifecycleLog
    let durationMS: Int?
    let finalizeResult: Bool
    private(set) var teardownEndedAt: ContinuousClock.Instant?
    private(set) var durationEndedAt: ContinuousClock.Instant?
    private(set) var finalizeDurationsMS: [Int] = []

    init(log: LifecycleLog, durationMS: Int?, finalizeResult: Bool) {
        self.log = log
        self.durationMS = durationMS
        self.finalizeResult = finalizeResult
    }

    func finishPauseSpan() {
        log.record("pause.close")
    }

    func sessionTeardownDidFinish(at endedAt: ContinuousClock.Instant) {
        teardownEndedAt = endedAt
        log.record("teardown.finish")
    }

    func activeSessionDurationMS(to endedAt: ContinuousClock.Instant) -> Int? {
        durationEndedAt = endedAt
        log.record("duration")
        return durationMS
    }

    @discardableResult func finalizeLiveSession(durationMS: Int) async -> Bool {
        finalizeDurationsMS.append(durationMS)
        log.record("finalize")
        return finalizeResult
    }

    func postArchivedRecentToast() {
        log.record("toast")
    }
}
