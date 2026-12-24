import Foundation
@testable import Mimidasu
import Testing

@MainActor
extension SessionControllerBeginTests {
    @Test("a native model-less begin failure clears the warmed path through the nil-lease path")
    func modelLessNativeBeginFailureClearsWarmedPath() async {
        let goodLog = CallLog()
        let good = ScriptedASREngine(log: goodLog, isMock: false)
        let failingLog = CallLog()
        let failing = ScriptedASREngine(
            log: failingLog,
            openStreamError: ASREngineError.createFailed("stream open failed"),
            isMock: false
        )
        let controller = SessionController(
            live: LivePartialState(),
            latency: LatencyState(),
            translationQueue: TranslationQueue(),
            makeEngine: { url, _ in
                ASREngineBuild(engine: url == nil ? failing : good)
            },
            makeCapture: { ScriptedCapture(log: failingLog) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-model-less-begin.gguf")
        await controller.warmUpIfNeeded(modelURL: modelURL)
        #expect(controller.resident.warmedModelPath == modelURL.path)

        await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: nil, modelID: "test-model")
        }

        #expect(controller.resident.warmedModelPath == nil)
        #expect(controller.resident.cachedEngine === good)
    }
}
