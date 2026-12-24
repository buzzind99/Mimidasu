import Foundation
@testable import Mimidasu
import Testing

/// Tests `SessionController.begin()` as a transaction: each acquisition
/// (capture start, engine prepare, stream open) is checked against the stop
/// latch, and any failure rolls the half-built session back — the capture is
/// stopped, owned surfaces are cleared, and the engine is never finished or
/// flushed. A stop requested mid-begin cancels the remaining setup so the
/// queued stop owns the teardown, and a rolled-back controller begins again
/// cleanly.
@MainActor
@Suite("SessionController begin rollback", Tier2Trait())
struct SessionControllerBeginTests {

    // MARK: - Fixtures

    private let warmUpModelURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup.gguf")
    private let sessionModelID = "test-model-GGUF"

    private struct SUT {
        let controller: SessionController
        let engine: ScriptedASREngine
        let capture: ScriptedCapture
        let log: CallLog
    }

    private func makeSUT(
        prepareError: ASREngineError? = nil,
        openStreamError: ASREngineError? = nil
    ) -> SUT {
        let log = CallLog()
        let engine = ScriptedASREngine(
            log: log, prepareError: prepareError, openStreamError: openStreamError
        )
        let capture = ScriptedCapture(log: log)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, allowMock in
                log.record("factory allowMock=\(allowMock)")
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { capture },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
        return SUT(controller: controller, engine: engine, capture: capture, log: log)
    }

    // MARK: - Acquisition failures

    @Test("a prepare failure rolls back the capture and rethrows")
    func prepareFailureRollsBackCapture() async {
        let sut = makeSUT(prepareError: ASREngineError.createFailed("model load failed"))

        await #expect(throws: ASREngineError.self) {
            try await sut.controller.begin(modelURL: warmUpModelURL, modelID: sessionModelID)
        }

        #expect(
            sut.log.names == ["factory allowMock=true", "capture.start", "engine.prepare", "capture.stop"],
            "the failed begin stops the capture and never opens the engine stream"
        )
        #expect(sut.controller.sessionMetadata == nil, "a failed start must not keep metadata")
    }

    @Test("an openStream failure rolls back the capture and rethrows")
    func openStreamFailureRollsBackCapture() async {
        let sut = makeSUT(openStreamError: ASREngineError.createFailed("stream open failed"))

        await #expect(throws: ASREngineError.self) {
            try await sut.controller.begin(modelURL: warmUpModelURL, modelID: sessionModelID)
        }

        #expect(
            sut.log.names == [
                "factory allowMock=true", "capture.start", "engine.prepare",
                "engine.openStream", "capture.stop"
            ],
            "the failed begin stops the capture after the stream open threw"
        )
        #expect(!sut.log.names.contains("engine.finish"), "rollback never finishes the engine")
        #expect(sut.controller.sessionMetadata == nil, "a failed start must not keep metadata")
    }

    // MARK: - Stop during begin

    @Test("a stop during begin cancels the start and the session winds down to idle")
    func stopDuringBeginCancelsStart() async throws {
        let sut = makeSUT()
        let gate = AsyncGate()
        sut.capture.startGate = gate

        let beginTask = Task {
            try await sut.controller.begin(modelURL: warmUpModelURL, modelID: sessionModelID)
        }
        // Registered before the gate wait: an aborted test still opens the
        // gate so the parked start cannot hang the suite.
        defer { gate.open() }
        // `#require`, not `#expect`: a start that never parks must abort the
        // test — continuing would race a stop against an un-parked begin.
        try #require(await pollUntil { gate.isEntered }, "begin is suspended in startCapture")

        let stopTask = Task { await sut.controller.stop() }
        try #require(
            await pollUntil { sut.log.names.contains("capture.stop") },
            "the queued stop fenced the capture while begin was parked"
        )
        gate.open()

        await #expect(throws: CancellationError.self) {
            try await beginTask.value
        }
        await stopTask.value

        #expect(!sut.log.names.contains("engine.openStream"), "the aborted begin never opens the stream")
        #expect(sut.controller.sessionMetadata == nil, "the aborted start leaves no metadata")
        #expect(
            sut.log.names.filter { name in name == "engine.finish" }.count == 1,
            "exactly one finish — the queued stop's — consumes the engine"
        )

        let started = try await sut.controller.begin(
            modelURL: warmUpModelURL, modelID: sessionModelID
        )

        #expect(started, "after the wind-down the controller begins again cleanly")
        #expect(
            sut.log.contains(inOrder: [
                "factory allowMock=true", "capture.start", "engine.prepare", "engine.openStream"
            ]),
            "the retry's happy-path acquisition order stays intact"
        )
    }

    // MARK: - Retry after rollback

    @Test("a failed prepare can be retried and the next begin starts cleanly")
    func retryAfterPrepareFailureStartsCleanly() async throws {
        let sut = makeSUT(prepareError: ASREngineError.createFailed("model load failed"))

        await #expect(throws: ASREngineError.self) {
            try await sut.controller.begin(modelURL: warmUpModelURL, modelID: sessionModelID)
        }
        #expect(sut.controller.sessionMetadata == nil)

        sut.engine.clearPrepareError()
        let started = try await sut.controller.begin(
            modelURL: warmUpModelURL, modelID: sessionModelID
        )

        #expect(started)
        #expect(
            sut.log.names == [
                "factory allowMock=true", "capture.start", "engine.prepare", "capture.stop",
                "factory allowMock=true", "capture.start", "engine.prepare", "engine.openStream"
            ],
            "the rollback did not poison the controller: the retry runs the happy path in order"
        )
    }

    // MARK: - Update gate and quarantine

    @Test("begin refuses while a model update is in flight before claiming the begin slot")
    func beginRefusesDuringModelUpdate() async {
        let sut = makeSUT()
        let failure = ASREngineError.createFailed("Model update in progress")
        var unavailable: [ASREngineError] = []
        sut.controller.onEngineUnavailable = { error in unavailable.append(error) }
        sut.controller.isModelUpdateInFlight = { true }
        let modelURL = warmUpModelURL
        let modelID = sessionModelID

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await sut.controller.begin(modelURL: modelURL, modelID: modelID)
        }

        #expect(thrown == failure)
        #expect(unavailable == [failure])
        #expect(!sut.controller.resident.beginInProgress, "the hook refuses before beginClaim")
        #expect(sut.log.names.isEmpty, "no factory, capture, or engine work starts")
        #expect(sut.controller.sessionMetadata == nil)
    }

    @Test("begin refuses with the restart message once the runtime is quarantined")
    func beginRefusesWhenQuarantined() async {
        let quarantine = ASRRuntimeQuarantine()
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let capture = ScriptedCapture(log: log)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                log.record("factory")
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { capture },
            warmUpEnabled: { false },
            quarantine: quarantine
        )
        quarantine.latch()
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { error in unavailable.append(error) }
        let expected = ASREngineError.createFailed(ASRRuntimeQuarantine.restartMessage)
        let modelURL = warmUpModelURL
        let modelID = sessionModelID

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: modelURL, modelID: modelID)
        }

        #expect(thrown == expected)
        #expect(unavailable == [expected])
        #expect(controller.runtimeQuarantine === quarantine)
        #expect(controller.runtimeQuarantined)
        #expect(!controller.resident.beginInProgress)
        #expect(log.names.isEmpty, "no capture or engine work starts under quarantine")
        #expect(!capture.started)
        #expect(controller.sessionMetadata == nil)
    }
}
