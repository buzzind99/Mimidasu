import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Warm-up scheduling seams beyond the basic prepare-once coverage: the
/// schedule-only entry, the failed-swap warmed-path clearing, and the
/// `begin` refusal while a checkout owns the factory engine.
@MainActor
@Suite("SessionController warm-up scheduling")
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

    /// A checkout owns the factory engine exclusively: `begin` refuses
    /// while one is in flight, before building an engine or starting
    /// capture against the checked-out engine.
    @Test("begin refuses while a checkout owns the factory engine")
    func beginThrowsWhileCheckoutInProgress() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = factoryCalls.withLock { count in count += 1; return count }
                if call == 1 {
                    release.wait()
                }
                return ASREngineBuild(engine: crispEngine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        defer { release.signal() }
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }

        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: modelFileURL) { true }
        }
        #expect(
            await pollUntil { factoryCalls.withLock { count in count } == 1 },
            "the checkout build is in flight"
        )

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: modelFileURL, modelID: sessionModelID)
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(unavailable == [error], "the refusal surfaces on the unavailable channel")
        #expect(
            factoryCalls.withLock { count in count } == 1,
            "begin refused before building an engine"
        )
        #expect(log.names.isEmpty, "begin started no capture against the checked-out engine")

        release.signal()
        _ = try await checkout.value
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

    /// The symmetric claim: begin holds `beginInProgress` from entry
    /// (before its transition-tail wait) until exit, so a checkout
    /// requested while begin is suspended refuses instead of swapping
    /// the engine under begin's build.
    @Test("checkout refuses while a begin is in flight")
    func checkoutThrowsWhileBeginInProgress() async throws {
        let log = CallLog()
        let mock = ScriptedASREngine(log: log)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: mock) },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        let gateOpen = Mutex(false)
        defer { gateOpen.withLock { isOpen in isOpen = true } }
        controller.transitionTail = Task.detached {
            while !gateOpen.withLock({ isOpen in isOpen }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }

        let beginTask = Task {
            try await controller.begin(modelURL: warmUpModelURL, modelID: sessionModelID)
        }
        var spins = 0
        while !controller.beginInProgress, spins < 1000 {
            await Task.yield()
            spins += 1
        }
        #expect(controller.beginInProgress, "begin claimed its slot at entry")

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }
        let error = try #require(thrown)
        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(unavailable == [error], "the refusal surfaces on the unavailable channel")
        #expect(!controller.checkoutInProgress, "the refused checkout never claimed the factory")

        gateOpen.withLock { isOpen in isOpen = true }
        let started = try await beginTask.value
        #expect(started)
        #expect(!controller.beginInProgress, "begin released its claim on exit")
    }
}
