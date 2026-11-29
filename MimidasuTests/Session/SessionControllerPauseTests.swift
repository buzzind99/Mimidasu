import Foundation
@testable import Mimidasu
import Testing

/// Tests `SessionController.pause()` / `resume()` over scripted doubles: the
/// capture pause/resume calls and their ordering with the engine flush, the
/// flushed utterance landing as a sentence, the live-surface clears, the
/// watchdog disarm/re-arm, and stop-after-pause teardown.
///
/// Excluded (audio HAL): the real IOProc stop/start — the scripted capture
/// records the calls; `SystemAudioCapture`'s own fence is pinned in the
/// Audio suites.
@MainActor
@Suite("SessionController pause")
struct SessionControllerPauseTests {

    // MARK: - Fixtures

    private let flushTailSentence = "終わりです"

    private final class ScriptedASREngine: ASREngine, @unchecked Sendable {
        let isMock = true
        var onEngineError: ((String) -> Void)?
        var processedSamples = 0
        var pushedSamples = 0

        private let log: CallLog
        private let flushScript: [ASREvent]
        private var pollScript: [ASREvent]
        /// Set by a race test: `flushUtterance` parks until `open()`.
        var flushPark: FlushPark?

        init(log: CallLog, flush: [ASREvent] = [], poll: [ASREvent] = []) {
            self.log = log
            flushScript = flush
            pollScript = poll
        }

        func prepare() {
            log.record("engine.prepare")
        }

        func openStream() {
            log.record("engine.openStream")
        }

        func push(_ samples: [Float]) {}

        func poll() -> ASREvent? {
            guard !pollScript.isEmpty else { return nil }
            return pollScript.removeFirst()
        }

        func finish() -> [ASREvent] {
            log.record("engine.finish")
            return []
        }

        func flushUtterance() -> [ASREvent] {
            log.record("engine.flushUtterance")
            flushPark?.park()
            return flushScript
        }
    }

    private final class ScriptedCapture: AudioCapturing, @unchecked Sendable {
        var onChunk: ((AudioChunk) -> Void)?
        var onIOError: ((CaptureError) -> Void)?

        private let log: CallLog
        private let resumeError: (any Error)?

        init(log: CallLog, resumeError: (any Error)? = nil) {
            self.log = log
            self.resumeError = resumeError
        }

        func start() async throws {
            log.record("capture.start")
        }

        func stop() {
            log.record("capture.stop")
        }

        func pause() async {
            log.record("capture.pause")
        }

        func resume() async throws {
            log.record("capture.resume")
            if let resumeError {
                throw resumeError
            }
        }
    }

    private struct SUT {
        let controller: SessionController
        let live: LivePartialState
        let latency: LatencyState
        let audioLevel: AudioLevelState
        let engine: ScriptedASREngine
        let capture: ScriptedCapture
        let log: CallLog
        var sentences: () -> [Sentence]
    }

    private func makeSUT(
        flush: [ASREvent] = [],
        poll: [ASREvent] = [],
        resumeError: (any Error)? = nil,
        silenceGracePeriod: Duration = SessionController.noAudioWarningDelay
    ) -> SUT {
        let log = CallLog()
        let live = LivePartialState()
        let latency = LatencyState()
        let audioLevel = AudioLevelState()
        let engine = ScriptedASREngine(log: log, flush: flush, poll: poll)
        let capture = ScriptedCapture(log: log, resumeError: resumeError)
        let sentences = SentenceSink()
        let controller = SessionController(
            live: live, latency: latency, audioLevel: audioLevel,
            translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            makeCapture: { capture },
            warmUpEnabled: { false },
            silenceGracePeriod: silenceGracePeriod
        )
        controller.onSentence = { sentence in sentences.record(sentence) }
        return SUT(
            controller: controller, live: live, latency: latency, audioLevel: audioLevel,
            engine: engine, capture: capture, log: log,
            sentences: { sentences.all }
        )
    }

    // MARK: - Pause

