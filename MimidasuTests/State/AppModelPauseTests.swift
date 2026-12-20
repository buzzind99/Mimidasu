import Foundation
@testable import Mimidasu
import Testing

/// Tests `AppModel`'s pause/resume surface: the phase transitions, the
/// pause-excluded duration math, the watchdog/staging reset on resume, the
/// deferred capture-lost handling (no `.sourceLost` flip while paused; the
/// resume rebuild path; a failed resume reporting capture lost), and stop
/// from paused.
///
/// Excluded (audio HAL): the real IOProc stop/start — scripted doubles
/// record the calls.
@MainActor
@Suite(
    "AppModel pause",
    .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil),
    Tier2Trait()
)
struct AppModelPauseTests {

    // MARK: - Fixtures

    private struct SUT {
        let model: AppModel
        let controller: SessionController
        let log: CallLog
        let store: ArchiveStore
        let engine: ScriptedASREngine
    }

    /// A model over a real `SessionController` with scripted engine/capture.
    /// `resumeError` makes the capture's `resume()` fail; `pauseGate` /
    /// `resumeGate` park the capture transitions so a racing resume can be
    /// observed mid-flight.
    private func makeSUT(
        resumeError: (any Error)? = nil,
        pauseGate: CountingGate? = nil,
        resumeGate: CountingGate? = nil
    ) async -> SUT {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log)
        let capture = ScriptedCapture(
            log: log, resumeError: resumeError, pauseGate: pauseGate, resumeGate: resumeGate
        )
        let store = isolatedArchive()
        let model = makeIdleModel(
            suite: "test.AppModelPause",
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
            retireWarmEngine: { log.record("engine.retire") }
        )
        await model.initialModelCheck?.value
        await model.refreshModelAvailability(
            resolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        return SUT(
            model: model, controller: model.sessionController, log: log,
            store: store, engine: engine
        )
    }

    private func startRunning(_ sut: SUT) async {
        sut.model.start()
        #expect(await pollUntil { sut.model.phase == .running }, "session comes up")
    }

    // MARK: - Phase transitions

    @Test("pause is refused outside .running")
    func pauseOnlyFromRunning() async {
        let sut = await makeSUT()

        sut.model.pause()
        #expect(sut.model.phase == .idle)

        await startRunning(sut)
        sut.model.pause()
        sut.model.pause()
        #expect(sut.model.phase == .paused)

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }

    @Test("resume returns a paused session to running")
    func resumeReturnsToRunning() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.model.pause()
        #expect(sut.model.phase == .paused)

        sut.model.resume()

