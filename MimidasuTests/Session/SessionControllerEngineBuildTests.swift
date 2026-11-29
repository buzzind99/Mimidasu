import Foundation
@testable import Mimidasu
import Testing

/// Tests `SessionController.begin()` over the engine-build seam: the build
/// result carries a native failure alongside a mock substitute, or refuses
/// the mock and fails the start with the captured reason — and a build that
/// produced neither an engine nor a failure still maps to `needsModel`.
@MainActor
@Suite("SessionController engine build")
struct SessionControllerEngineBuildTests {

    // MARK: - Fixtures

    private let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-engine-build.gguf")
    private let modelID = "test-model-GGUF"

    private final class SilentASREngine: ASREngine, @unchecked Sendable {
        let isMock: Bool
        var onEngineError: ((String) -> Void)?
        var processedSamples = 0
        var pushedSamples = 0
        private let prepareFailure: ASREngineError?
        private let openStreamFailure: ASREngineError?

        init(
            isMock: Bool,
            prepareFailure: ASREngineError? = nil,
            openStreamFailure: ASREngineError? = nil
        ) {
            self.isMock = isMock
            self.prepareFailure = prepareFailure
            self.openStreamFailure = openStreamFailure
        }

        func prepare() throws(ASREngineError) {
            if let prepareFailure {
                throw prepareFailure
            }
        }

        func openStream() throws(ASREngineError) {
            if let openStreamFailure {
                throw openStreamFailure
            }
        }

        func push(_ samples: [Float]) {}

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

    private final class SilentCapture: AudioCapturing, @unchecked Sendable {
        var onChunk: ((AudioChunk) -> Void)?
        var onIOError: ((CaptureError) -> Void)?
        private(set) var started = false
        private(set) var stopped = false

        func start() async throws {
            started = true
        }

        func stop() {
            stopped = true
        }

        func pause() async {}

        func resume() async throws {}
    }

    private func makeController(
        build: @escaping @Sendable (URL?, Bool) -> ASREngineBuild
    ) -> (controller: SessionController, capture: SilentCapture) {
        let capture = SilentCapture()
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(),
            translationQueue: TranslationQueue(),
            makeEngine: build,
            makeCapture: { capture },
            warmUpEnabled: { false }
        )
        return (controller, capture)
    }

    // MARK: - Mock substitute

    @Test("a mock that stands in for a native failure carries the reason to the caller")
    func mockFallbackCarriesFailure() async throws {
        let failure = ASREngineError.runtimeNotFound("dlopen: built for a newer macOS")
        let engine = SilentASREngine(isMock: true)
        let (controller, _) = makeController { _, _ in
            ASREngineBuild(engine: engine, failure: failure)
        }
        var chosenIsMock: Bool?
        var chosenURL: URL?
        var chosenFailure: ASREngineError?
        controller.onEngineChosen = { isMock, url, mockFailure in
            chosenIsMock = isMock
            chosenURL = url
            chosenFailure = mockFailure
        }

        let started = try await controller.begin(modelURL: modelURL, modelID: modelID)

        #expect(started)
        #expect(chosenIsMock == true)
        #expect(chosenURL == modelURL)
        #expect(
            chosenFailure == failure,
            "the captured runtime reason reaches the caller unchanged instead of being swallowed"
        )
    }

    // MARK: - Refused build

    @Test("a refused engine build fails the start with the reason and starts no capture")
    func refusedBuildFailsStartWithReason() async {
        let failure = ASREngineError.runtimeNotFound("dlopen: built for a newer macOS")
        let (controller, capture) = makeController { _, _ in
            ASREngineBuild(failure: failure)
        }
        var reported: ASREngineError?
        var engineChosen = false
        controller.onEngineUnavailable = { error in reported = error }
        controller.onEngineChosen = { _, _, _ in engineChosen = true }

        await #expect(throws: ASREngineError.self) {
            try await controller.begin(modelURL: modelURL, modelID: modelID)
        }

        #expect(reported == failure, "the failure callback carries the real reason")
        #expect(!engineChosen, "a refused build never reports a chosen engine")
        #expect(!capture.started, "no capture is started for a session that cannot transcribe")
        #expect(controller.sessionMetadata == nil)
    }

    // MARK: - No model

    @Test("a build with neither an engine nor a failure still reports no model")
    func noEngineNoFailureReportsNoModel() async throws {
        let (controller, capture) = makeController { _, _ in ASREngineBuild() }

        let started = try await controller.begin(modelURL: nil, modelID: modelID)

        #expect(!started, "no engine and no failure maps to the caller's needs-model path")
        #expect(!capture.started)
    }

    // MARK: - Chosen engine that cannot run

    @Test("an engine that fails to prepare reports the reason through the unavailable channel")
    func prepareFailureReportsEngineFailure() async {
        let failure = ASREngineError.createFailed("model load failed")
        let engine = SilentASREngine(isMock: false, prepareFailure: failure)
        let (controller, capture) = makeController { _, _ in
            ASREngineBuild(engine: engine)
        }
        var reported: ASREngineError?
        controller.onEngineUnavailable = { error in reported = error }

        await #expect(throws: ASREngineError.self) {
            try await controller.begin(modelURL: modelURL, modelID: modelID)
        }

        #expect(reported == failure, "the engine row hears why the engine could not run")
        #expect(capture.started)
        #expect(capture.stopped, "the half-built rig is rolled back")
        #expect(controller.sessionMetadata == nil)
    }

    @Test("an engine that fails to open its stream reports the reason too")
    func openStreamFailureReportsEngineFailure() async {
        let failure = ASREngineError.createFailed("stream open failed")
        let engine = SilentASREngine(isMock: false, openStreamFailure: failure)
        let (controller, capture) = makeController { _, _ in
            ASREngineBuild(engine: engine)
        }
        var reported: ASREngineError?
        controller.onEngineUnavailable = { error in reported = error }

        await #expect(throws: ASREngineError.self) {
            try await controller.begin(modelURL: modelURL, modelID: modelID)
        }

        #expect(reported == failure)
        #expect(capture.stopped, "the half-built rig is rolled back")
        #expect(controller.sessionMetadata == nil)
    }
}
