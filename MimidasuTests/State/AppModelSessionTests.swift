import Foundation
@testable import Mimidasu
import Testing

/// Tests `AppModel.start()`'s full flow — dictionary gate (both artifacts are
/// installed on this machine, so it passes through) → `SessionController.begin()`
/// → running, with translation activation — over an injected
/// `makeSessionController` factory wiring scripted engine/capture doubles, and
/// `stop()`'s interaction with an in-flight start. The factory and capture are
/// also reachable by `AppModel`'s own detached warm-up, so log assertions use
/// ordered-subsequence checks rather than exact equality.
///
/// Excluded: the `.needsModel` → dictionary-gate throw inside `start()` is
/// unreachable through the default `ensureDictionaryReady` on a machine with
/// a dictionary (covered via injected closures in `AppModelDictionaryTests`);
/// `start()`'s catch → `.failed` is exercised through the capture-start
/// throw, which lands in the same catch. The real factories (live capture
/// stream) stay production-only.
@MainActor
@Suite(
    "AppModel session flow",
    .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil),
    Tier2Trait()
)
struct AppModelSessionTests {

    // MARK: - Fixtures

    private struct ScriptedStartError: LocalizedError {
        var errorDescription: String? {
            "boom"
        }
    }

    private struct SUT {
        let model: AppModel
        let controller: SessionController
        let engine: ScriptedASREngine
        let capture: ScriptedCapture
        let log: CallLog
    }

    private func makeSUT(
        resolveEngine: Bool = true,
        poll: [ASREvent] = [],
        captureStartError: (any Error)? = nil,
        restartStartError: (any Error)? = nil,
        startGate: AsyncGate? = nil
    ) async -> SUT {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, poll: poll, logFinish: false, logFlush: false)
        let capture = ScriptedCapture(
            log: log, startError: captureStartError,
            restartStartError: restartStartError, startGate: startGate
        )
        let model = makeIdleModel(
            suite: "test.AppModelSession",
            makeSessionController: { live, latency, _, translationQueue in
                SessionController(
                    live: live, latency: latency, translationQueue: translationQueue,
                    makeEngine: { _, allowMock in
                        log.record("factory allowMock=\(allowMock)")
                        return resolveEngine ? ASREngineBuild(engine: engine) : ASREngineBuild()
                    },
                    makeCapture: { capture },
                    // Keep the detached-warm-up interleave (fake engine, safe)
                    // that the ordered-subsequence log assertions account for.
                    warmUpEnabled: { true }
                )
            },
            retireWarmEngine: { log.record("engine.retire") }
        )
        // Quiesce the launch-time model check, then force an idle start with
        // a synthetic model URL (model discovery is async now).
        await model.initialModelCheck?.value
        await model.refreshModelAvailability(resolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") })
        return SUT(
            model: model, controller: model.sessionController,
            engine: engine, capture: capture, log: log
        )
    }

    // MARK: - start() happy path

