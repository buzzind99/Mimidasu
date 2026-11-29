import Foundation
@testable import Mimidasu
import Testing

/// Tests the sidebar AUDIO-meter feed over the injected capture seam: chunks
/// arrive on the (simulated) capture IO queue, so `handleCaptureChunk` must
/// stage the RMS off-main and the 60 ms poll tick must drain it onto the
/// main-actor `AudioLevelState` — never touch it directly.
///
/// Standalone suite (folded out of `SessionControllerTests` to keep that file
/// under its lint gates); the scripted doubles mirror its fixtures.
@MainActor
@Suite("SessionController audio meter feed")
struct SessionControllerAudioMeterTests {

    private let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-meter.gguf")
    private let chunk = AudioChunk(samples: [Float](repeating: 0.1, count: 2560), startSample: 0)

    // MARK: - Fixtures

    private func makeSUT() -> SUT {
        let audioLevel = AudioLevelState()
        let latency = LatencyState()
        let engine = ScriptedASREngine()
        let capture = ScriptedCapture()
        let controller = SessionController(
            live: LivePartialState(), latency: latency, audioLevel: audioLevel,
            translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            makeCapture: { capture },
            warmUpEnabled: { false }
        )
        return SUT(controller: controller, audioLevel: audioLevel, capture: capture)
    }

    // MARK: - Meter feed

    /// The pre-timer assertion is deterministic — no timers, no drain: the
    /// chunk was pushed but the ring must still be zeroed.
    @Test("chunks stage off-main; only the poll tick feeds the meter")
    func chunksReachMeterOnlyViaPollTick() async throws {
        let sut = makeSUT()
        _ = try await sut.controller.begin(modelURL: modelURL, modelID: "meter-test-GGUF")

        sut.capture.onChunk?(chunk)
        #expect(
            sut.audioLevel.levels.allSatisfy { level in level == 0 },
            "the chunk callback must not touch the main-actor meter directly"
        )

        sut.controller.startTimers()
        let surfaced = await TimerPump.pumpTimers(until: (sut.audioLevel.levels.last ?? 0) > 0)

        #expect(surfaced, "the poll tick must drain the staged RMS into the meter")
        #expect(abs(sut.audioLevel.dBFS + 20) < 0.01, "RMS 0.1 maps to −20 dBFS")
    }

    /// A chunk staged by a previous session (e.g. pushed between its last
    /// poll and `stop()`) must never surface in the next session's meter.
    @Test("a new begin clears any level staged by the previous session")
    func beginClearsStagedAudioLevelFromPreviousSession() async throws {
        let sut = makeSUT()
        _ = try await sut.controller.begin(modelURL: modelURL, modelID: "meter-test-GGUF")
        sut.capture.onChunk?(chunk)
        await sut.controller.stop()

        _ = try await sut.controller.begin(modelURL: modelURL, modelID: "meter-test-GGUF")
        sut.controller.startTimers()
        await TimerPump.pumpTimers(seconds: 0.3)

        #expect(
            sut.audioLevel.levels.allSatisfy { level in level == 0 },
            "the new session's meter must start from a cleared stage"
        )
    }
}

private struct SUT {
    let controller: SessionController
    let audioLevel: AudioLevelState
    let capture: ScriptedCapture
}

private final class ScriptedASREngine: ASREngine, @unchecked Sendable {
    let isMock = true
    var onEngineError: ((String) -> Void)?
    var processedSamples = 0
    private var pushedTotal = 0

    func prepare() {}
    func openStream() {}
    func push(_ samples: [Float]) {
        pushedTotal += samples.count
    }

    var pushedSamples: Int {
        pushedTotal
    }

    func poll() -> ASREvent? {
        nil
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