    @Test("pause stops the capture first, then flushes the utterance")
    func pauseOrdersCaptureBeforeFlush() async throws {
        let sut = makeSUT()
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")

        await sut.controller.pause()

        #expect(sut.log.contains(inOrder: ["capture.start", "capture.pause", "engine.flushUtterance"]))
    }

    @Test("the flushed final lands as a sentence")
    func pauseFlushesOpenUtteranceIntoSentence() async throws {
        let sut = makeSUT(flush: [
            .final(text: flushTailSentence, startSample: 0, endSample: 16000, lang: "ja")
        ])
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")

        await sut.controller.pause()

        #expect(sut.sentences().map { sentence in sentence.text } == [flushTailSentence])
    }

    @Test("sentence indexes keep counting across a pause flush")
    func pauseFlushKeepsIndexesContinuous() async throws {
        let sut = makeSUT(
            flush: [
                .final(text: flushTailSentence, startSample: 16000, endSample: 32000, lang: "ja")
            ],
            poll: [
                .final(text: "最初です", startSample: 0, endSample: 16000, lang: "ja")
            ]
        )
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        sut.controller.startTimers()
        let surfaced = await TimerPump.pumpTimers(until: sut.sentences().count == 1)
        #expect(surfaced)

        await sut.controller.pause()

        // Same buffer across the pause: the flush final takes the next index
        // and keeps its own span instead of restarting the count.
        #expect(sut.sentences().map(\.index) == [0, 1])
        #expect(sut.sentences().map(\.startS) == [0.0, 1.0])
    }

    @Test("pause clears the live partial, latency, and audio staging")
    func pauseClearsLiveSurfaces() async throws {
        let sut = makeSUT()
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        sut.live.partial = "認識中"
        sut.latency.update(1.5)
        sut.audioLevel.update(rms: 0.5)

        await sut.controller.pause()

        #expect(sut.live.partial == "")
        #expect(sut.latency.seconds == 0)
        #expect(sut.audioLevel.dBFS == -.infinity)
    }

    @Test("pause disarms the no-audio watchdog")
    func pauseDisarmsWatchdog() async throws {
        let sut = makeSUT(silenceGracePeriod: .milliseconds(100))
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        let warning = WarningFlag()
        sut.controller.onNoAudioDetected = { warning.fire() }
        sut.controller.armNoAudioWatchdog()

        await sut.controller.pause()
        try? await Task.sleep(for: .milliseconds(300))

        #expect(!warning.fired)
    }

    // MARK: - Resume

    @Test("resume restarts the capture")
    func resumeRestartsCapture() async throws {
        let sut = makeSUT()
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        await sut.controller.pause()

        try await sut.controller.resume()

        #expect(sut.log.contains(inOrder: ["capture.pause", "capture.resume"]))
    }

    @Test("resume re-arms the watchdog so a silent capture warns after the grace")
    func resumeRearmsWatchdog() async throws {
        let sut = makeSUT(silenceGracePeriod: .milliseconds(100))
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        let warning = WarningFlag()
        sut.controller.onNoAudioDetected = { warning.fire() }
        await sut.controller.pause()

        try await sut.controller.resume()
        let fired = await pollUntil { warning.fired }

        #expect(fired)
    }

