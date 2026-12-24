import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Edge branches of the checkout facade and warm-up joining that the main
/// checkout suite does not reach: a joining warm-up call, a prepare failure
/// during checkout, the engine-error wiring, the idle-drain timeout, the
/// retirement latch passthrough, and the default-constructed controller.
@MainActor
@Suite("SessionController checkout edges", Tier2Trait())
struct SessionControllerCheckoutEdgeTests {

    private let warmUpModelURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup.gguf")

    /// A real `CrispASREngine` over the fake library, backed by a throwaway
    /// model file — the checkout facade requires the concrete engine type.
    /// The caller removes the file.
    private func makeCrispEngine(
        library: FakeCrispASRLibrary
    ) throws -> (engine: CrispASREngine, url: URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-checkout-\(UUID().uuidString).gguf")
        try Data("gguf".utf8).write(to: url)
        return try (CrispASREngine(modelPath: url, library: library), url)
    }

    private func makeController(
        log: CallLog,
        makeEngine: @escaping @Sendable (URL?, Bool) -> ASREngineBuild
    ) -> SessionController {
        SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: makeEngine,
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
    }

    // MARK: - Warm-up joining

    @Test("a second warm-up call joins the in-flight warm-up instead of loading again")
    func warmUpIfNeededJoinsInFlightWarmUp() async {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factoryCalls = Mutex(0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = makeController(log: log) { _, _ in
            let call = factoryCalls.withLock { count in count += 1; return count }
            log.record("factory")
            if call == 1 {
                release.wait()
            }
            return ASREngineBuild(engine: engine)
        }
        defer { release.signal() }

        let first = Task { await controller.warmUpIfNeeded(modelURL: warmUpModelURL) }
        #expect(
            await pollUntil { log.names.contains("factory") },
            "the first warm-up builder call is in flight"
        )
        let tokenBeforeJoin = controller.resident.warmUpTaskToken
        let second = Task { await controller.warmUpIfNeeded(modelURL: warmUpModelURL) }
        #expect(
            await pollUntil { controller.resident.warmUpTaskToken != tokenBeforeJoin },
            "the joining call claimed a successor slot behind the parked load"
        )
        #expect(log.names == ["factory"], "the joining call waits instead of loading again")

        release.signal()
        _ = await first.value
        _ = await second.value

