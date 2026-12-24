import Foundation
@testable import Mimidasu
import Testing

@MainActor
@Suite(
    "Model metadata identity",
    .enabled(if: DictionaryStore.resolve() != nil && InstalledJMDict.url != nil),
    Tier2Trait()
)
struct ModelMetadataTests {

    private func runSession(
        suite: String,
        resolved: ResolvedASRModel
    ) async -> SessionMetadata? {
        let log = CallLog()
        let engine = ScriptedASREngine(
            log: log, poll: [], isMock: false, logFinish: false, logFlush: false
        )
        let capture = ScriptedCapture(log: log)
        let model = makeIdleModel(
            suite: suite,
            makeSessionController: { live, latency, _, translationQueue in
                SessionController(
                    live: live, latency: latency, translationQueue: translationQueue,
                    makeEngine: { _, _ in ASREngineBuild(engine: engine) },
                    makeCapture: { capture },
                    warmUpEnabled: { false }
                )
            },
            initialResolvedModelResolve: { choice in
                choice == resolved.choice ? resolved : nil
            },
            retireWarmEngine: {}
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        #expect(model.modelURL == resolved.url)
        model.start()
        #expect(await pollUntil { model.phase == .running })
        let metadata = model.sessionController.sessionMetadata
        model.stop()
        #expect(await pollUntil { model.phase == .idle })
        return metadata
    }

    @Test("a session begun on legacy Haas records the legacy model ID")
    func legacySessionMetadata() async {
        let url = URL(fileURLWithPath: "/tmp/haas-ja-v1.0-q8_0.gguf")
        let resolved = ResolvedASRModel(
            choice: .haas, artifact: .haasV10, url: url, source: .downloaded
        )
        let metadata = await runSession(suite: "test.ModelMetadata.legacy", resolved: resolved)
        #expect(metadata?.model == "Haas-ja-v1.0-GGUF")
    }

    @Test("a session begun on current Haas records the v1.5 model ID")
    func currentSessionMetadata() async {
        let url = URL(fileURLWithPath: "/tmp/haas-ja-v1.5-q8_0.gguf")
        let resolved = ResolvedASRModel(
            choice: .haas, artifact: .haasV15, url: url, source: .downloaded
        )
        let metadata = await runSession(suite: "test.ModelMetadata.current", resolved: resolved)
        #expect(metadata?.model == "Haas-ja-v1.5-GGUF")
    }
}
