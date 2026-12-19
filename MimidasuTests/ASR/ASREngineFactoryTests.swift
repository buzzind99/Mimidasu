import Foundation
@testable import Mimidasu
import Testing

/// Tests `ASREngineFactory`'s decision table: mock/nil fallbacks, warm-cache
/// reuse, and stale-model retirement. The warm paths need the native dylib to
/// bind — when it can't (no `MIMIDASU_ASR_DYLIB`, no local/frameworks checkout),
/// those tests are gated off by `.enabled(if:)` over the shared probe
/// `TestEnvironment.nativeASRDylibAvailable` (documented environment
/// exclusion); the mock/nil fallbacks run everywhere.
///
/// The suite is serialized: the factory's warm engine is a process global,
/// so its tests must not race each other. No other suite drives the real
/// factory — the session tests inject their own engine factories. Quit-time
/// tests inject a no-op/recording `shutdownRuntime`: freeing the
/// process-global VAD cache while the parallel live suite uses it is exactly
/// the cross-suite race retirement must not cause.
@Suite("ASREngineFactory", .serialized, Tier1Trait(), .timeLimit(.minutes(2)))
struct ASREngineFactoryTests {

    /// Re-arms the factory's warm cache before every test: retirement
    /// (`retireWarmEngine`) is process-sticky by design, and a previous
    /// test's retire/defer cleanup must not leave the factory handing out
    /// nils to the next one.
    init() {
        ASREngineFactory.rearmWarmCacheForTesting()
    }

    // MARK: - Fixtures

    struct AllowMockRow: Sendable {
        let summary: String
        let allowMock: Bool
        let expectsMock: Bool
    }

    struct FallbackRow: Sendable {
        let summary: String
        let allowMock: Bool
        let policy: ASREngineFactory.FallbackPolicy
        let expectsMock: Bool
    }

