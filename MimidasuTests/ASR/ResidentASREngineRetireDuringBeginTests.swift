import Foundation
@testable import Mimidasu
import Testing

/// Regression coverage for a stop that lands while a native begin is still
/// parked in acquisition: the lease recorded when the engine is borrowed is
/// released by the stop, so retirement closes the cached native engine instead
/// of latching without close, and the abandoned begin's late cancellation
/// leaves the owner's state alone.
@MainActor
extension ResidentASREngineTests {
    @Test("a stop during a parked native begin releases its lease so retirement closes the engine")
    func stopDuringParkedNativeBeginReleasesLeaseForRetirement() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-parked-begin")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let gate = AsyncGate()
        let capture = ScriptedCapture(startGate: gate)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                do {
                    let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                    return ASREngineBuild(engine: engine)
                } catch {
                    return ASREngineBuild(failure: .createFailed(error.localizedDescription))
                }
            },
            makeCapture: { capture },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
        defer { gate.open() }
        // Prepare the cached engine first so retirement has a real native
        // session to close; begin then borrows it and parks in capture start.
        await controller.resident.warmUpIfNeeded(modelURL: modelFileURL)
        #expect(library.openSessionCount == 1)
        #expect(controller.resident.cachedEngine is CrispASREngine)

        let beginTask = Task { try await controller.begin(modelURL: modelFileURL, modelID: "id") }
        try #require(await pollUntil { gate.isEntered }, "begin is parked in capture start")
        #expect(controller.resident.sessionLeaseHeld && controller.resident.hasActiveLease)

        await controller.stop()
        #expect(!controller.resident.sessionLeaseHeld && !controller.resident.hasActiveLease)

        var shutdownCalls = 0
        await controller.resident.retireWarmEngine { shutdownCalls += 1 }
        #expect(controller.resident.retired)
        #expect(shutdownCalls == 1, "the clean off-main close ran the injected shutdown")
        #expect(library.closeSessionCount == 1, "retirement closed the cached native session")
        #expect(!controller.resident.runtimePoisoned)
        #expect(controller.resident.cachedEngine == nil)

        gate.open()
        await #expect(throws: CancellationError.self) {
            _ = try await beginTask.value
        }
        #expect(!controller.resident.hasActiveLease)
        #expect(library.closeSessionCount == 1)
    }
}
