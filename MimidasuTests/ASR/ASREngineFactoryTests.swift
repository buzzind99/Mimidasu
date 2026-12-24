import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests `ASREngineFactory`'s pure decision table: mock/nil fallbacks and
/// the native construction failure policy. Warm-cache residency, eviction,
/// retirement, and leases belong to `ResidentASREngineTests`; the three
/// retired Tier0 smoke rows are kept here and drive an isolated
/// `ResidentASREngine` instance with an injected shutdown closure so parallel
/// live suites never free the process-global VAD cache.
@Suite("ASREngineFactory", .serialized, Tier1Trait(), .timeLimit(.minutes(2)))
struct ASREngineFactoryTests {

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

    /// Unique per call so each pure build stays isolated.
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

    // MARK: - dylib unavailable → mock fallback, uncached

    @Test(
        "an unavailable dylib falls back to fresh mocks",
        .enabled(if: !TestEnvironment.nativeASRDylibAvailable)
    )
    func dylibUnavailableFallsBackToFreshMocks() {
        let url = uniqueModelURL()
        let first = ASREngineFactory.makeEngine(modelURL: url, allowMock: true, policy: .mock)
        let second = ASREngineFactory.makeEngine(modelURL: url, allowMock: true, policy: .mock)

        #expect(first.engine is MockASREngine)
        #expect(second.engine is MockASREngine)
        #expect(!(first.engine === second.engine), "each pure build makes a fresh mock")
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

    // MARK: - dylib available → native engine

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

    @Test("a native construction success returns the engine without fallback")
    func nativeConstructionSuccessReturnsEngine() throws {
        let engine = try CrispASREngine(
            modelPath: uniqueModelURL(), library: FakeCrispASRLibrary()
        )
        let build = ASREngineFactory.makeEngine(
            modelURL: uniqueModelURL(),
            allowMock: true,
            policy: .fail,
            makeNative: { _ in engine }
        )

        #expect(build.engine === engine)
        #expect(build.failure == nil)
        #expect(build.engine?.isMock == false)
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

    // MARK: - Tier0 retirement smoke rows (isolated owners)

    @Test(
        "retireWarmEngine releases the cached engine; the owner hands out nothing until re-armed",
        Tier0Trait()
    )
    @MainActor
    func retireWarmEngineForcesFreshEngine() async throws {
        let url = uniqueModelURL()
        let library = FakeCrispASRLibrary()
        let builds = Mutex(0)
        let owner = makeIsolatedResident { modelURL, _ in
            _ = builds.withLock { count in count += 1 }
            do {
                let engine = try CrispASREngine(
                    modelPath: modelURL ?? url, library: library
                )
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        let borrow = await owner.borrowForSession(modelURL: url)
        let warm = try #require(borrow.build.engine)
        owner.releaseSessionLease(borrow.lease)
        #expect(builds.withLock { count in count } == 1)

        await owner.retireWarmEngine(shutdownRuntime: {})

        let afterRetire = await owner.borrowForSession(modelURL: url)
        #expect(
            afterRetire.build.engine == nil,
            "a retired owner hands out no engines and never calls the builder"
        )
        #expect(builds.withLock { count in count } == 1)

        owner.rearmWarmCacheForTesting()
        let rebuiltBorrow = await owner.borrowForSession(modelURL: url)
        let rebuilt = try #require(rebuiltBorrow.build.engine)
        #expect(rebuilt is CrispASREngine)
        #expect(!(rebuilt === warm), "the retired cache was cleared, so the same path rebuilds")
        #expect(builds.withLock { count in count } == 2)
        owner.releaseSessionLease(rebuiltBorrow.lease)
    }

    @Test(
        "latchRetiredWithoutClose retires the cache without closing the warm engine",
        Tier0Trait()
    )
    @MainActor
    func latchRetiredWithoutCloseSkipsClose() async throws {
        let library = FakeCrispASRLibrary()
        let tmp = try TemporaryDirectory(prefix: "mimidasu-factory-latch")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "latched.gguf")
        let engine = try CrispASREngine(modelPath: modelURL, library: library)
        try engine.prepare()
        let builds = Mutex(0)
        let fallbackURL = uniqueModelURL()
        let owner = makeIsolatedResident { url, _ in
            let count = builds.withLock { current -> Int in
                current += 1
                return current
            }
            if count == 1 { return ASREngineBuild(engine: engine) }
            do {
                let fresh = try CrispASREngine(
                    modelPath: url ?? fallbackURL, library: library
                )
                return ASREngineBuild(engine: fresh)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        let borrow = await owner.borrowForSession(modelURL: modelURL)
        #expect(borrow.build.engine === engine, "the prepared engine is resident")
        owner.releaseSessionLease(borrow.lease)

        owner.latchRetiredWithoutClose()

        #expect(library.closeSessionCount == 0, "the latch never closes the abandoned engine")
        let after = await owner.borrowForSession(modelURL: fallbackURL)
        #expect(after.build.engine == nil && after.build.failure == nil, "a retired owner hands out nothing")
        #expect(builds.withLock { count in count } == 1, "no builder call after the latch")
    }

    @Test("a stale-model close that leaks poisons the runtime: a later clean retire still skips the shutdown", Tier0Trait())
    @MainActor
    func stalePathLeakPoisonsRuntimeShutdown() async throws {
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
        let freshLibrary = FakeCrispASRLibrary()
        let freshEngine = try CrispASREngine(modelPath: freshURL, library: freshLibrary)
        let owner = makeIsolatedResident { modelURL, _ in
            if modelURL == staleURL { return ASREngineBuild(engine: staleEngine) }
            return ASREngineBuild(engine: freshEngine)
        }
        let staleBorrow = await owner.borrowForSession(modelURL: staleURL)
        #expect(staleBorrow.build.engine != nil, "the leaking engine is resident")
        owner.releaseSessionLease(staleBorrow.lease)

        staleEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate)) // loud cap decode
        let entered = await Task.detached {
            await pollUntilOffMain { leakingLibrary.transcribeEntered }
        }.value
        #expect(entered, "the cap decode entered the fake and is held")
        defer {
            leakingLibrary.transcribeHoldSemaphore?.signal()
            leakingLibrary.transcribeHoldSemaphore = nil
        }

        // A different model path closes the stale engine, whose decode is
        // still held — the close leaks and poisons the runtime, so the
        // replacement build is refused by the quarantine.
        let freshBorrow = await owner.borrowForSession(modelURL: freshURL)
        #expect(freshBorrow.build.engine == nil, "the leaked close refuses the replacement build")
        #expect(freshBorrow.build.failure == .createFailed(ASRRuntimeQuarantine.restartMessage))
        #expect(freshBorrow.lease == nil)
        #expect(leakingLibrary.closeSessionCount == 0, "the stale session was leaked, not freed")

        // A fresh engine that was resident before the runtime was poisoned
        // still closes cleanly, but the poisoned runtime must not be shut down.
        try freshEngine.prepare()
        owner.cachedEngine = freshEngine
        owner.cachedPath = freshURL.path
        var shutdownCalls = 0
        await owner.retireWarmEngine { shutdownCalls += 1 }
        #expect(freshLibrary.closeSessionCount == 1, "the fresh engine closed cleanly")
        #expect(
            shutdownCalls == 0,
            "the fresh engine closed cleanly, but the poisoned runtime must not be shut down"
        )
    }
}