    @Test("a failed resume rethrows so the owner can fall back to capture-lost")
    func failedResumeThrows() async throws {
        let sut = makeSUT(resumeError: CaptureError.setupFailed("boom"))
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        await sut.controller.pause()

        await #expect(throws: CaptureError.self) {
            try await sut.controller.resume()
        }
    }

    // MARK: - Stop after pause

    @Test("stop after pause tears down without a second flush decode")
    func stopAfterPauseTearsDown() async throws {
        let sut = makeSUT(flush: [
            .final(text: flushTailSentence, startSample: 0, endSample: 16000, lang: "ja")
        ])
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        await sut.controller.pause()

        await sut.controller.stop()

        #expect(sut.log.contains(inOrder: ["capture.pause", "capture.stop", "engine.finish"]))
        #expect(sut.log.names.filter { name in name == "engine.flushUtterance" }.count == 1)
        #expect(sut.sentences().map { sentence in sentence.text } == [flushTailSentence])
    }

    @Test("a stop racing the airborne pause flush still delivers the flushed final")
    func stopRacingAirborneFlushDeliversFinal() async throws {
        let sut = makeSUT(flush: [
            .final(text: flushTailSentence, startSample: 0, endSample: 16000, lang: "ja")
        ])
        let park = FlushPark()
        sut.engine.flushPark = park
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")

        let pauseTask = Task { await sut.controller.pause() }
        // Registered before the gate wait: an aborted test still opens the
        // park so the detached flush cannot block a thread forever.
        defer { park.open() }
        // `#require`, not `#expect`: a flush that never parks must abort the
        // test — continuing would await a gate nothing ever entered.
        try #require(await pollUntil { park.isEntered }, "the pause flush is airborne")

        // stop()'s channel latch runs before its first suspension: the yield
        // hands it the main actor while the flush is still parked, so pause()
        // wakes to the stop owning the teardown and skips its delivery. The
        // channel's finish consumes the pending flush, and it cannot be
        // awaited directly while the gate is held.
        let stopTask = Task { await sut.controller.stop() }
        await Task.yield()
        park.open()
        await stopTask.value
        await pauseTask.value

        #expect(sut.sentences().map { sentence in sentence.text } == [flushTailSentence])
        #expect(park.callCount == 1, "the flush decode ran exactly once")
    }

    @Test("a pause after stop does not start another flush")
    func pauseAfterStopDoesNotFlush() async throws {
        let sut = makeSUT()
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")
        await sut.controller.stop()

        await sut.controller.pause()

        #expect(
            sut.log.names.filter { name in name == "engine.flushUtterance" }.isEmpty,
            "the stopped session must not decode a pause flush"
        )
        #expect(
            sut.log.names.filter { name in name == "engine.finish" }.count == 1,
            "only the stop's finish consumed the engine"
        )
    }

    @Test("a second pause while the flush is airborne does not decode twice")
    func doublePauseWhileFlushAirborneFlushesOnce() async throws {
        let sut = makeSUT(flush: [
            .final(text: flushTailSentence, startSample: 0, endSample: 16000, lang: "ja")
        ])
        let park = FlushPark()
        sut.engine.flushPark = park
        _ = try await sut.controller.begin(modelURL: nil, modelID: "test-model")

        let firstPause = Task { await sut.controller.pause() }
        // Registered before the gate wait: an aborted test still opens the
        // park so the detached flush cannot block a thread forever.
        defer { park.open() }
        try #require(await pollUntil { park.isEntered }, "the pause flush is airborne")

        let secondPause = Task { await sut.controller.pause() }
        await Task.yield()
        park.open()
        await firstPause.value
        await secondPause.value

        #expect(park.callCount == 1, "the flush decode ran exactly once")
        #expect(sut.sentences().map { sentence in sentence.text } == [flushTailSentence])
    }

    private final class WarningFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func fire() {
            lock.withLock { value = true }
        }

        var fired: Bool {
            lock.withLock { value }
        }
    }
}

/// A one-shot park for a scripted engine's flush/finish: `park()` marks the
/// call entered and blocks until `open()`. Calls after the open pass straight
/// through, so a regression that flushes twice cannot hang the suite; the
/// wait is bounded so one that never opens surfaces as a failure, not a wedge.
/// Shared with the channel suite, which parks the same engine calls.
final class FlushPark: @unchecked Sendable {
    private let condition = NSCondition()
    private var enteredValue = false
    private var openValue = false
    private var calls = 0

    var isEntered: Bool {
        condition.withLock { enteredValue }
    }

    var callCount: Int {
        condition.withLock { calls }
    }

    func park() {
        condition.lock()
        defer { condition.unlock() }
        calls += 1
        enteredValue = true
        condition.broadcast()
        let deadline = Date().addingTimeInterval(10)
        while !openValue {
            guard condition.wait(until: deadline) else { break }
        }
    }

    func open() {
        condition.lock()
        openValue = true
        condition.broadcast()
        condition.unlock()
    }
}
