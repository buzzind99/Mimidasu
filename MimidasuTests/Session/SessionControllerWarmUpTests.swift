import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Warm-up scheduling seams beyond the basic prepare-once coverage: the
/// schedule-only entry, the failed-swap and failed-predecessor chains, and
/// the warmed-path clearing on a failed build, a mock fallback, or a
/// failed acquisition in `begin`.
@MainActor
@Suite("SessionController warm-up scheduling", Tier2Trait())
struct SessionControllerWarmUpTests {

    private let warmUpModelURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup.gguf")
    private let sessionModelID = "test-model-GGUF"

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

    /// A failed swap to a new path closes the previously warmed engine, so
    /// the old path must be forgotten too: warming it again reloads instead
    /// of trusting the stale record.
    @Test("a failed warm-up for a new path clears the previously warmed path")
    func warmUpFailureForNewPathClearsPreviousWarmedPath() async {
        let log = CallLog()
        let good = ScriptedASREngine(log: log, isMock: false)
        let bad = ScriptedASREngine(log: log, prepareError: .createFailed("no session"), isMock: false)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory")
                return ASREngineBuild(engine: call == 2 ? bad : good)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)

        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(
            controller.resident.warmedModelPath == nil,
            "the failed swap forgets the previously warmed path"
        )

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(factoryCalls.withLock { count in count } == 3, "the old path reloads")
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)
    }

    /// The schedule-only entry claims the slot and spawns the load, then
    /// returns without awaiting it; the retained task clears its own slot
    /// on completion, and a repeat schedule for the warmed path spawns
    /// nothing.
    @Test("scheduling a warm-up returns without joining the load")
    func scheduleWarmUpReturnsWithoutJoining() async {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                log.record("factory")
                release.wait()
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        defer { release.signal() }

        let task = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)

        #expect(task != nil)
        #expect(
            await pollUntil { log.names.contains("factory") },
            "the spawned load is in flight while schedule already returned"
        )
        #expect(controller.resident.warmUpTask != nil, "the task is retained for joiners")

        release.signal()
        await task?.value

        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)
        #expect(controller.resident.warmUpTask == nil, "the task cleared its own retained slot")
        #expect(
            controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL) == nil,
            "a repeat schedule for the warmed path is a no-op"
        )
        #expect(log.names == ["factory", "engine.prepare"])
    }

    /// A failed predecessor must not strand a successor scheduled behind it:
    /// once the predecessor's prepare fails and clears the slot, the
    /// successor still loads its own path, records it, and clears the slot.
    @Test("a successor warm-up still runs after a failed predecessor and clears the slot")
    func successorWarmUpRunsAfterFailedPredecessor() async throws {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let bad = ScriptedASREngine(log: log, prepareError: .createFailed("no session"), isMock: false)
        let good = ScriptedASREngine(log: log, isMock: false)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory")
                if call == 1 {
                    release.wait()
                    return ASREngineBuild(engine: bad)
                }
                return ASREngineBuild(engine: good)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        defer { release.signal() }
        let successorURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        let predecessor = try #require(
            controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        )
        #expect(
            await pollUntil { log.names.contains("factory") },
            "the predecessor factory call is in flight"
        )
        let successor = try #require(controller.scheduleWarmUpIfNeeded(modelURL: successorURL))
        #expect(controller.resident.warmUpTask != nil, "the successor owns the retained slot")

        release.signal()
        await predecessor.value
        await successor.value

        #expect(factoryCalls.withLock { count in count } == 2, "both warm-ups ran")
        #expect(
            log.names == ["factory", "engine.prepare", "factory", "engine.prepare"],
            "the successor loaded only after its failed predecessor settled"
        )
        #expect(controller.resident.warmedModelPath == successorURL.path, "the successor recorded its path")
        #expect(controller.resident.warmUpTask == nil, "the successor cleared the retained slot")
    }

    /// The `begin` outcomes past the build: a refused build, a mock
    /// fallback for a requested model, a mock with no requested model, a
    /// capture start failure, and an `openStream` failure. Every outcome
    /// except the model-less mock evicted the previously warmed engine,
    /// so the recorded warm path is forgotten (and, where the original
    /// scenario reloaded, a later warm-up reloads the old model); the
    /// model-less mock never touched the resident cache, so the warm path
    /// stays recorded and short-circuits a repeat warm-up.
    enum BeginOutcome: String, CaseIterable, Sendable {
        case buildRefused
        case mockFallback
        case mockNoModelKeeps
        case captureThrows
        case openStreamThrows

        var captureStartError: CaptureError? {
            switch self {
            case .captureThrows:
                .setupFailed("capture denied")
            default:
                nil
            }
        }

        var fallbackFailure: ASREngineError {
            .createFailed("native load failed")
        }

        var streamFailure: ASREngineError {
            .createFailed("stream open failed")
        }
    }

    @Test("begin outcomes apply the warmed-path contract", arguments: BeginOutcome.allCases)
    func beginOutcomeWarmedPathContract(outcome: BeginOutcome) async throws {
        let log = CallLog()
        let factoryCalls = FactoryCallCounter()
        let controller = makeBeginOutcomeController(
            outcome: outcome, log: log, factoryCalls: factoryCalls
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        var chosenIsMock = false
        var chosenFailure: ASREngineError?
        controller.onEngineChosen = { (isMock: Bool, _: URL?, mockFailure: ASREngineError?) in
            chosenIsMock = isMock
            chosenFailure = mockFailure
        }

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)

        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")
        let beginURL = beginURL(for: outcome, otherURL: otherURL)

        switch outcome {
        case .buildRefused:
            let thrown = await #expect(throws: ASREngineError.self) {
                _ = try await controller.begin(modelURL: beginURL, modelID: sessionModelID)
            }
            let error = try #require(thrown)
            guard case .createFailed = error else {
                Issue.record("expected .createFailed, got \(error)")
                return
            }
            #expect(unavailable == [error])
        case .mockFallback:
            let started = try await controller.begin(modelURL: beginURL, modelID: sessionModelID)
            #expect(started)
            #expect(chosenIsMock)
            #expect(chosenFailure == outcome.fallbackFailure)
        case .mockNoModelKeeps:
            let started = try await controller.begin(modelURL: beginURL, modelID: sessionModelID)
            #expect(started)
        case .captureThrows:
            await #expect(throws: CaptureError.self) {
                _ = try await controller.begin(modelURL: beginURL, modelID: sessionModelID)
            }
        case .openStreamThrows:
            let thrown = await #expect(throws: ASREngineError.self) {
                _ = try await controller.begin(modelURL: beginURL, modelID: sessionModelID)
            }
            let error = try #require(thrown)
            #expect(error == outcome.streamFailure)
            #expect(
                unavailable == [outcome.streamFailure],
                "the engine error surfaces on the unavailable channel"
            )
        }

        await assertWarmPathAftermath(
            outcome: outcome, controller: controller, factoryCalls: factoryCalls
        )
    }

    /// Reference box for the engine-factory call counter shared with closures.
    final class FactoryCallCounter: Sendable {
        private let value = Mutex(0)

        func bump() -> Int {
            value.withLock { count in
                count += 1
                return count
            }
        }

        var current: Int {
            value.withLock { count in count }
        }
    }

    private func makeBeginOutcomeController(
        outcome: BeginOutcome, log: CallLog, factoryCalls: FactoryCallCounter
    ) -> SessionController {
        let warmEngine = ScriptedASREngine(log: log, isMock: false)
        let fallbackEngine = ScriptedASREngine(log: log, isMock: true)
        let modelLessEngine = ScriptedASREngine(log: log, isMock: true)
        let streamFailingEngine = ScriptedASREngine(
            log: log, openStreamError: outcome.streamFailure, isMock: false
        )
        return SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { modelURL, _ in
                let call = factoryCalls.bump()
                log.record("factory")
                switch outcome {
                case .buildRefused:
                    if call == 1 {
                        return ASREngineBuild(engine: warmEngine)
                    }
                    return ASREngineBuild(failure: .createFailed("no session"))
                case .mockFallback:
                    if call == 2 {
                        return ASREngineBuild(engine: fallbackEngine, failure: outcome.fallbackFailure)
                    }
                    return ASREngineBuild(engine: warmEngine)
                case .mockNoModelKeeps:
                    if modelURL == nil {
                        return ASREngineBuild(engine: modelLessEngine)
                    }
                    return ASREngineBuild(engine: warmEngine)
                case .captureThrows:
                    return ASREngineBuild(engine: warmEngine)
                case .openStreamThrows:
                    return ASREngineBuild(engine: streamFailingEngine)
                }
            },
            makeCapture: {
                ScriptedCapture(log: log, startError: outcome.captureStartError)
            },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
    }

    private func beginURL(for outcome: BeginOutcome, otherURL: URL) -> URL? {
        switch outcome {
        case .buildRefused:
            otherURL
        case .mockNoModelKeeps:
            nil
        default:
            otherURL
        }
    }

    private func assertWarmPathAftermath(
        outcome: BeginOutcome, controller: SessionController, factoryCalls: FactoryCallCounter
    ) async {
        if outcome == .mockNoModelKeeps {
            #expect(
                controller.resident.warmedModelPath == warmUpModelURL.path,
                "a mock with no model leaves the warm cache and its path intact"
            )
            #expect(
                controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL) == nil,
                "the recorded path still short-circuits a repeat warm-up"
            )
            #expect(factoryCalls.current == 2)
            return
        }
        switch outcome {
        case .buildRefused:
            #expect(
                controller.resident.warmedModelPath == nil,
                "the failed begin build forgets the warmed path"
            )
        case .mockFallback:
            #expect(
                controller.resident.warmedModelPath == nil,
                "the mock fallback evicted the previously warmed engine"
            )
        case .captureThrows, .openStreamThrows:
            #expect(
                controller.resident.warmedModelPath == nil,
                "the failed acquisition forgets the warmed path"
            )
        case .mockNoModelKeeps:
            break
        }
        if outcome == .mockFallback || outcome == .captureThrows
            || outcome == .openStreamThrows
        {
            let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
            #expect(reload != nil, "the forgotten path schedules a fresh load")
            await reload?.value
            #expect(factoryCalls.current == 3, "the old path reloads")
            #expect(controller.resident.warmedModelPath == warmUpModelURL.path)
        }
    }

    /// A native engine that prepared and opened is the warmed engine for
    /// its path, so begin records it; a mock loads nothing and records
    /// nothing.
    @Test("a successful native begin records the warmed path; a mock begin does not")
    func beginSuccessRecordsWarmedPathForNativeOnly() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let nativeLog = CallLog()
        let native = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: crispEngine) },
            makeCapture: { ScriptedCapture(log: nativeLog) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )

        let started = try await native.begin(modelURL: modelFileURL, modelID: sessionModelID)

        #expect(started)
        #expect(native.resident.warmedModelPath == modelFileURL.path)

        let mockLog = CallLog()
        let mock = ScriptedASREngine(log: mockLog)
        let mockController = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: mock) },
            makeCapture: { ScriptedCapture(log: mockLog) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )

        let mockStarted = try await mockController.begin(modelURL: warmUpModelURL, modelID: sessionModelID)

        #expect(mockStarted)
        #expect(mockController.resident.warmedModelPath == nil, "a mock loads nothing, so it records nothing")
    }
}

