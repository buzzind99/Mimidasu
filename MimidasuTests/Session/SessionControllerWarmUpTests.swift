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
        let good = ScriptedASREngine(log: log)
        let bad = ScriptedASREngine(log: log, prepareError: .createFailed("no session"))
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory")
                return ASREngineBuild(engine: call == 2 ? bad : good)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(
            controller.warmedModelPath == nil,
            "the failed swap forgets the previously warmed path"
        )

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(factoryCalls.withLock { count in count } == 3, "the old path reloads")
        #expect(controller.warmedModelPath == warmUpModelURL.path)
    }

    /// The schedule-only entry claims the slot and spawns the load, then
    /// returns without awaiting it; the retained task clears its own slot
    /// on completion, and a repeat schedule for the warmed path spawns
    /// nothing.
    @Test("scheduling a warm-up returns without joining the load")
    func scheduleWarmUpReturnsWithoutJoining() async {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let engine = ScriptedASREngine(log: log)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                log.record("factory")
                release.wait()
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        defer { release.signal() }

        let task = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)

        #expect(task != nil)
        #expect(
            await pollUntil { log.names.contains("factory") },
            "the spawned load is in flight while schedule already returned"
        )
        #expect(controller.warmUpTask != nil, "the task is retained for joiners")

        release.signal()
        await task?.value

        #expect(controller.warmedModelPath == warmUpModelURL.path)
        #expect(controller.warmUpTask == nil, "the task cleared its own retained slot")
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
        let bad = ScriptedASREngine(log: log, prepareError: .createFailed("no session"))
        let good = ScriptedASREngine(log: log)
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
            warmUpEnabled: { true }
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
        #expect(controller.warmUpTask != nil, "the successor owns the retained slot")

        release.signal()
        await predecessor.value
        await successor.value

        #expect(factoryCalls.withLock { count in count } == 2, "both warm-ups ran")
        #expect(
            log.names == ["factory", "engine.prepare", "factory", "engine.prepare"],
            "the successor loaded only after its failed predecessor settled"
        )
        #expect(controller.warmedModelPath == successorURL.path, "the successor recorded its path")
        #expect(controller.warmUpTask == nil, "the successor cleared the retained slot")
    }

    /// The failed begin build attempted the native load and left nothing
    /// warmed: a previously recorded warmed path is forgotten so the
    /// next warm-up reloads instead of trusting it.
    @Test("a failed begin build clears the warmed path")
    func beginBuildFailureClearsWarmedPath() async throws {
        let log = CallLog()
        let good = ScriptedASREngine(log: log)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory")
                return call == 1 ? ASREngineBuild(engine: good) : ASREngineBuild(failure: .createFailed("no session"))
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: warmUpModelURL, modelID: sessionModelID)
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(unavailable == [error])
        #expect(
            controller.warmedModelPath == nil,
            "the failed begin build forgets the warmed path"
        )
    }

    /// A DEBUG mock fallback during `begin` for a requested model means the
    /// native build was attempted after the factory evicted the previously
    /// warmed engine: the recorded warm path is stale and must be forgotten
    /// so a later warm-up for the old model reloads in the background.
    @Test("a mock-fallback begin for a requested model clears the warmed path")
    func beginMockFallbackClearsWarmedPath() async throws {
        let log = CallLog()
        let warm = ScriptedASREngine(log: log, isMock: false)
        let fallback = ScriptedASREngine(log: log, isMock: true)
        let failure = ASREngineError.createFailed("native load failed")
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory")
                if call == 2 {
                    return ASREngineBuild(engine: fallback, failure: failure)
                }
                return ASREngineBuild(engine: warm)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var chosenIsMock = false
        var chosenFailure: ASREngineError?
        controller.onEngineChosen = { isMock, _, mockFailure in
            chosenIsMock = isMock
            chosenFailure = mockFailure
        }

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")
        let started = try await controller.begin(modelURL: otherURL, modelID: sessionModelID)

        #expect(started)
        #expect(chosenIsMock)
        #expect(chosenFailure == failure)
        #expect(
            controller.warmedModelPath == nil,
            "the mock fallback evicted the previously warmed engine"
        )

        let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(reload != nil, "the forgotten path schedules a fresh load")
        await reload?.value
        #expect(factoryCalls.withLock { count in count } == 3, "the old path reloads")
        #expect(controller.warmedModelPath == warmUpModelURL.path)
    }

    /// A mock built for no requested model never touched the factory cache:
    /// the previously warmed path stays recorded and a repeat warm-up for it
    /// remains a no-op.
    @Test("a mock begin without a requested model keeps the warmed path")
    func beginMockWithoutModelKeepsWarmedPath() async throws {
        let log = CallLog()
        let warm = ScriptedASREngine(log: log, isMock: false)
        let modelLessMock = ScriptedASREngine(log: log, isMock: true)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { modelURL, _ in
                factoryCalls.withLock { count in count += 1 }
                if modelURL == nil {
                    return ASREngineBuild(engine: modelLessMock)
                }
                return ASREngineBuild(engine: warm)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        let started = try await controller.begin(modelURL: nil, modelID: sessionModelID)

        #expect(started)
        #expect(
            controller.warmedModelPath == warmUpModelURL.path,
            "a mock with no model leaves the warm cache and its path intact"
        )
        #expect(
            controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL) == nil,
            "the recorded path still short-circuits a repeat warm-up"
        )
        #expect(factoryCalls.withLock { count in count } == 2)
    }

    /// `begin` that gets past the build but fails to start capture still
    /// evicted the previously warmed engine: the stale warm path is forgotten
    /// and a later warm-up reloads.
    @Test("a begin whose capture start fails clears the warmed path")
    func beginCaptureFailureClearsWarmedPath() async {
        let log = CallLog()
        let native = ScriptedASREngine(log: log, isMock: false)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                factoryCalls.withLock { count in count += 1 }
                return ASREngineBuild(engine: native)
            },
            makeCapture: {
                ScriptedCapture(log: log, startError: CaptureError.setupFailed("capture denied"))
            },
            warmUpEnabled: { true }
        )

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")
        await #expect(throws: CaptureError.self) {
            _ = try await controller.begin(modelURL: otherURL, modelID: sessionModelID)
        }

        #expect(
            controller.warmedModelPath == nil,
            "the failed acquisition forgets the warmed path"
        )
        let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(reload != nil, "the forgotten path schedules a fresh load")
        await reload?.value
        #expect(factoryCalls.withLock { count in count } == 3, "the old path reloads")
        #expect(controller.warmedModelPath == warmUpModelURL.path)
    }

    /// A native build whose `openStream` throws also forgets the warmed path.
    @Test("a begin whose openStream fails clears the warmed path")
    func beginOpenStreamFailureClearsWarmedPath() async throws {
        let log = CallLog()
        let failure = ASREngineError.createFailed("stream open failed")
        let native = ScriptedASREngine(log: log, openStreamError: failure, isMock: false)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                factoryCalls.withLock { count in count += 1 }
                return ASREngineBuild(engine: native)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { error in unavailable.append(error) }

        await controller.warmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(controller.warmedModelPath == warmUpModelURL.path)

        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: otherURL, modelID: sessionModelID)
        }
        let error = try #require(thrown)

        #expect(error == failure)
        #expect(unavailable == [failure], "the engine error surfaces on the unavailable channel")
        #expect(
            controller.warmedModelPath == nil,
            "the failed acquisition forgets the warmed path"
        )
        let reload = controller.scheduleWarmUpIfNeeded(modelURL: warmUpModelURL)
        #expect(reload != nil, "the forgotten path schedules a fresh load")
        await reload?.value
        #expect(factoryCalls.withLock { count in count } == 3, "the old path reloads")
        #expect(controller.warmedModelPath == warmUpModelURL.path)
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
            warmUpEnabled: { true }
        )

        let started = try await native.begin(modelURL: modelFileURL, modelID: sessionModelID)

        #expect(started)
        #expect(native.warmedModelPath == modelFileURL.path)

        let mockLog = CallLog()
        let mock = ScriptedASREngine(log: mockLog)
        let mockController = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: mock) },
            makeCapture: { ScriptedCapture(log: mockLog) },
            warmUpEnabled: { true }
        )

        let mockStarted = try await mockController.begin(modelURL: warmUpModelURL, modelID: sessionModelID)

        #expect(mockStarted)
        #expect(mockController.warmedModelPath == nil, "a mock loads nothing, so it records nothing")
    }
}