        #expect(
            log.names == ["factory", "engine.prepare"],
            "one load served both calls"
        )
    }

    @Test("checkout aborts after the idle wait without latching finishing")
    func checkoutAbortsAfterIdleWait() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let checkpoints = Mutex(0)
        let controller = makeController(log: log) { _, _ in
            ASREngineBuild(engine: crispEngine)
        }
        var unavailable: [ASREngineError] = []
        var resolvedFired = false
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, _ in resolvedFired = true }

        await #expect(throws: CancellationError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: modelFileURL) {
                checkpoints.withLock { count in count += 1; return count < 5 }
            }
        }

        // The checkpoint count pins WHICH checkpoint aborted (the fifth,
        // post-idle one): without it, a post-prepare abort would satisfy
        // every state assertion below.
        #expect(checkpoints.withLock { count in count } == 5)
        #expect(library.openSessionCount == 1, "prepare ran before the aborting checkpoint")
        #expect(
            controller.resident.warmedModelPath == modelFileURL.path,
            "prepare landed, so the warmed path stays recorded"
        )
        #expect(!resolvedFired, "resolution fires only on delivery, after the final checkpoint")
        #expect(unavailable.isEmpty, "an abort is not an engine failure")
        #expect(
            !crispEngineState(crispEngine) { current in current.finishing },
            "finishing is not latched when the checkpoint aborts"
        )
    }

    // MARK: - Checkout failure branches

    @Test("a failed checkout prepare clears the warmed path and surfaces the failure")
    func checkoutPrepareFailureClearsWarmedPath() async throws {
        let library = FakeCrispASRLibrary()
        let (goodEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let factoryCalls = Mutex(0)
        let controller = makeController(log: log) { _, _ in
            _ = factoryCalls.withLock { count in count += 1 }
            return ASREngineBuild(engine: goodEngine)
        }
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }

        // Warm the path with the good engine so the checkout failure below
        // has a recorded warmed path to clear.
        await controller.warmUpIfNeeded(modelURL: modelFileURL)
        #expect(controller.resident.warmedModelPath == modelFileURL.path)
        #expect(factoryCalls.withLock { count in count } == 1)

        // The cached engine's prepare fails once its model file is gone.
        try FileManager.default.removeItem(at: modelFileURL)
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: modelFileURL) { true }
        }
        let error = try #require(thrown)
        #expect(error == .modelNotFound(modelFileURL.path))
        #expect(unavailable == [error], "the prepare failure surfaces on the unavailable channel")
        #expect(
            controller.resident.warmedModelPath == nil,
            "the failed checkout prepare forgets the recorded warmed path"
        )

        // The cached engine stayed, so the next warm-up retries its prepare
        // without rebuilding; restoring the file records the warmed path.
        await controller.warmUpIfNeeded(modelURL: modelFileURL)
        #expect(controller.resident.warmedModelPath == nil)
        #expect(factoryCalls.withLock { count in count } == 1)
        try Data("gguf".utf8).write(to: modelFileURL)
        await controller.warmUpIfNeeded(modelURL: modelFileURL)
        #expect(controller.resident.warmedModelPath == modelFileURL.path)
        #expect(factoryCalls.withLock { count in count } == 1, "the cached engine is reused")
    }

    /// The checkout build is the swap point: building for a different
    /// path closes the previously warmed engine even when the checkout
    /// then aborts at the post-build checkpoint or its build fails, so
    /// the warmed path is forgotten at the build and the next warm-up
    /// for the old path reloads instead of trusting it.
    @Test("a checkout build for another path clears the warmed path on abort and on failure")
    func checkoutBuildForOtherPathClearsWarmedPath() async throws {
        let log = CallLog()
        let good = ScriptedASREngine(log: log, isMock: false)
        let other = ScriptedASREngine(log: log, isMock: false)
        let factoryCalls = Mutex(0)
        let controller = makeController(log: log) { _, _ in
            let call = factoryCalls.withLock { count in count += 1; return count }
            log.record("factory")
            if call == 4 {
                return ASREngineBuild(failure: .createFailed("no session"))
            }
            return ASREngineBuild(engine: call == 2 ? other : good)
        }
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)

        let abortCheckpoints = Mutex(0)
        await #expect(throws: CancellationError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: otherURL) {
                abortCheckpoints.withLock { count in count += 1; return count < 2 }
            }
        }
        #expect(
            controller.resident.warmedModelPath == nil,
            "the other-path build closed the warmed engine before the abort"
        )

        let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(reload != nil, "the forgotten path schedules a fresh load")
        await reload?.value
        #expect(factoryCalls.withLock { count in count } == 3, "the warmed path reloaded")
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: otherURL) { true }
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(
            controller.resident.warmedModelPath == nil,
            "the failed other-path build warmed nothing"
        )

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(factoryCalls.withLock { count in count } == 5, "the warmed path reloaded again")
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)
    }

    @Test("a checked-out engine's error callback reaches the controller channel")
    func checkoutWiresEngineErrorChannel() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let controller = makeController(log: log) { _, _ in
            ASREngineBuild(engine: crispEngine)
        }
        var messages: [String] = []
        controller.onEngineError = { message in messages.append(message) }

        let loan = try await controller.checkoutWarmEngine(modelURL: modelFileURL) { true }
        loan.engine.onEngineError?("vad warning")

        #expect(
            await pollUntil { messages == ["vad warning"] },
            "the wired callback hops to the controller channel"
        )
    }

    @Test("checkout throws when engine work outlives the idle drain")
    func checkoutIdleTimeoutThrows() async throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 1)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        try crispEngine.prepare()
        crispEngine.drainTimeout = 0.05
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

        let log = CallLog()
        let controller = makeController(log: log) { _, _ in
            ASREngineBuild(engine: crispEngine)
        }
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: modelFileURL) { true }
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(unavailable == [error], "the idle timeout surfaces on the unavailable channel")
        #expect(
            controller.resident.warmedModelPath == nil,
            "the idle timeout clears the recorded warmed path"
        )

        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        let segments = try await span.value
        #expect(segments.first?.text == "span。", "the held span completes after the timeout")
    }

    /// Cancelling a checkout parked in the idle wait must not park out the
    /// drain budget: `shouldContinue` is polled between bounded slices, so a
    /// held job makes the checkout throw `CancellationError` promptly instead
    /// of waiting for the job or the timeout.
    @Test("a checkout stuck in the idle wait aborts promptly on cancellation")
    func checkoutIdleWaitAbortsOnCancellation() async throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 1)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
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

        let log = CallLog()
        let checkpoints = Mutex(0)
        let controller = makeController(log: log) { _, _ in
            ASREngineBuild(engine: crispEngine)
        }
        var unavailable: [ASREngineError] = []
        var resolvedFired = false
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, _ in resolvedFired = true }

        let started = ContinuousClock.now
        await #expect(throws: CancellationError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: modelFileURL) {
                checkpoints.withLock { count in
                    count += 1
                    return count <= 5
                }
            }
        }
        let elapsed = ContinuousClock.now - started

        // Polls one through four are the pre-idle checkpoints; the fifth
        // allows one idle-wait slice and the sixth (second slice) cancels.
        #expect(checkpoints.withLock { count in count } == 6)
        #expect(
            elapsed < .seconds(4),
            "cancellation returns promptly instead of waiting out the 5 s drain budget"
        )
        #expect(unavailable.isEmpty, "a cancelled checkout is not an engine failure")
        #expect(!resolvedFired, "resolution fires only on delivery")
        #expect(
            controller.resident.warmedModelPath == modelFileURL.path,
            "prepare landed before the idle wait, so the warmed path stays recorded"
        )
        #expect(
            !crispEngineState(crispEngine) { current in current.finishing },
            "finishing is not latched when cancellation aborts the checkout"
        )

        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        let segments = try await span.value
        #expect(segments.first?.text == "span。", "the held span completes after the abort")
    }

    // MARK: - Retirement latch and defaults

    @Test("the controller latch passthrough retires its resident owner without closing or building")
    func latchRetiredWithoutClosePassthrough() async throws {
        let library = FakeCrispASRLibrary()
        let (engine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let factoryCalls = Mutex(0)
        let controller = makeController(log: log) { _, _ in
            _ = factoryCalls.withLock { count in count += 1 }
            return ASREngineBuild(engine: engine)
        }
        await controller.warmUpIfNeeded(modelURL: modelFileURL)
        #expect(controller.resident.warmedModelPath == modelFileURL.path)
        #expect(library.openSessionCount == 1)

        controller.latchRetiredWithoutClose()

        #expect(controller.resident.retired)
        #expect(controller.resident.runtimePoisoned)
        #expect(controller.runtimeQuarantined)
        #expect(controller.runtimeQuarantine.isQuarantined)
        #expect(controller.resident.cachedEngine == nil)
        #expect(controller.resident.warmedModelPath == nil)
        #expect(library.closeSessionCount == 0, "the latch drops the engine without closing it")
        let missingURL = URL(fileURLWithPath: "/tmp/mimidasu-latch-after-\(UUID().uuidString).gguf")
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: missingURL) == nil)
        let borrow = await controller.resident.borrowForSession(modelURL: modelFileURL)
        #expect(borrow.build.engine == nil && borrow.build.failure == nil)
        #expect(factoryCalls.withLock { count in count } == 1, "no builder call after the latch")
    }

    @Test("a default-constructed controller resolves its engine through the resident default builder")
    func defaultControllerCheckoutUsesFactoryDefault() async {
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue()
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-default-checkout-missing-\(UUID().uuidString).gguf")

        await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: missingURL) { true }
        }

        #expect(unavailable.count == 1, "the failure surfaces on the unavailable channel")
    }
}
