import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Isolated `ResidentASREngine` instances over scripted engines and
/// real `CrispASREngine` doubles: warm-up cache/chain, eviction, leases,
/// retirement, and per-instance isolation. Every retirement injects a
/// shutdown closure so this parallel suite never frees the process-global
/// VAD cache.
@MainActor
@Suite("ResidentASREngine", Tier1Trait())
struct ResidentASREngineTests {

    // MARK: - Warm-up cache and chain

    @Test("warm-up caches the engine, records the warmed path, and repeats are no-ops")
    func warmUpCachesRecordsAndRepeatIsNoOp() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            log.record("factory")
            return ASREngineBuild(engine: engine)
        }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-warm.gguf")

        await owner.warmUpIfNeeded(modelURL: url)

        #expect(calls.withLock { count in count } == 1)
        #expect(owner.cachedEngine === engine)
        #expect(owner.cachedPath == url.path)
        #expect(owner.warmedModelPath == url.path)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)

        #expect(owner.scheduleWarmUpIfNeeded(modelURL: url) == nil)
        await owner.warmUpIfNeeded(modelURL: url)
        #expect(calls.withLock { count in count } == 1)
        #expect(log.names == ["factory", "engine.prepare"])
        await owner.warmUpIfNeeded(modelURL: nil)
        #expect(calls.withLock { count in count } == 1)

        let borrow = await owner.borrowForSession(modelURL: url)
        #expect(borrow.build.engine === engine)
        #expect(borrow.lease?.modelPath == url.path)
        #expect(owner.sessionLeaseHeld && owner.hasActiveLease)
        #expect(calls.withLock { count in count } == 1)
        owner.sessionDidStart(borrow.lease)
        owner.releaseSessionLease(borrow.lease)
        #expect(!owner.sessionLeaseHeld)
        #expect(owner.warmedModelPath == url.path)
    }

    @Test("schedule returns before the load completes and retains then clears the task slot")
    func scheduleWarmUpReturnsBeforeLoadCompletes() async throws {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let owner = makeIsolatedResident { _, _ in
            log.record("factory")
            release.wait()
            return ASREngineBuild(engine: engine)
        }
        defer { release.signal() }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-schedule.gguf")

        let task = try #require(owner.scheduleWarmUpIfNeeded(modelURL: url))
        #expect(await pollUntil { log.names.contains("factory") })
        #expect(owner.warmUpTask != nil)
        #expect(owner.warmUpTaskToken != nil)
        #expect(owner.warmedModelPath == nil)

        release.signal()
        await task.value

        #expect(owner.warmedModelPath == url.path)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(owner.scheduleWarmUpIfNeeded(modelURL: url) == nil)
    }

    @Test("a warm-up prepare failure clears the warmed path but keeps the cached engine for retry")
    func warmUpPrepareFailureClearsPathAndRetriesCachedEngine() async {
        let log = CallLog()
        let bad = ScriptedASREngine(
            log: log, prepareError: .createFailed("no session"), isMock: false
        )
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            log.record("factory")
            return ASREngineBuild(engine: bad)
        }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-fail.gguf")

        await owner.warmUpIfNeeded(modelURL: url)

        #expect(calls.withLock { count in count } == 1)
        #expect(owner.cachedEngine === bad)
        #expect(owner.cachedPath == url.path)
        #expect(owner.warmedModelPath == nil)

        await owner.warmUpIfNeeded(modelURL: url)

        #expect(calls.withLock { count in count } == 1, "the cached engine is reused without a builder call")
        #expect(log.names == ["factory", "engine.prepare", "engine.prepare"])
        #expect(owner.warmedModelPath == nil)
    }

    @Test("a failed warm-up predecessor does not strand its successor")
    func failedPredecessorDoesNotStrandSuccessor() async throws {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let bad = ScriptedASREngine(
            log: log, prepareError: .createFailed("no session"), isMock: false
        )
        let good = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            log.record("factory")
            if call == 1 { release.wait() }
            return ASREngineBuild(engine: call == 1 ? bad : good)
        }
        defer { release.signal() }
        let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-first.gguf")
        let secondURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-second.gguf")

        let predecessor = try #require(owner.scheduleWarmUpIfNeeded(modelURL: firstURL))
        #expect(await pollUntil { log.names.contains("factory") })
        let successor = try #require(owner.scheduleWarmUpIfNeeded(modelURL: secondURL))
        #expect(owner.warmUpTask != nil, "the successor owns the retained slot")

        release.signal()
        await predecessor.value
        await successor.value

        #expect(calls.withLock { count in count } == 2)
        #expect(log.names == ["factory", "engine.prepare", "factory", "engine.prepare"])
        #expect(owner.cachedEngine === good)
        #expect(owner.cachedPath == secondURL.path)
        #expect(owner.warmedModelPath == secondURL.path)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
    }

    @Test("a different-path warm-up closes and replaces an unleased cached engine")
    func differentPathWarmUpClosesUnleasedCachedEngine() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-swap")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            do {
                let engine = try CrispASREngine(modelPath: modelURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-first.gguf")
        let secondURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-second.gguf")

        await owner.warmUpIfNeeded(modelURL: firstURL)
        let first = try #require(owner.cachedEngine as? CrispASREngine)
        #expect(library.openSessionCount == 1)
        #expect(owner.warmedModelPath == firstURL.path)

        await owner.warmUpIfNeeded(modelURL: secondURL)
        let second = try #require(owner.cachedEngine as? CrispASREngine)

        #expect(!(first === second))
        #expect(owner.cachedPath == secondURL.path)
        #expect(owner.warmedModelPath == secondURL.path)
        #expect(library.closeSessionCount == 1, "the unleased cached engine closed on the swap")
        #expect(library.openSessionCount == 2)
        #expect(calls.withLock { count in count } == 2)
    }

    @Test("retirement during an in-flight warm-up discards the built engine and clears pending tasks")
    func retirementDuringWarmUpDiscardsBuiltEngine() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-retire-warm")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let release = DispatchSemaphore(value: 0)
        let log = CallLog()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            log.record("factory")
            release.wait()
            do {
                let engine = try CrispASREngine(modelPath: modelURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        defer { release.signal() }
        let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-first.gguf")
        let secondURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-second.gguf")

        let first = try #require(owner.scheduleWarmUpIfNeeded(modelURL: firstURL))
        #expect(await pollUntil { log.names.contains("factory") })
        let second = try #require(owner.scheduleWarmUpIfNeeded(modelURL: secondURL))

        var shutdownCalls = 0
        await owner.retireWarmEngine { shutdownCalls += 1 }
        #expect(owner.retired)
        #expect(shutdownCalls == 0, "no engine was cached when retirement latched")

        release.signal()
        await first.value
        await second.value

        #expect(owner.cachedEngine == nil, "the engine built after retirement is discarded")
        #expect(owner.warmedModelPath == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(calls.withLock { count in count } == 1, "the pending successor skips the builder")
    }

    // MARK: - Retirement and isolation

    @Test("retirement closes a clean cached engine, runs the injected shutdown, and refuses later builds")
    func retirementRunsInjectedShutdownAndRefusesLaterBuilds() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-retire")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            do {
                let engine = try CrispASREngine(modelPath: modelURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-retire.gguf")
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-retire-other.gguf")

        await owner.warmUpIfNeeded(modelURL: url)
        #expect(owner.cachedEngine != nil)
        #expect(library.openSessionCount == 1)

        var shutdownCalls = 0
        await owner.retireWarmEngine { shutdownCalls += 1 }

        #expect(shutdownCalls == 1, "the clean close ran the injected shutdown")
        #expect(library.closeSessionCount == 1)
        #expect(owner.retired && !owner.runtimePoisoned)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil && owner.warmedModelPath == nil)

        #expect(owner.scheduleWarmUpIfNeeded(modelURL: otherURL) == nil)
        let borrow = await owner.borrowForSession(modelURL: url)
        #expect(borrow.build.engine == nil && borrow.build.failure == nil && borrow.lease == nil)
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await owner.checkoutWarmEngine(
                modelURL: url, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        let error = try #require(thrown)
        #expect(error == .createFailed("no native ASR engine could be built for checkout"))
        #expect(calls.withLock { count in count } == 1, "a retired owner never calls the builder")

        await owner.retireWarmEngine { shutdownCalls += 1 }
        #expect(shutdownCalls == 1, "an empty cache skips the shutdown")
    }

    @Test("a leaked close poisons the runtime and every later shutdown is skipped")
    func leakedClosePoisonsRuntimeAndPersistsAcrossRetire() async throws {
        let leakingLibrary = FakeCrispASRLibrary()
        leakingLibrary.vadReplies = [.failure(-3)]
        leakingLibrary.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-poison")
        let staleURL = try tmp.write(Data("gguf".utf8), named: "stale.gguf")
        let freshURL = try tmp.write(Data("gguf".utf8), named: "fresh.gguf")
        let staleEngine = try CrispASREngine(modelPath: staleURL, library: leakingLibrary)
        try staleEngine.prepare()
        try staleEngine.openStream()
        staleEngine.closeDrainTimeout = 0.05
        let freshLibrary = FakeCrispASRLibrary()
        let freshEngine = try CrispASREngine(modelPath: freshURL, library: freshLibrary)
        let owner = makeIsolatedResident { url, _ in
            if url == staleURL { return ASREngineBuild(engine: staleEngine) }
            return ASREngineBuild(engine: freshEngine)
        }
        let staleBorrow = await owner.borrowForSession(modelURL: staleURL)
        #expect(staleBorrow.build.engine === staleEngine)
        owner.releaseSessionLease(staleBorrow.lease)

        staleEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate))
        let entered = await Task.detached {
            await pollUntilOffMain { leakingLibrary.transcribeEntered }
        }.value
        #expect(entered)
        defer {
            leakingLibrary.transcribeHoldSemaphore?.signal()
            leakingLibrary.transcribeHoldSemaphore = nil
        }

        let freshBorrow = await owner.borrowForSession(modelURL: freshURL)
        #expect(freshBorrow.build.engine == nil, "the leaked close quarantines before a replacement builds")
        #expect(freshBorrow.build.failure == .createFailed(ASRRuntimeQuarantine.restartMessage))
        #expect(freshBorrow.lease == nil)
        #expect(leakingLibrary.closeSessionCount == 0, "the stale session leaked on eviction")
        #expect(owner.runtimePoisoned && owner.quarantine.isQuarantined && owner.runtimeQuarantined)

        var shutdownCalls = 0
        await owner.retireWarmEngine { shutdownCalls += 1 }
        #expect(shutdownCalls == 0, "a poisoned runtime never runs the shutdown")
        #expect(freshLibrary.closeSessionCount == 0, "the fresh engine never opened a session")
        await owner.retireWarmEngine { shutdownCalls += 1 }
        #expect(shutdownCalls == 0, "the poison latch persists for later retirements")
    }

    @Test("latchRetiredWithoutClose drops references without closing and blocks later builds")
    func latchRetiredWithoutCloseDropsWithoutClosing() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-latch")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            do {
                let engine = try CrispASREngine(modelPath: modelURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-latch.gguf")
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-latch-other.gguf")

        await owner.warmUpIfNeeded(modelURL: url)
        #expect(library.openSessionCount == 1)

        owner.latchRetiredWithoutClose()

        #expect(owner.retired && owner.runtimePoisoned)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil && owner.warmedModelPath == nil)
        #expect(library.closeSessionCount == 0, "the latch never closes the abandoned engine")
        #expect(owner.scheduleWarmUpIfNeeded(modelURL: otherURL) == nil)
        let borrow = await owner.borrowForSession(modelURL: url)
        #expect(borrow.build.engine == nil && borrow.build.failure == nil)
        #expect(calls.withLock { count in count } == 1)
    }

    @Test("retirement, rearm, and cache state are isolated per owner instance")
    func ownerInstancesAreIsolated() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-isolation")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let libraryA = FakeCrispASRLibrary()
        let libraryB = FakeCrispASRLibrary()
        let callsA = ResidentCrispCallCounter()
        let callsB = ResidentCrispCallCounter()
        let ownerA = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: libraryA, calls: callsA
        )
        let ownerB = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: libraryB, calls: callsB
        )
        let urlA = URL(fileURLWithPath: "/tmp/mimidasu-resident-a.gguf")
        let urlB = URL(fileURLWithPath: "/tmp/mimidasu-resident-b.gguf")

        await ownerA.warmUpIfNeeded(modelURL: urlA)
        await ownerB.warmUpIfNeeded(modelURL: urlB)
        #expect(ownerA.warmedModelPath == urlA.path)
        #expect(ownerB.warmedModelPath == urlB.path)
        let engineA = try #require(ownerA.cachedEngine as? CrispASREngine)
        let engineB = try #require(ownerB.cachedEngine as? CrispASREngine)

        var shutdownCalls = 0
        await ownerA.retireWarmEngine { shutdownCalls += 1 }
        #expect(ownerA.retired)
        #expect(!ownerB.retired && !ownerB.runtimePoisoned)
        #expect(ownerB.cachedEngine === engineB)
        #expect(ownerB.warmedModelPath == urlB.path)
        #expect(shutdownCalls == 1, "only the retiring owner runs its injected shutdown")
        #expect(libraryA.closeSessionCount == 1 && libraryB.closeSessionCount == 0)

        ownerA.rearmWarmCacheForTesting()
        #expect(!ownerA.retired && !ownerA.runtimePoisoned)
        #expect(!ownerB.retired && ownerB.warmedModelPath == urlB.path)
        let rebuilt = await ownerA.borrowForSession(modelURL: urlA)
        let rebuiltEngine = try #require(rebuilt.build.engine as? CrispASREngine)
        #expect(!(rebuiltEngine === engineA), "the retired cache was cleared, so the path rebuilds")
        #expect(callsA.count == 2)
        #expect(callsB.count == 1)
        ownerA.releaseSessionLease(rebuilt.lease)

        await ownerB.retireWarmEngine { shutdownCalls += 1 }
        #expect(shutdownCalls == 2)
        #expect(libraryB.closeSessionCount == 1)
        #expect(ownerA.cachedEngine === rebuiltEngine)
        #expect(!ownerA.retired && !ownerA.runtimePoisoned)
    }
}

/// A real-`CrispASREngine` owner factory over one fake library: each build
/// constructs a fresh engine bound to the same model file and counts calls.
final class ResidentCrispCallCounter: Sendable {
    private let value = Mutex(0)

    func bump() -> Int {
        value.withLock { count in
            count += 1
            return count
        }
    }

    var count: Int {
        value.withLock { count in count }
    }
}

@MainActor
func makeIsolatedResident(
    _ makeEngine: @escaping @Sendable (URL?, Bool) -> ASREngineBuild
) -> ResidentASREngine {
    ResidentASREngine(makeEngine: makeEngine, quarantine: ASRRuntimeQuarantine())
}

@MainActor
func makeResidentCrispOwner(
    modelFileURL: URL, library: FakeCrispASRLibrary, calls: ResidentCrispCallCounter
) -> ResidentASREngine {
    makeIsolatedResident { _, _ in
        _ = calls.bump()
        do {
            let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
            return ASREngineBuild(engine: engine)
        } catch {
            return ASREngineBuild(failure: .createFailed(error.localizedDescription))
        }
    }
}