    /// Unique per call: the factory's warm cache is keyed on the path string
    /// only, and a fresh path isolates each test from other suites' warm-ups.
    private func uniqueModelURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mimidasu-factory-\(UUID().uuidString).gguf")
    }

    // MARK: - nil model URL

    @Test("a nil model URL honors the allow-mock flag", arguments: [
        AllowMockRow(summary: "mocks allowed return a mock", allowMock: true, expectsMock: true),
        AllowMockRow(summary: "mocks forbidden return nil", allowMock: false, expectsMock: false)
    ])
    func nilModelURLHonorsAllowMock(row: AllowMockRow) {
        let build = ASREngineFactory.makeEngine(modelURL: nil, allowMock: row.allowMock)

        if row.expectsMock {
            #expect(build.engine is MockASREngine, "\(row.summary)")
            #expect(build.engine?.isMock == true)
            #expect(build.failure == nil, "a missing model is not a load failure")
        } else {
            #expect(build.engine == nil, "\(row.summary)")
            #expect(build.failure == nil, "an absent model is not a load failure")
        }
    }

    @Test("a nil model URL in a mock-refusing build builds nothing")
    func nilModelURLHonorsFailPolicy() {
        let build = ASREngineFactory.makeEngine(
            modelURL: nil, allowMock: true, policy: .fail
        )

        #expect(
            build.engine == nil,
            "a mock-refusing build must not start a session on fabricated transcripts"
        )
        #expect(
            build.failure == nil,
            "an absent model is not a load failure, so the caller maps the attempt to its needs-model path"
        )
    }

    // MARK: - dylib unavailable → mock fallback, no caching

    @Test(
        "an unavailable dylib falls back to fresh mocks, uncached",
        .enabled(if: !TestEnvironment.nativeASRDylibAvailable)
    )
    func dylibUnavailableFallsBackToFreshMocks() {
        let url = uniqueModelURL()
        let first = ASREngineFactory.makeEngine(modelURL: url, allowMock: true, policy: .mock)
        let second = ASREngineFactory.makeEngine(modelURL: url, allowMock: true, policy: .mock)

        #expect(first.engine is MockASREngine)
        #expect(second.engine is MockASREngine)
        #expect(!(first.engine === second.engine), "mocks are never cached")
        #expect(first.failure != nil, "the real load failure is carried, not discarded")
    }

    @Test(
        "an unavailable dylib without mocks returns nil",
        .enabled(if: !TestEnvironment.nativeASRDylibAvailable)
    )
    func dylibUnavailableWithoutMockReturnsNil() {
        let build = ASREngineFactory.makeEngine(
            modelURL: uniqueModelURL(), allowMock: false, policy: .mock
        )

        #expect(build.engine == nil)
        #expect(build.failure != nil, "the refusal still reports the real reason")
    }

    // MARK: - dylib available → native engine + warm cache

    @Test(
        "an available dylib returns a native engine even for a missing model",
        .enabled(if: TestEnvironment.nativeASRDylibAvailable)
    )
    func dylibAvailableReturnsNativeEngine() {
        let build = ASREngineFactory.makeEngine(modelURL: uniqueModelURL(), allowMock: false)

        #expect(build.engine != nil, "init binds the dylib; model existence is prepare-time")
        #expect(build.engine?.isMock == false)
        #expect(build.failure == nil)
    }

    @Test(
        "the same model path reuses the process-warm engine",
        .enabled(if: TestEnvironment.nativeASRDylibAvailable)
    )
    func sameModelPathReusesWarmEngine() throws {
        let url = uniqueModelURL()
        let first = try #require(
            ASREngineFactory.makeEngine(modelURL: url, allowMock: true).engine,
            "the warm path must build an engine, not fall back to nil"
        )
        let second = try #require(
            ASREngineFactory.makeEngine(modelURL: url, allowMock: true).engine,
            "the second attempt must hand back the warm engine, not nil"
        )

        #expect(!first.isMock, "the warm engine is the native engine, not a mock substitute")
        #expect(first === second, "same model path must reuse the process-warm engine")
    }

    @Test(
        "a changed model path retires the stale engine",
        .enabled(if: TestEnvironment.nativeASRDylibAvailable)
    )
    func changedModelPathRetiresStaleEngine() throws {
        let firstURL = uniqueModelURL()
        let stale = try #require(
            ASREngineFactory.makeEngine(modelURL: firstURL, allowMock: true).engine,
            "the first path must build an engine, not fall back to nil"
        )

        let secondURL = uniqueModelURL()
        let replacement = try #require(
            ASREngineFactory.makeEngine(modelURL: secondURL, allowMock: true).engine,
            "the second path must build an engine, not fall back to nil"
        )
        let warm = try #require(
            ASREngineFactory.makeEngine(modelURL: secondURL, allowMock: true).engine,
            "the replacement must stay warm for its path"
        )

        #expect(!stale.isMock, "the first path builds the native engine")
        #expect(!replacement.isMock, "the second path builds the native engine")
        #expect(!(stale === replacement), "a changed model path retires the stale engine")
        #expect(warm === replacement, "the replacement becomes the warm engine for its path")
    }

    @Test("a native construction failure follows the allow-mock and fallback policy", arguments: [
        FallbackRow(
            summary: "a mock-permitting build falls back to a mock",
            allowMock: true, policy: .mock, expectsMock: true
        ),
        FallbackRow(
            summary: "a mock-refusing build reports the failure instead",
            allowMock: true, policy: .fail, expectsMock: false
        ),
        FallbackRow(
            summary: "a caller that forbids mocks never gets one",
            allowMock: false, policy: .mock, expectsMock: false
        )
    ])
    func nativeConstructionFailureFollowsPolicy(row: FallbackRow) {
        let detail = "dlopen(libcrispasr.dylib): built for a newer macOS"
        let build = ASREngineFactory.makeEngine(
            modelURL: uniqueModelURL(),
            allowMock: row.allowMock,
            policy: row.policy,
            makeNative: { _ in throw ASREngineError.runtimeNotFound(detail) }
        )

        if row.expectsMock {
            #expect(build.engine is MockASREngine, "\(row.summary)")
        } else {
            #expect(build.engine == nil, "\(row.summary)")
        }
        #expect(
            build.failure == .runtimeNotFound(detail),
            "\(row.summary): the captured runtimeNotFound reason is carried unchanged"
        )
        #expect(
            build.failure?.errorDescription?.contains(detail) == true,
            "the dlerror detail surfaces in the full description"
        )
    }

    @Test("an unexpected construction error is reported as createFailed")
    func unexpectedConstructionErrorIsWrapped() {
        struct ConstructionBoom: Error {}
        let build = ASREngineFactory.makeEngine(
            modelURL: uniqueModelURL(),
            allowMock: true,
            policy: .fail,
            makeNative: { _ in throw ConstructionBoom() }
        )

        #expect(build.engine == nil)
        #expect(
            build.failure == .createFailed(ConstructionBoom().localizedDescription),
            "the foreign error surfaces as createFailed with its localized description"
        )
    }

    #if DEBUG
        @Test("the debug build permits the mock fallback")
        func debugBuildPermitsMockFallback() {
            #expect(ASREngineFactory.fallbackPolicy == .mock)
        }
    #endif

    // MARK: - retireWarmEngine (quit-time teardown)

    @Test(
        "retireWarmEngine releases the cached engine; the factory hands out nothing until re-armed",
        .enabled(if: TestEnvironment.nativeASRDylibAvailable),
        Tier0Trait()
    )
    func retireWarmEngineForcesFreshEngine() {
        defer { ASREngineFactory.retireWarmEngine(shutdownRuntime: {}) }
        let url = uniqueModelURL()

        let warm = ASREngineFactory.makeEngine(modelURL: url, allowMock: true).engine
        ASREngineFactory.retireWarmEngine(shutdownRuntime: {})

        #expect(
            ASREngineFactory.makeEngine(modelURL: url, allowMock: true).engine == nil,
            "a retired factory hands out no engines — a warm-up racing the quit teardown must not load a new resident model"
        )

        ASREngineFactory.rearmWarmCacheForTesting()
        let rebuilt = ASREngineFactory.makeEngine(modelURL: url, allowMock: true).engine
        #expect(rebuilt != nil, "the factory still builds engines normally after re-arming")
        #expect(rebuilt?.isMock == false)
        #expect(
            !(rebuilt === warm),
            "re-arming clears the cache: the same path builds a fresh engine"
        )
    }

    @Test(
        "retireWarmEngine shuts down the runtime's process-cached models",
        .enabled(if: TestEnvironment.nativeASRDylibAvailable)
    )
    func retireWarmEngineShutsDownRuntimeCaches() {
        defer { ASREngineFactory.retireWarmEngine(shutdownRuntime: {}) }
        let url = uniqueModelURL()

        #expect(ASREngineFactory.makeEngine(modelURL: url, allowMock: true).engine != nil)

        // The shutdown itself is injected (a recording no-op): calling the
        // real one here would free the process-global VAD cache out from
        // under the parallel live suite.
        var shutdownCalls = 0
        ASREngineFactory.retireWarmEngine { shutdownCalls += 1 }
        #expect(shutdownCalls == 1, "a cached native engine triggers exactly one runtime shutdown")

        ASREngineFactory.retireWarmEngine { shutdownCalls += 1 } // empty cache → no call
        #expect(shutdownCalls == 1, "an empty cache must not call the runtime shutdown")
    }

    @Test("retireWarmEngine skips the runtime shutdown when the close had to leak the session")
    func retireWarmEngineSkipsShutdownOnLeakedClose() async throws {
        defer { ASREngineFactory.retireWarmEngine(shutdownRuntime: {}) }
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3)] // degrade → deterministic cap finals
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let tmp = try TemporaryDirectory(prefix: "mimidasu-factory-leak")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let engine = try CrispASREngine(modelPath: modelURL, library: library)
        try engine.prepare()
        try engine.openStream()
        engine.closeDrainTimeout = 0.05

        #expect(
            ASREngineFactory.makeEngine(
                modelURL: modelURL,
                allowMock: true,
                makeNative: { _ in engine }
            ).engine != nil,
            "the leaking engine is installed as the warm engine"
        )
        engine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate)) // loud cap decode
        #expect(await pollUntilOffMain { library.transcribeEntered }, "the cap decode entered the fake and is held")
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }

        var shutdownCalls = 0
        ASREngineFactory.retireWarmEngine { shutdownCalls += 1 }
        #expect(
            shutdownCalls == 0,
            "a leaked session means a C call is still running in that runtime — the cached-model free must not follow"
        )
    }

    @Test("a stale-model close that leaks poisons the runtime: a later clean retire still skips the shutdown", Tier0Trait())
    func stalePathLeakPoisonsRuntimeShutdown() async throws {
        defer { ASREngineFactory.retireWarmEngine(shutdownRuntime: {}) }
        let leakingLibrary = FakeCrispASRLibrary()
        leakingLibrary.vadReplies = [.failure(-3)] // degrade → deterministic cap finals
        leakingLibrary.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let tmp = try TemporaryDirectory(prefix: "mimidasu-factory-poison")
        let staleURL = try tmp.write(Data("gguf".utf8), named: "stale.gguf")
        let freshURL = try tmp.write(Data("gguf".utf8), named: "fresh.gguf")
        let staleEngine = try CrispASREngine(modelPath: staleURL, library: leakingLibrary)
        try staleEngine.prepare()
        try staleEngine.openStream()
        staleEngine.closeDrainTimeout = 0.05
        // Swapped in by the stale-model path and closed cleanly by the quit
        // below — the shutdown decision must hinge on the poison latch, not
        // on this engine's own close.
        let freshEngine = try CrispASREngine(modelPath: freshURL, library: FakeCrispASRLibrary())

        #expect(
            ASREngineFactory.makeEngine(
                modelURL: staleURL,
                allowMock: true,
                makeNative: { _ in staleEngine }
            ).engine != nil,
            "the leaking engine is installed as the warm engine"
        )
        staleEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate)) // loud cap decode
        #expect(await pollUntilOffMain { leakingLibrary.transcribeEntered }, "the cap decode entered the fake and is held")
        defer {
            leakingLibrary.transcribeHoldSemaphore?.signal()
            leakingLibrary.transcribeHoldSemaphore = nil
        }

        // A different model path closes the stale engine, whose decode is
        // still held — the close leaks and poisons the runtime — and caches
        // the fresh engine in its place.
        #expect(
            ASREngineFactory.makeEngine(
                modelURL: freshURL,
                allowMock: true,
                makeNative: { _ in freshEngine }
            ).engine != nil,
            "the fresh engine replaces the stale one despite the leaked close"
        )
        #expect(leakingLibrary.closeSessionCount == 0, "the stale session was leaked, not freed")

        var shutdownCalls = 0
        ASREngineFactory.retireWarmEngine { shutdownCalls += 1 }
        #expect(
            shutdownCalls == 0,
            "the fresh engine closed cleanly, but the poisoned runtime must not be shut down"
        )
    }

    @Test("latchRetiredWithoutClose retires the cache without closing the warm engine", Tier0Trait())
    func latchRetiredWithoutCloseSkipsClose() throws {
        defer { ASREngineFactory.rearmWarmCacheForTesting() }
        let library = FakeCrispASRLibrary()
        let tmp = try TemporaryDirectory(prefix: "mimidasu-factory-latch")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "latched.gguf")
        let engine = try CrispASREngine(modelPath: modelURL, library: library)
        try engine.prepare()

        #expect(
            ASREngineFactory.makeEngine(
                modelURL: modelURL,
                allowMock: false,
                makeNative: { _ in engine }
            ).engine != nil,
            "the prepared engine is installed as the warm engine"
        )

        ASREngineFactory.latchRetiredWithoutClose()

        #expect(library.closeSessionCount == 0, "the latch never closes the abandoned engine")
        let after = ASREngineFactory.makeEngine(
            modelURL: uniqueModelURL(),
            allowMock: false,
            makeNative: { url in try CrispASREngine(modelPath: url, library: library) }
        )
        #expect(after.engine == nil && after.failure == nil, "a retired factory hands out nothing")
    }

    @Test("retireWarmEngine runs the injected runtime shutdown after a clean close")
    func retireWarmEngineRunsInjectedShutdown() throws {
        defer { ASREngineFactory.rearmWarmCacheForTesting() }
        let library = FakeCrispASRLibrary()
        let tmp = try TemporaryDirectory(prefix: "mimidasu-factory-shutdown")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "shutdown.gguf")
        let engine = try CrispASREngine(modelPath: modelURL, library: library)
        try engine.prepare()

        #expect(
            ASREngineFactory.makeEngine(
                modelURL: modelURL,
                allowMock: false,
                makeNative: { _ in engine }
            ).engine != nil,
            "the prepared engine is installed as the warm engine"
        )

        // The counting shutdown stands in for the real runtime free: this
        // suite must never run the process-global shutdown itself (see the
        // suite header), so the injected closure is the only shutdown the
        // retire path may perform here.
        var shutdownCalls = 0
        ASREngineFactory.retireWarmEngine { shutdownCalls += 1 }

        #expect(shutdownCalls == 1, "the runtime shutdown ran after the clean close")
        #expect(library.closeSessionCount == 1, "the clean close released the fake session")
    }
}
