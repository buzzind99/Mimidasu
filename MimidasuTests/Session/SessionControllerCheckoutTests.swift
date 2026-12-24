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
        let (_, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factory = CheckoutEngineFactory(
            library: library, modelFileURL: modelFileURL, log: log,
            release: release, includeAllowMock: true
        )
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, allowMock in factory.makeEngine(url: url, allowMock: allowMock) },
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
        #expect(await pollUntil { log.names.contains("factory mimidasu-warmup.gguf allowMock=false") })
        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: otherURL) { true }
        }
        #expect(await pollUntil { controller.resident.checkoutInProgress })
        #expect(
            log.names == ["factory mimidasu-warmup.gguf allowMock=false"],
            "checkout waits for the warm-up instead of loading in parallel"
        )

        release.signal()
        _ = await warmUp.value
        let loan = try await checkout.value

        let built = factory.builtEngines
        #expect(built.count == 2)
        let warmEngine = built[0]
        let checkoutEngine = built[1]
        #expect(!(warmEngine === checkoutEngine))
        #expect(loan.engine === checkoutEngine)
        #expect(log.names == [
            "factory mimidasu-warmup.gguf allowMock=false",
            "factory mimidasu-warmup-other.gguf allowMock=false"
        ], "loads run one after another, never in parallel")
        #expect(library.closeSessionCount == 1, "the different-path checkout closes the warm engine")
        #expect(library.openSessionCount == 2, "each engine prepared its own session")
        #expect(resolvedIsMock == false && resolvedURL == otherURL)
        #expect(!chosenFired, "checkout never fires onEngineChosen")
        #expect(crispEngineState(checkoutEngine) { current in current.finishing })
        #expect(controller.resident.importLeaseHeld, "the delivered checkout holds its import lease")

        // While the import lease is held, a warm-up request is swallowed; the
        // warmed path names the checked-out model, so a warm-up after release
        // does not call the builder again.
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(log.names.count == 2)
        controller.releaseImportLease(loan.lease)
        #expect(!controller.resident.importLeaseHeld)
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(log.names.count == 2)
    }

    @Test("a warm-up spawned behind a predecessor is joined by an immediate checkout")
    func checkoutJoinsWarmUpSpawnedBehindPredecessor() async throws {
        let library = FakeCrispASRLibrary()
        let (_, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factory = CheckoutEngineFactory(
            library: library, modelFileURL: modelFileURL, log: log,
            release: release, includeAllowMock: false
        )
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, allowMock in factory.makeEngine(url: url, allowMock: allowMock) },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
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
        #expect(controller.resident.warmUpTask != nil, "the successor owns the retained slot")
        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: checkoutURL) { true }
        }
        #expect(
            await pollUntil { controller.resident.checkoutInProgress },
            "checkout claimed the slot behind the parked predecessor"
        )
        #expect(
            log.names == ["factory mimidasu-warmup.gguf"],
            "neither the successor load nor the checkout build starts beside the predecessor"
        )

        release.signal()
        _ = await predecessor.value
        await successor.value
        let loan = try await checkout.value

        let built = factory.builtEngines
        #expect(built.count == 3)
        #expect(loan.engine === built[2])
        #expect(log.names == [
            "factory mimidasu-warmup.gguf",
            "factory mimidasu-warmup-other.gguf",
            "factory mimidasu-warmup-third.gguf"
        ], "loads run strictly one after another")
        #expect(library.closeSessionCount == 2, "each changed-path swap closes the stale engine")
        #expect(library.openSessionCount == 3, "each engine prepared its own session")
        controller.releaseImportLease(loan.lease)
    }

    @Test("checkout rejects a mock engine through onEngineUnavailable")
    func checkoutRejectsMockEngine() async throws {
        let log = CallLog()
        let mock = ScriptedASREngine(log: log, isMock: true)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: mock) },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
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
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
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

    /// A build failure for a different path clears the previously warmed
    /// path: the stale engine was evicted before the failed build, so the
    /// old path must not be trusted afterwards.
    @Test("a checkout build failure for a changed path clears the warmed path")
    func checkoutBuildFailureForChangedPathClearsWarmedPath() async throws {
        let log = CallLog()
        let good = ScriptedASREngine(log: log, isMock: false)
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
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        var unavailable: [ASREngineError] = []
        var resolvedFired = false
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, _ in resolvedFired = true }
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: otherURL) { true }
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(unavailable == [error])
        #expect(!resolvedFired, "a failed build never resolves the checkout")
        #expect(
            controller.resident.warmedModelPath == nil,
            "the failed build forgets the previously warmed path"
        )

        let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(reload != nil, "the forgotten path schedules a fresh load")
        await reload?.value
        #expect(factoryCalls.withLock { count in count } == 3, "the warmed path reloaded")
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)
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
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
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

    @Test("checkout refuses while a model update is in flight without building or claiming")
    func checkoutRefusesDuringModelUpdate() async {
        let log = CallLog()
        let calls = Mutex(0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.isModelUpdateInFlight = { true }
        let failure = ASREngineError.createFailed("Model update in progress")

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }

        #expect(thrown == failure)
        #expect(unavailable == [failure], "the refusal surfaces once on the unavailable channel")
        #expect(calls.withLock { count in count } == 0)
        #expect(log.names.isEmpty)
        #expect(!controller.resident.checkoutInProgress)
        #expect(!controller.resident.importLeaseHeld && !controller.resident.hasActiveLease)
        #expect(controller.resident.cachedEngine == nil)
    }

    @Test("checkout refuses with the restart message once the runtime is quarantined")
    func checkoutRefusesWhenQuarantined() async {
        let quarantine = ASRRuntimeQuarantine()
        let log = CallLog()
        let calls = Mutex(0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: quarantine
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        quarantine.latch()
        let expected = ASREngineError.createFailed(ASRRuntimeQuarantine.restartMessage)

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }

        #expect(thrown == expected)
        #expect(unavailable == [expected], "the quarantine refusal surfaces on the unavailable channel")
        #expect(calls.withLock { count in count } == 0)
        #expect(log.names.isEmpty)
        #expect(!controller.resident.checkoutInProgress)
        #expect(!controller.resident.importLeaseHeld && !controller.resident.hasActiveLease)
        #expect(controller.runtimeQuarantined)
    }
}

