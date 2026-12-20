import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
@Suite("SessionController checkout", Tier2Trait())
struct SessionControllerCheckoutTests {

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

    // MARK: - checkoutWarmEngine

    @Test("checkout joins the in-flight warm-up instead of loading in parallel")
    func checkoutJoinsWarmUpPredecessor() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, allowMock in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory \(url?.lastPathComponent ?? "nil") allowMock=\(allowMock)")
                if call == 1 {
                    release.wait()
                }
                return ASREngineBuild(engine: crispEngine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        defer { release.signal() }
        var resolvedIsMock: Bool?
        var resolvedURL: URL?
        var chosenFired = false
        controller.onCheckoutResolved = { isMock, url in
            resolvedIsMock = isMock
            resolvedURL = url
        }
        controller.onEngineChosen = { _, _, _ in chosenFired = true }
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        let warmUp = Task { await controller.warmUpIfNeeded(modelURL: warmUpModelURL) }
        #expect(
            await pollUntil { log.names.contains("factory mimidasu-warmup.gguf allowMock=false") },
            "the warm-up factory call is in flight"
        )
        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: otherURL) { true }
        }
        #expect(await pollUntil { controller.checkoutInProgress }, "checkout claimed the slot behind the parked warm-up")
        #expect(
            log.names == ["factory mimidasu-warmup.gguf allowMock=false"],
            "checkout waits for the warm-up instead of loading in parallel"
        )

        release.signal()
        _ = await warmUp.value
        let checkedOut = try await checkout.value

        #expect(checkedOut === crispEngine)
        #expect(log.names == [
            "factory mimidasu-warmup.gguf allowMock=false",
            "factory mimidasu-warmup-other.gguf allowMock=false"
        ], "loads run one after another, never in parallel")
        #expect(library.openSessionCount == 1, "the checkout prepare reuses the warm session")
        #expect(resolvedIsMock == false && resolvedURL == otherURL)
        #expect(!chosenFired, "checkout never fires onEngineChosen")
        #expect(
            crispEngineState(crispEngine) { current in current.finishing },
            "checkout latches streaming off for exclusive use"
        )

        // The warmed path now names the checked-out model: a warm-up for it
        // does not call the factory again.
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(log.names.count == 2)
    }

    @Test("a warm-up spawned behind a predecessor is joined by an immediate checkout")
    func checkoutJoinsWarmUpSpawnedBehindPredecessor() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory \(url?.lastPathComponent ?? "nil")")
                if call == 1 {
                    release.wait()
                }
                return ASREngineBuild(engine: crispEngine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        defer { release.signal() }
        let successorURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")
        let checkoutURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-third.gguf")

        let predecessor = Task { await controller.warmUpIfNeeded(modelURL: warmUpModelURL) }
        #expect(
            await pollUntil { log.names.contains("factory mimidasu-warmup.gguf") },
            "the predecessor load is in flight"
        )
        // Claim the successor slot synchronously on the main actor before
        // spawning the checkout: the checkout is then guaranteed to observe
        // the successor's retained task and join it while the successor
        // itself is suspended on the predecessor inside its task.
        let successor = try #require(
            controller.scheduleWarmUpIfNeeded(modelURL: successorURL),
            "the successor claims the warm-up slot"
        )
        #expect(controller.warmUpTask != nil, "the successor owns the retained slot")
        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: checkoutURL) { true }
        }
        #expect(await pollUntil { controller.checkoutInProgress }, "checkout claimed the slot behind the parked predecessor")
        #expect(
            log.names == ["factory mimidasu-warmup.gguf"],
            "neither the successor load nor the checkout build starts beside the predecessor"
        )

        release.signal()
        _ = await predecessor.value
        await successor.value
        let checkedOut = try await checkout.value

        #expect(checkedOut === crispEngine)
        #expect(log.names == [
            "factory mimidasu-warmup.gguf",
            "factory mimidasu-warmup-other.gguf",
            "factory mimidasu-warmup-third.gguf"
        ], "loads run strictly one after another")
        #expect(library.openSessionCount == 1, "one session served every load")
    }

    @Test("checkout rejects a mock engine through onEngineUnavailable")
    func checkoutRejectsMockEngine() async throws {
        let log = CallLog()
        let mock = ScriptedASREngine(log: log, isMock: true)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: mock) },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var unavailable: [ASREngineError] = []
        var resolvedFired = false
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, _ in resolvedFired = true }

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }

        let error = try #require(thrown)
        #expect(unavailable == [error], "the rejection surfaces on the unavailable channel")
        #expect(!resolvedFired)
        guard case .createFailed = error else {
            Issue.record("expected a synthesized .createFailed, got \(error)")
            return
        }
    }

    @Test("checkout preserves the build failure when no engine resolves")
    func checkoutPreservesBuildFailure() async throws {
        let failure = ASREngineError.runtimeNotFound("missing dylib")
        let log = CallLog()
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(failure: failure) },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { buildFailure in unavailable.append(buildFailure) }

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }

        let error = try #require(thrown)
        #expect(error == failure, "the typed build failure is preserved")
        #expect(unavailable == [failure])
    }

    /// A build failure for the very path recorded as warmed still forgets
    /// it: the build attempted the native load and left the factory without
    /// a warmed engine, so a later warm-up must reload rather than trust
    /// the stale record.
    @Test("a checkout build failure for the warmed path clears the warmed path")
    func checkoutBuildFailureForWarmedPathClearsWarmedPath() async throws {
        let log = CallLog()
        let good = ScriptedASREngine(log: log)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                if call == 2 {
                    return ASREngineBuild(failure: .createFailed("no session"))
                }
                return ASREngineBuild(engine: good)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var unavailable: [ASREngineError] = []
        var resolvedFired = false
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, _ in resolvedFired = true }

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(unavailable == [error])
        #expect(!resolvedFired, "a failed build never resolves the checkout")
        #expect(
            controller.warmedModelPath == nil,
            "the failed build forgets the recorded path even for the same model"
        )

        let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(reload != nil, "the forgotten path schedules a fresh load")
        await reload?.value
        #expect(factoryCalls.withLock { count in count } == 3, "the warmed path reloaded")
        #expect(controller.warmedModelPath == warmUpModelURL.path)
    }

    @Test("checkout aborts with CancellationError when shouldContinue turns false")
    func checkoutAbortsOnShouldContinueFalse() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let checkpoints = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, allowMock in
                log.record("factory allowMock=\(allowMock)")
                return ASREngineBuild(engine: crispEngine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var resolvedFired = false
        controller.onCheckoutResolved = { _, _ in resolvedFired = true }

        await #expect(throws: CancellationError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) {
                checkpoints.withLock { count in count += 1; return count < 3 }
            }
        }

        #expect(log.names == ["factory allowMock=false"], "the build ran before the aborting checkpoint")
        #expect(
            !resolvedFired,
            "resolution fires only on delivery — this checkout aborted before prepare"
        )
        #expect(library.openSessionCount == 0, "prepare never ran")
    }
}
