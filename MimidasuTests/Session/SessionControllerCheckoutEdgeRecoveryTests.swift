import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Checkout delivery ordering and in-slice wake-up of the idle wait: the
/// resolved callback fires before the engine latches finishing, and a held
/// engine job that finishes while a checkout waits lets the wait recover
/// inside the current slice instead of burning its drain budget.
@MainActor
extension SessionControllerCheckoutEdgeTests {

    private func makeOrderingController(engine: CrispASREngine) -> SessionController {
        SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            makeCapture: { ScriptedCapture() },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
    }

    @Test("checkout reports resolution before the engine latches finishing")
    func checkoutResolvesBeforeLatchingFinishing() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-checkout-order")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let crispEngine = try CrispASREngine(modelPath: modelURL, library: FakeCrispASRLibrary())
        let controller = makeOrderingController(engine: crispEngine)
        var unavailable: [ASREngineError] = []
        var resolvedCount = 0
        var resolvedIsMock: Bool?
        var resolvedURL: URL?
        var finishingWhenResolved: Bool?
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { isMock, url in
            resolvedCount += 1
            resolvedIsMock = isMock
            resolvedURL = url
            finishingWhenResolved = crispEngineState(crispEngine) { current in current.finishing }
        }

        let loan = try await controller.checkoutWarmEngine(modelURL: modelURL) { true }

        #expect(resolvedCount == 1, "resolution fires once on successful delivery")
        #expect(resolvedIsMock == false && resolvedURL == modelURL)
        #expect(
            finishingWhenResolved == false,
            "the callback runs before the engine latches finishing for import"
        )
        #expect(
            crispEngineState(crispEngine) { current in current.finishing },
            "finishing is latched by the time the checkout returns"
        )
        #expect(loan.engine === crispEngine)
        #expect(controller.resident.importLeaseHeld)
        #expect(unavailable.isEmpty)
        controller.releaseImportLease(loan.lease)
    }

    @Test("a checkout waiting on engine work recovers in-slice when the held job finishes")
    func checkoutIdleWaitRecoversWhenHeldJobFinishes() async throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 1)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let tmp = try TemporaryDirectory(prefix: "mimidasu-checkout-recover")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let crispEngine = try CrispASREngine(modelPath: modelURL, library: library)
        try crispEngine.prepare()
        crispEngine.drainTimeout = 5
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }
        let spanPcm = [Float](repeating: 0.1, count: CrispASREngine.sampleRate)
        let span = Task.detached {
            try crispEngine.decodeSpan(pcm: spanPcm, languageCode: "ja")
        }
        #expect(
            await pollUntil { library.transcribeEntered },
            "the span decode entered the fake and is held"
        )
        let controller = makeOrderingController(engine: crispEngine)
        var unavailable: [ASREngineError] = []
        var resolvedCount = 0
        var resolvedURL: URL?
        var finishingAtResolve: Bool?
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, url in
            resolvedCount += 1
            resolvedURL = url
            finishingAtResolve = crispEngineState(crispEngine) { current in current.finishing }
        }
        let checkpoints = Mutex(0)
        let started = ContinuousClock.now
        let loan = try await controller.checkoutWarmEngine(modelURL: modelURL) {
            let count = checkpoints.withLock { current -> Int in
                current += 1
                return current
            }
            // The fifth poll is the idle wait's first in-loop checkpoint: the
            // initial probe saw the held job, so releasing here lets the
            // slice's wait observe the job finishing.
            if count == 5 { library.transcribeHoldSemaphore?.signal() }
            return true
        }
        let elapsed = ContinuousClock.now - started

        #expect(checkpoints.withLock { current in current } == 6, "the wait recovered inside its first slice")
        #expect(elapsed < .seconds(4), "the finished job ends the wait well before the drain budget")
        #expect(unavailable.isEmpty, "an in-slice recovery is not an engine failure")
        #expect(resolvedCount == 1 && resolvedURL == modelURL)
        #expect(finishingAtResolve == false, "resolution precedes the finishing latch")
        #expect(crispEngineState(crispEngine) { current in current.finishing })
        #expect(loan.engine === crispEngine)
        #expect(controller.resident.importLeaseHeld)
        controller.releaseImportLease(loan.lease)
        #expect(!controller.resident.importLeaseHeld)

        let segments = try await span.value
        #expect(segments.first?.text == "span。", "the held span completed when released")
    }
}