@MainActor
@Suite("SessionController update gate", Tier2Trait())
struct SessionControllerUpdateGateTests {
    private let warmUpModelURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup.gguf")

    @Test("a held update target freezes warm-up and defers other-model warm-up through the controller")
    func holdUpdateTargetDefersOtherWarmUp() async {
        let log = CallLog()
        let factoryCalls = SessionControllerWarmUpTests.FactoryCallCounter()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                _ = factoryCalls.bump()
                log.record("factory")
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        let targetURL = URL(fileURLWithPath: "/tmp/mimidasu-update-target.gguf")
        let liteURL = URL(fileURLWithPath: "/tmp/mimidasu-update-lite.gguf")
        await controller.warmUpIfNeeded(modelURL: targetURL)
        #expect(controller.resident.warmedModelPath == targetURL.path)

        controller.holdUpdateTarget(targetURL.path)
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: targetURL) == nil)
        await controller.warmUpIfNeeded(modelURL: liteURL)

        #expect(factoryCalls.current == 1, "the held target was neither rebuilt nor evicted")
        #expect(log.names == ["factory", "engine.prepare"])
        #expect(controller.resident.cachedEngine === engine)
        #expect(controller.resident.cachedPath == targetURL.path)
        #expect(controller.resident.warmedModelPath == targetURL.path)
        #expect(controller.releaseUpdateHold() == liteURL.path)

        let outcome = await controller.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(outcome == .evicted)
        #expect(controller.resident.cachedEngine == nil)
        #expect(controller.resident.warmedModelPath == nil)
    }

    @Test("a quarantined controller refuses warm-up scheduling until reset")
    func quarantineBlocksWarmUpScheduling() async {
        let quarantine = ASRRuntimeQuarantine()
        let log = CallLog()
        let factoryCalls = SessionControllerWarmUpTests.FactoryCallCounter()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                _ = factoryCalls.bump()
                log.record("factory")
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: quarantine
        )
        quarantine.latch()

        #expect(controller.runtimeQuarantine === quarantine)
        #expect(controller.runtimeQuarantined)
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL) == nil)
        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(factoryCalls.current == 0)
        #expect(log.names.isEmpty)
        #expect(controller.resident.warmedModelPath == nil)
        #expect(
            await controller.prepareUpdateEviction(targetPath: warmUpModelURL.path) == .runtimePoisoned
        )

        quarantine.resetForTesting()
        #expect(!controller.runtimeQuarantined)
        let task = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(task != nil)
        await task?.value
        #expect(controller.resident.warmedModelPath == warmUpModelURL.path)
        #expect(factoryCalls.current == 1)
    }
}
