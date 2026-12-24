import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The checkout-in-progress claim: while a checkout owns the resident
/// engine, a warm-up request for another path is swallowed instead of
/// spawning a load that would swap the engine under the checkout's
/// prepare; once the checkout returns, warm-ups spawn again. The symmetric
/// begin claim and checkout refusal while a begin is in flight live here too.
@MainActor
@Suite("SessionController checkout claim", Tier2Trait())
struct SessionControllerCheckoutClaimTests {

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

    @Test("a warm-up requested during checkout is swallowed and works again afterwards")
    func warmUpDuringCheckoutIsSwallowed() async throws {
        let library = FakeCrispASRLibrary()
        let (_, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factoryCalls = Mutex(0)
        let builtEngines = Mutex<[CrispASREngine]>([])
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, allowMock in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory \(url?.lastPathComponent ?? "nil") allowMock=\(allowMock)")
                if call == 1 {
                    release.wait()
                }
                do {
                    let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                    builtEngines.withLock { list in list.append(engine) }
                    return ASREngineBuild(engine: engine)
                } catch {
                    return ASREngineBuild(failure: .createFailed(error.localizedDescription))
                }
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        defer { release.signal() }
        let checkoutURL = URL(fileURLWithPath: "/tmp/mimidasu-checkout-claim.gguf")
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: checkoutURL) { true }
        }
        #expect(
            await pollUntil { log.names.contains("factory mimidasu-checkout-claim.gguf allowMock=false") },
            "the checkout build is in flight"
        )

        // Requested mid-checkout: must not spawn a competing load.
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: otherURL) == nil)
        #expect(
            log.names == ["factory mimidasu-checkout-claim.gguf allowMock=false"],
            "no warm-up load runs while the checkout owns the resident engine"
        )

        release.signal()
        let loan = try await checkout.value
        let firstCheckoutEngine = try #require(builtEngines.withLock { list in list.first })
        #expect(loan.engine === firstCheckoutEngine)
        #expect(controller.resident.importLeaseHeld, "the delivered checkout still holds its import lease")
        #expect(!controller.resident.checkoutInProgress)

        // A warm-up stays swallowed while the import lease is held...
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(log.names.count == 1)
        // ...and spawns normally once the producer releases its lease.
        controller.releaseImportLease(loan.lease)
        #expect(!controller.resident.importLeaseHeld)
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(log.names == [
            "factory mimidasu-checkout-claim.gguf allowMock=false",
            "factory mimidasu-warmup-other.gguf allowMock=false"
        ])
        #expect(controller.resident.warmedModelPath == otherURL.path)
        #expect(library.closeSessionCount == 1, "the different-path warm-up closed the checked-out engine")
        #expect(library.openSessionCount == 2)
    }

    /// A checkout owns the resident engine exclusively: `begin` refuses
    /// while one is in flight, before building an engine or starting
    /// capture against the checked-out engine.
    @Test("begin refuses while a checkout owns the resident engine")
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
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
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
        #expect(error == .createFailed(
            "Session start refused while an engine checkout is in progress"
        ))
        #expect(unavailable == [error], "the refusal surfaces on the unavailable channel")
        #expect(
            factoryCalls.withLock { count in count } == 1,
            "begin refused before building an engine"
        )
        #expect(log.names.isEmpty, "begin started no capture against the checked-out engine")

        release.signal()
        _ = try await checkout.value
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
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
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
        try #require(
            await pollUntil(timeout: resultTimeout) { controller.resident.beginInProgress },
            "begin claimed its slot at entry"
        )

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: warmUpModelURL) { true }
        }
        let error = try #require(thrown)
        #expect(error == .createFailed(
            "Engine checkout refused while a session start is in progress"
        ))
        #expect(unavailable == [error], "the refusal surfaces exactly once on the unavailable channel")
        #expect(!controller.resident.checkoutInProgress, "the refused checkout never claimed the resident")

        gateOpen.withLock { isOpen in isOpen = true }
        let started = try await beginTask.value
        #expect(started)
        #expect(!controller.resident.beginInProgress, "begin released its claim on exit")
    }
}