    @Test("start brings the session up to running, surfaces partials, and wires translation")
    func startRunsHappyPath() async {
        let sut = await makeSUT(poll: [.partial(text: "ライブ")])

        sut.model.start()

        #expect(sut.model.phase == .starting)
        #expect(await pollUntil { sut.model.phase == .running }, "start brings the session up to running")
        #expect(sut.model.translationSession.translationConfig != nil)
        #expect(sut.controller.sessionMetadata != nil)
        #expect(await pollUntil { sut.model.live.partial == "ライブ" }, "the scripted partial surfaces")
        #expect(sut.model.live.partial == "ライブ")

        sut.model.stop()
        #expect(sut.model.phase == .stopping)
        #expect(await pollUntil { sut.model.phase == .idle }, "stop winds down to idle")
        #expect(sut.model.live.partial == "")
        #expect(sut.model.translationSession.translationStatus == .idle)
        #expect(
            sut.log.contains(
                inOrder: [
                    "factory allowMock=true", "capture.start",
                    "engine.prepare", "engine.openStream", "capture.stop"
                ]
            )
        )
    }

    // MARK: - start() failure arms

    @Test("start lands in needsModel when no engine resolves")
    func startWithNoEngineMarksNeedsModel() async {
        let sut = await makeSUT(resolveEngine: false)

        sut.model.start()

        #expect(await pollUntil { sut.model.phase == .needsModel }, "start lands in needsModel")
        #expect(sut.model.translationSession.translationConfig == nil)
        #expect(sut.controller.sessionMetadata == nil)
        #expect(!sut.log.names.contains("capture.start"))
    }

    @Test("a capture-start failure fails the start visibly")
    func captureStartFailureFailsStart() async {
        let sut = await makeSUT(captureStartError: ScriptedStartError())

        sut.model.start()

        #expect(await pollUntil { sut.model.phase == .failed("boom") }, "the capture failure fails the start")
        #expect(sut.log.names.contains("capture.start"))
        #expect(sut.controller.sessionMetadata == nil)
        #expect(sut.model.translationSession.translationConfig == nil)
        // The failure surfaces as the session.failed card: no
        // action, dismissed by the next Start.
        let toast = sut.model.toasts.toasts.first { toast in toast.key == ToastKey.sessionFailed }
        #expect(toast?.style == .redPersistent)
        #expect(toast?.body == "boom")
        #expect(toast?.action == nil)
    }

    /// The failure card is "cleared on next Start": the dismissal happens
    /// synchronously at start entry, before the second attempt's own outcome —
    /// which fails again and proves the failed session was allowed to retry.
    @Test("a previous session's failure card clears on the next Start, which retries")
    func startClearsFailureCardAndRetries() async {
        let sut = await makeSUT(captureStartError: ScriptedStartError())
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .failed("boom") }, "the capture failure fails the start")
        #expect(!sut.model.toasts.toasts.isEmpty, "the failure card is up")

        sut.model.start()

        #expect(sut.model.toasts.toasts.isEmpty, "the stale failure card was dismissed on entry")
        #expect(await pollUntil { sut.model.phase == .failed("boom") }, "the second attempt fails again (startError persists)")
        #expect(
            sut.log.names.filter { name in name == "capture.start" }.count == 2,
            "the failed session was allowed to attempt a restart"
        )
    }

    // MARK: - stop() during start

    @Test("stop while starting tears down and winds down to idle")
    func stopWhileStartingTearsDown() async {
        let gate = AsyncGate()
        let sut = await makeSUT(startGate: gate)

        sut.model.start()
        #expect(await pollUntil { sut.log.names.contains("capture.start") }, "capture starts before the stop")
        #expect(sut.model.phase == .starting)

        sut.model.stop()
        #expect(sut.model.phase == .stopping)

        gate.open()
        // Teardown runs through a detached engine finish and the queue drain
        // (5 s bound) — give it the same headroom.
        #expect(await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle }, "the stop winds down to idle")

        #expect(sut.model.live.partial == "")
        // Teardown must run (and beat the resumed begin, whose tail is a
        // no-op against a stopped session) in both interleavings.
        #expect(sut.log.contains(inOrder: ["capture.start", "capture.stop"]))
    }

    @Test("a stop during a start parked on the previous teardown ends the session once")
    func stopDuringParkedStartWindsBackWithoutASecondEnd() async {
        let sut = await makeSUT()
        // A teardown the next start must wait out; the test releases it when
        // the stop has superseded the start.
        let gate = AsyncStream<Void>.makeStream()
        sut.model.stopTask = Task { @MainActor in
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        sut.model.start()
        #expect(sut.model.phase == .starting)
        #expect(!sut.model.liveRecording.status.acceptsWrites, "the start is parked before begin")

        sut.model.stop()
        #expect(sut.model.phase == .stopping)

        gate.continuation.yield(())
        gate.continuation.finish()

        #expect(await pollUntil { sut.model.phase == .idle }, "the cancelled start winds back")
        #expect(!sut.log.names.contains("capture.start"), "the superseded start never began")
        #expect(
            sut.model.sessionEndedAt == nil,
            "the cancelled start runs no second host end sequence"
        )
        #expect(sut.model.stopTask == nil, "and clears its own teardown handle")
    }

    // MARK: - capture.lost + restartCapture

    /// The capture error path: a mid-session stream death parks the model
    /// on `.sourceLost` with the red capture.lost card; the card's Restart
    /// action rebuilds only the capture (engine untouched, entries and clock
    /// intact) and returns to running.
    @Test("a mid-session capture error posts capture.lost and restart recovers")
    func captureErrorPostsToastAndRestartRecovers() async {
        let sut = await makeSUT(poll: [
            .final(text: "終わり。", startSample: 0, endSample: 16000)
        ])
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "start brings the session up to running")
        #expect(await pollUntil { sut.model.pane.entries.count == 1 }, "the scripted final lands in the transcript")

        sut.capture.onIOError?(.setupFailed("stream died"))
        #expect(await pollUntil { sut.model.phase == .sourceLost }, "the capture death parks the model on source lost")

        let toast = sut.model.toasts.toasts.first { toast in toast.key == ToastKey.captureLost }
        #expect(toast?.style == .redPersistent)
        #expect(toast?.body == CaptureError.setupFailed("stream died").errorDescription)
        #expect(toast?.action?.label == "Restart capture")

        sut.model.restartCapture()

        #expect(await pollUntil { sut.model.phase == .running }, "the restart brings the session back up")
        #expect(sut.model.toasts.toasts.isEmpty, "the capture.lost card is dismissed on recovery")
        #expect(sut.model.pane.entries.count == 1, "entries survive the restart")
        #expect(
            sut.log.contains(inOrder: ["capture.start", "capture.stop", "capture.start"]),
            "only the capture stream was rebuilt"
        )
        #expect(
            sut.log.names.filter { name in name == "engine.openStream" }.count == 1,
            "the engine was not reloaded (warm-up's prepare aside, no new stream opened)"
        )
    }

    @Test("restartCapture is refused while the session is live")
    func restartRefusedWhileRunning() async {
        let sut = await makeSUT()
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "start brings the session up to running")

        sut.model.restartCapture()

        #expect(sut.model.phase == .running)
        #expect(!sut.log.names.contains("capture.stop"), "nothing was torn down")
    }

    @Test("a failed restart keeps the source lost with an updated toast")
    func failedRestartKeepsSourceLost() async {
        let sut = await makeSUT(restartStartError: ScriptedStartError())
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "start brings the session up to running")

        sut.controller.onCaptureError?("stream died")
        #expect(await pollUntil { sut.model.phase == .sourceLost }, "the capture death parks the model on source lost")

        sut.model.restartCapture()

        #expect(await pollUntil { sut.model.phase == .sourceLost }, "the failed restart returns to source lost")
        let toast = sut.model.toasts.toasts.first { toast in toast.key == ToastKey.captureLost }
        #expect(toast?.body == "Restart failed: boom", "the card carries the restart failure")
        #expect(toast?.action?.label == "Restart capture", "the fix action stays actionable")
    }

    // MARK: - quit-time shutdown

    @Test("shutdownForTermination during a running session stops it, then retires the warm engine")
    func shutdownDuringRunningSessionStopsThenRetires() async {
        let sut = await makeSUT()

        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "start brings the session up to running")

        await sut.model.shutdownForTermination()

        #expect(sut.model.phase == .idle)
        #expect(
            sut.log.contains(inOrder: ["capture.stop", "engine.retire"]),
            "the engine is only released after the session teardown drained"
        )
    }

    @Test("shutdownForTermination while idle still retires the warm engine")
    func shutdownWhileIdleStillRetires() async {
        let sut = await makeSUT()

        await sut.model.shutdownForTermination()

        #expect(sut.model.phase == .idle)
        #expect(sut.log.names.contains("engine.retire"))
    }

    @Test("shutdownForTermination after a manual stop awaits it and retires once")
    func shutdownAfterManualStopRetiresOnce() async {
        let sut = await makeSUT(poll: [.partial(text: "ライブ")])

        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "start brings the session up to running")
        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle }, "the manual stop winds down to idle")

        await sut.model.shutdownForTermination()

        #expect(sut.log.names.filter { name in name == "engine.retire" } == ["engine.retire"])
    }

    @Test("start is refused once termination teardown has begun")
    func startRefusedAfterTerminationBegins() async {
        let sut = await makeSUT()

        await sut.model.shutdownForTermination()
        sut.model.start()

        #expect(sut.model.phase == .idle, "a terminating model never begins a new session")
        #expect(!sut.log.names.contains("capture.start"), "no capture came up after teardown")
    }

    @Test("shutdownForTermination awaits a staged stop task before retiring")
    func shutdownAwaitsStagedStopTask() async {
        let sut = await makeSUT()

        // A staged stop that is genuinely in flight: shutdown must take the
        // await-its-value branch — the ordered log below fails both if
        // shutdown ran a second teardown over the staged one and if the
        // await branch were deleted (retirement would then land before
        // "staged.stop" is ever recorded).
        let gate = AsyncGate()
        sut.model.stopTask = Task {
            await gate.wait()
            sut.log.record("staged.stop")
        }
        #expect(await pollUntil { gate.isEntered }, "the staged stop is in flight")
        let shutdown = Task { await sut.model.shutdownForTermination() }
        gate.open()
        await shutdown.value

        #expect(sut.model.phase == .idle)
        #expect(
            sut.log.contains(inOrder: ["staged.stop", "engine.retire"]),
            "the warm engine is retired only after the staged stop's teardown finished"
        )
        #expect(
            !sut.log.names.contains("capture.stop"),
            "the staged stop owns the teardown — shutdown must not run a second one"
        )
    }
}