        #expect(await pollUntil { sut.model.phase == .running })
        #expect(sut.log.contains(inOrder: ["capture.pause", "capture.resume"]))

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }

    // MARK: - Duration math

    @Test("the active duration excludes accumulated and open paused spans")
    func activeDurationExcludesPaused() async {
        let sut = await makeSUT()
        let now = ContinuousClock.now
        sut.model.sessionStartedAt = now.advanced(by: .seconds(-10))
        sut.model.sessionPausedTotal = .seconds(3)

        // Completed span only: 10 s elapsed − 3 s paused.
        let completed = sut.model.activeSessionDurationMS(to: now)
        #expect(completed != nil)
        #expect(abs((completed ?? 0) - 7000) <= 50)

        // Open pause span: 2 more seconds already spent paused.
        sut.model.pauseStartedAt = now.advanced(by: .seconds(-2))
        let open = sut.model.activeSessionDurationMS(to: now)
        #expect(abs((open ?? 0) - 5000) <= 50)

        // No session yet: nil.
        sut.model.sessionStartedAt = nil
        #expect(sut.model.activeSessionDurationMS(to: now) == nil)
    }

    @Test("a completed resume folds the pause span into the accumulated paused total")
    func resumeAccumulatesPausedSpan() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.model.pause()
        #expect(await pollUntil { sut.model.phase == .paused })
        #expect(
            await pollUntil {
                if let started = sut.model.pauseStartedAt {
                    return ContinuousClock.now - started >= .milliseconds(50)
                }
                return false
            },
            "the pause span matures past 50 ms"
        )

        sut.model.resume()

        #expect(await pollUntil { sut.model.phase == .running })
        #expect(
            sut.model.sessionPausedTotal >= .milliseconds(50),
            "the paused span is accumulated on the resume"
        )
        #expect(sut.model.pauseStartedAt == nil, "the open span is closed")

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }

    // MARK: - Deferred capture-lost

    @Test("capture loss while paused is deferred, not surfaced")
    func captureLossWhilePausedIsDeferred() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.model.pause()
        #expect(sut.model.phase == .paused)

        sut.controller.onCaptureError?("device died")

        #expect(sut.model.phase == .paused)
        #expect(sut.model.deferredCaptureError == "device died")
        #expect(!sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.captureLost })
    }

    @Test("a successful resume clears a deferral observed while it was in flight")
    func resumeClearsConcurrentDeferral() async {
        let gate = CountingGate()
        let sut = await makeSUT(resumeGate: gate)
        await startRunning(sut)
        sut.model.pause()
        #expect(await pollUntil { sut.log.contains(inOrder: ["capture.pause"]) })

        sut.model.resume()
        #expect(
            await pollUntil { sut.log.contains(inOrder: ["capture.resume"]) },
            "the resume parks on its gate"
        )
        sut.controller.onCaptureError?("device died")
        #expect(sut.model.deferredCaptureError == "device died", "the error defers while paused")

        gate.release()

        #expect(await pollUntil { sut.model.phase == .running })
        #expect(
            sut.model.deferredCaptureError == nil,
            "the successful resume clears the stale deferral"
        )

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }

    @Test("a deferred-error resume waits for the airborne pause before rebuilding")
    func deferredResumeChainsBehindAirbornePause() async {
        let gate = CountingGate()
        let sut = await makeSUT(pauseGate: gate)
        await startRunning(sut)
        sut.model.pause()
        #expect(
            await pollUntil { sut.log.contains(inOrder: ["capture.pause"]) },
            "the pause parks on its gate"
        )
        #expect(await pollUntil { gate.enteredCount == 1 }, "the pause is parked on its gate")
        #expect(sut.model.phase == .paused)

        sut.model.deferredCaptureError = "device died"
        sut.model.resume()

        // The pause task still holds the transition, so the rebuild must not
        // have begun yet; without the chain it would flip the phase to
        // `.starting` synchronously. The parked-gate poll above is the
        // barrier: the rebuild cannot begin until the gate releases.
        #expect(sut.model.phase == .paused, "the restart waits behind the pause")
        #expect(
            sut.log.names.filter { name in name == "capture.start" }.count == 1,
            "no capture restart starts while the pause is airborne"
        )

        gate.release()

        #expect(
            await pollUntil { sut.model.phase == .running },
            "the released chain rebuilds the capture and resumes"
        )
        #expect(sut.log.names.filter { name in name == "capture.start" }.count == 2)
        #expect(sut.model.deferredCaptureError == nil)

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }

    @Test("resume with a deferred error rebuilds the capture instead of resuming it")
    func resumeWithDeferredErrorRebuildsCapture() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.model.pause()
        #expect(await pollUntil { sut.log.contains(inOrder: ["capture.pause"]) })
        sut.model.deferredCaptureError = "device died"

        sut.model.resume()

        #expect(await pollUntil { sut.model.phase == .running })
        #expect(sut.model.deferredCaptureError == nil)
        // The rebuild restarts the capture (a fresh stream) and never calls
        // the dead stream's resume.
        #expect(sut.log.names.filter { name in name == "capture.start" }.count == 2)
        #expect(!sut.log.names.contains("capture.resume"))

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }

    @Test("a stop that wins the deferred-resume race abandons the rebuild")
    func stopWinsDeferredResumeRaceAbandonsRebuild() async {
        let gate = CountingGate()
        let sut = await makeSUT(pauseGate: gate)
        await startRunning(sut)
        sut.model.pause()
        #expect(
            await pollUntil { gate.enteredCount == 1 },
            "the pause is parked on its gate"
        )
        #expect(sut.model.phase == .paused)
        sut.model.deferredCaptureError = "device died"
        sut.model.resume()
        // The stop lands before the chained resume task runs, so the resume
        // wakes to a phase that is no longer paused.
        sut.model.stop()
        #expect(sut.model.phase == .stopping)

        gate.release()

        #expect(
            await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle },
            "the stop winds the paused session down"
        )
        #expect(
            sut.log.names.filter { name in name == "capture.start" }.count == 1,
            "the abandoned resume never rebuilds the capture"
        )
        #expect(!sut.log.names.contains("capture.resume"))
        #expect(!sut.model.phaseMachine.isResuming, "the abandoned resume releases the latch")
        #expect(sut.model.deferredCaptureError == nil)
    }

    @Test("a failed resume falls back to the capture-lost flow")
    func failedResumeReportsCaptureLost() async {
        let gate = CountingGate()
        let sut = await makeSUT(resumeError: CaptureError.setupFailed("boom"), resumeGate: gate)
        await startRunning(sut)
        sut.model.pause()
        #expect(await pollUntil { sut.log.contains(inOrder: ["capture.pause"]) })

        sut.model.resume()
        #expect(
            await pollUntil { sut.log.contains(inOrder: ["capture.resume"]) },
            "the resume parks on its gate"
        )
        sut.controller.onCaptureError?("device died")
        #expect(sut.model.deferredCaptureError == "device died")
        gate.release()

        #expect(await pollUntil { sut.model.phase == .sourceLost })
        #expect(sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.captureLost })
        #expect(
            sut.model.deferredCaptureError == nil,
            "the failed resume clears the stale deferral"
        )
    }

    // MARK: - Stop from paused

    @Test("stop from paused finalizes the session normally")
    func stopFromPausedFinalizes() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.model.pause()
        #expect(sut.model.phase == .paused)

        sut.model.stop()

        #expect(await pollUntil { sut.model.phase == .idle })
        #expect(sut.log.contains(inOrder: ["capture.stop", "engine.finish"]))
    }

    @Test("stop from paused closes the final pause span and persists it")
    func stopFromPausedClosesPauseSpan() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.engine.enqueue(
            .final(text: "こんにちは。", startSample: 0, endSample: 16000)
        )
        #expect(
            await pollUntil { sut.model.liveRecording.status.recordingID != nil },
            "the sentence creates the recording row"
        )

        sut.model.pause()
        #expect(await pollUntil { sut.model.phase == .paused })
        #expect(
            await pollUntil {
                if let started = sut.model.pauseStartedAt {
                    return ContinuousClock.now - started >= .milliseconds(400)
                }
                return false
            },
            "the final pause span matures past 400 ms"
        )

        sut.model.stop()
        #expect(await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle }, "stop winds down")

        #expect(
            await pollUntil { ((try? sut.store.loadSummaries().get()) ?? []).first?.status == .complete },
            "the stop finalizes the row after the pause ledger is queued"
        )
        #expect(sut.model.pauseStartedAt == nil, "the open pause span is closed by the stop")
        guard let summary = ((try? sut.store.loadSummaries().get()) ?? []).first,
              let started = sut.model.sessionStartedAt,
              let ended = sut.model.sessionEndedAt
        else {
            Issue.record("the stopped session should be stored with its clock anchors")
            return
        }
        #expect(summary.pausedMS >= 400, "the stored paused time carries the final span")
        let activeMS = AppModel.milliseconds(of: ended - started) - summary.pausedMS
        #expect(
            abs((summary.durationS ?? 0) * 1000 - activeMS) <= 1000,
            "the stored duration excludes the paused span"
        )
    }

    @Test("quitting while paused closes the open pause span")
    func quitWhilePausedClosesPauseSpan() async {
        let sut = await makeSUT()
        await startRunning(sut)
        sut.model.pause()
        #expect(await pollUntil { sut.model.phase == .paused })

        await sut.model.shutdownForTermination()

        #expect(sut.model.pauseStartedAt == nil, "the quit-time teardown closes the pause span")
        #expect(sut.model.phase == .idle)
        #expect(sut.log.names.contains("engine.retire"))
    }
}

extension AppModelPauseTests {
    @Test("a normal resume waits for the airborne pause before restarting capture")
    func normalResumeChainsBehindAirbornePause() async {
        let gate = CountingGate()
        let sut = await makeSUT(pauseGate: gate)
        await startRunning(sut)
        sut.model.pause()
        #expect(
            await pollUntil { sut.log.contains(inOrder: ["capture.pause"]) },
            "the pause parks on its gate"
        )
        #expect(sut.model.phase == .paused)

        sut.model.resume()

        // The pause transition still holds the capture, so the resume must
        // not reach the HAL; the phase stays `.paused` until the IOProc is
        // actually back.
        let resumedWhilePaused = await pollUntil(timeout: 0.05) {
            sut.log.names.contains("capture.resume")
        }
        #expect(!resumedWhilePaused, "the resume waits behind the airborne pause")
        #expect(sut.model.phase == .paused, "the phase does not flip while the resume is chained")

        gate.release()

        #expect(await pollUntil { sut.model.phase == .running })
        #expect(sut.log.contains(inOrder: ["capture.pause", "capture.resume"]))

        sut.model.stop()
        #expect(await pollUntil { sut.model.phase == .idle })
    }
}