/// A scripted engine factory for the checkout suites: fresh real
/// `CrispASREngine` doubles over one fake library and model file, logging
/// each build and optionally parking the first one.
private final class CheckoutEngineFactory: @unchecked Sendable {
    let library: FakeCrispASRLibrary
    let log: CallLog
    let release: DispatchSemaphore?

    private let modelFileURL: URL
    private let includeAllowMock: Bool
    private let calls = Mutex(0)
    private let engines = Mutex<[CrispASREngine]>([])

    init(
        library: FakeCrispASRLibrary, modelFileURL: URL, log: CallLog,
        release: DispatchSemaphore?, includeAllowMock: Bool
    ) {
        self.library = library
        self.modelFileURL = modelFileURL
        self.log = log
        self.release = release
        self.includeAllowMock = includeAllowMock
    }

    var builtEngines: [CrispASREngine] {
        engines.withLock { list in list }
    }

    func makeEngine(url: URL?, allowMock: Bool) -> ASREngineBuild {
        let call = calls.withLock { count -> Int in
            count += 1
            return count
        }
        let name = url?.lastPathComponent ?? "nil"
        if includeAllowMock {
            log.record("factory \(name) allowMock=\(allowMock)")
        } else {
            log.record("factory \(name)")
        }
        if call == 1 {
            release?.wait()
        }
        do {
            let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
            engines.withLock { list in list.append(engine) }
            return ASREngineBuild(engine: engine)
        } catch {
            return ASREngineBuild(failure: .createFailed(error.localizedDescription))
        }
    }
}
