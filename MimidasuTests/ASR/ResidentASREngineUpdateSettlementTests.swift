import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
@Suite("ResidentASREngine update settlement", Tier1Trait())
struct ResidentASREngineUpdateSettlementTests {
    private let targetURL = URL(fileURLWithPath: "/tmp/mimidasu-update-target.gguf")
    private let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-update-other.gguf")

    // MARK: - Ready

    @Test("settlement reports ready when nothing is cached or warming")
    func readyWhenNothingCached() async {
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            return ASREngineBuild()
        }
        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(outcome == .ready)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(calls.withLock { count in count } == 0)
        #expect(!owner.retired && !owner.runtimeQuarantined)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
    }

    @Test("settlement clears a stale target warmed path and reports ready")
    func readyClearsStaleTargetWarmedPath() async {
        let owner = makeIsolatedResident { _, _ in ASREngineBuild() }
        owner.warmedModelPath = targetURL.path
        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(outcome == .ready)
        #expect(owner.warmedModelPath == nil)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(!owner.runtimeQuarantined)
    }

    // MARK: - Target eviction

    @Test("settlement evicts and cleanly closes only the cached target engine")
    func evictsCachedTargetCleanly() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-evict")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            do {
                let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        await owner.warmUpIfNeeded(modelURL: targetURL)
        #expect(owner.cachedPath == targetURL.path)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(library.openSessionCount == 1)

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)

        #expect(outcome == .evicted)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(library.closeSessionCount == 1)
        #expect(library.openSessionCount == 1, "settlement never builds or prepares")
        #expect(!owner.retired && !owner.runtimePoisoned && !owner.runtimeQuarantined)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(calls.withLock { count in count } == 1)
    }

    @Test("settlement leaves a non-target cached engine and its warmed path intact")
    func leavesNonTargetCacheIntact() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-other")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let owner = makeIsolatedResident { _, _ in
            do {
                let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        await owner.warmUpIfNeeded(modelURL: otherURL)
        let cached = try #require(owner.cachedEngine)
        #expect(owner.warmedModelPath == otherURL.path)

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)

        #expect(outcome == .ready)
        #expect(owner.cachedEngine === cached)
        #expect(owner.cachedPath == otherURL.path)
        #expect(owner.warmedModelPath == otherURL.path)
        #expect(library.closeSessionCount == 0)
        #expect(library.openSessionCount == 1)
        #expect(!owner.runtimeQuarantined)
    }

    @Test("settlement clears a stale target warmed path beside a non-target cache")
    func clearsStaleTargetWarmedPathBesideNonTargetCache() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let owner = makeIsolatedResident { _, _ in ASREngineBuild(engine: engine) }
        await owner.warmUpIfNeeded(modelURL: otherURL)
        owner.warmedModelPath = targetURL.path

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)

        #expect(outcome == .ready)
        #expect(owner.cachedEngine === engine)
        #expect(owner.cachedPath == otherURL.path)
        #expect(owner.warmedModelPath == nil, "the stale target path is cleared")
    }

    @Test("generic eviction clears the dropped engine's warmed path and normalizes stale paths")
    func genericEvictionClearsWarmedState() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let owner = makeIsolatedResident { _, _ in ASREngineBuild(engine: engine) }
        await owner.warmUpIfNeeded(modelURL: otherURL)
        #expect(owner.warmedModelPath == otherURL.path)

        #expect(await owner.evictCachedEngine())
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil, "the dropped engine's warmed path is cleared")

        owner.warmedModelPath = targetURL.path
        #expect(await owner.evictCachedEngine(), "an empty cache still normalizes readiness")
        #expect(owner.warmedModelPath == nil)

        await owner.warmUpIfNeeded(modelURL: otherURL)
        owner.warmedModelPath = targetURL.path
        #expect(await owner.evictCachedEngine())
        #expect(owner.cachedEngine == nil && owner.warmedModelPath == nil)
    }

    // MARK: - Refusals

    @Test("settlement refuses while a live-session lease holds the engine")
    func refusesDuringSessionLease() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let owner = makeIsolatedResident { _, _ in ASREngineBuild(engine: engine) }
        let borrow = await owner.borrowForSession(modelURL: targetURL)
        owner.sessionDidStart(borrow.lease)
        #expect(owner.sessionLeaseHeld)
        #expect(owner.warmedModelPath == targetURL.path)

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)

        #expect(outcome == .refusedByLeaseOrCheckout)
        #expect(owner.cachedEngine === engine && owner.cachedPath == targetURL.path)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(owner.sessionLeaseHeld)
        #expect(!owner.runtimeQuarantined)
    }

    @Test("settlement refuses while an import lease holds the engine, then evicts after release")
    func refusesDuringImportLease() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-import")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let owner = makeIsolatedResident { _, _ in
            do {
                let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        let loan = try await owner.checkoutWarmEngine(
            modelURL: targetURL, shouldContinue: { true }, wireEngine: { _ in }
        )
        #expect(owner.importLeaseHeld)
        #expect(owner.cachedPath == targetURL.path)
        #expect(owner.warmedModelPath == targetURL.path)

        let refused = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(refused == .refusedByLeaseOrCheckout)
        #expect(owner.cachedEngine === loan.engine)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(library.closeSessionCount == 0)
        #expect(owner.importLeaseHeld)

        owner.releaseImportLease(loan.lease)
        let evicted = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(evicted == .evicted)
        #expect(owner.cachedEngine == nil && owner.warmedModelPath == nil)
        #expect(library.closeSessionCount == 1)
    }

    @Test("settlement refuses during a begin claim or a checkout claim")
    func refusesDuringBeginOrCheckoutClaim() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let owner = makeIsolatedResident { _, _ in ASREngineBuild(engine: engine) }
        await owner.warmUpIfNeeded(modelURL: targetURL)

        owner.beginClaim()
        let duringBegin = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(duringBegin == .refusedByLeaseOrCheckout)
        #expect(owner.cachedEngine === engine && owner.warmedModelPath == targetURL.path)
        owner.endBeginClaim()

        owner.checkoutInProgress = true
        let duringCheckout = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(duringCheckout == .refusedByLeaseOrCheckout)
        #expect(owner.cachedEngine === engine && owner.warmedModelPath == targetURL.path)
        owner.checkoutInProgress = false

        let evicted = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(evicted == .evicted)
        #expect(owner.cachedEngine == nil && owner.warmedModelPath == nil)
    }

    @Test("settlement reports runtimePoisoned before touching a cache when already quarantined")
    func alreadyQuarantinedReportsRuntimePoisoned() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let quarantine = ASRRuntimeQuarantine()
        let owner = ResidentASREngine(
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            quarantine: quarantine
        )
        await owner.warmUpIfNeeded(modelURL: targetURL)
        quarantine.latch()

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)

        #expect(outcome == .runtimePoisoned)
        #expect(owner.cachedEngine === engine && owner.warmedModelPath == targetURL.path)
        #expect(owner.warmUpTask == nil)

        let poisoned = makeIsolatedResident { _, _ in ASREngineBuild(engine: engine) }
        await poisoned.warmUpIfNeeded(modelURL: targetURL)
        poisoned.runtimePoisoned = true
        #expect(await poisoned.prepareUpdateEviction(targetPath: targetURL.path) == .runtimePoisoned)
        #expect(poisoned.cachedEngine === engine && poisoned.warmedModelPath == targetURL.path)
    }
}

@MainActor
@Suite("ResidentASREngine update settlement races", Tier1Trait())
struct ResidentASREngineSettlementRaceTests {
    private let targetURL = URL(fileURLWithPath: "/tmp/mimidasu-update-target.gguf")
    private let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-update-other.gguf")

    // MARK: - Warm-up joining and quarantine racing settlement

    @Test("settlement joins a pre-existing target warm-up to completion before evicting")
    func joinsTargetWarmUpBeforeEviction() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-join")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let owner = makeIsolatedResident { _, _ in
            log.record("factory")
            release.wait()
            do {
                let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        defer { release.signal() }
        let warmUp = try #require(owner.scheduleWarmUpIfNeeded(modelURL: targetURL))
        #expect(await pollUntil { log.names.contains("factory") })

        let settlement = Task { await owner.prepareUpdateEviction(targetPath: targetURL.path) }
        await Task.yield()
        release.signal()
        await warmUp.value
        let outcome = await settlement.value

        #expect(outcome == .evicted)
        #expect(log.names == ["factory"])
        #expect(library.openSessionCount == 1, "the joined warm-up prepared before settlement closed it")
        #expect(library.closeSessionCount == 1)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(!owner.retired && !owner.runtimeQuarantined)
    }

    @Test("settlement re-asserts the begin claim after joining an in-flight target warm-up")
    func reassertsClaimAfterJoin() async throws {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            log.record("factory")
            release.wait()
            return ASREngineBuild(engine: engine)
        }
        defer { release.signal() }
        let warmUp = try #require(owner.scheduleWarmUpIfNeeded(modelURL: targetURL))
        #expect(await pollUntil { log.names.contains("factory") })
        let settlement = Task { await owner.prepareUpdateEviction(targetPath: targetURL.path) }
        await Task.yield()
        owner.beginClaim()
        release.signal()
        await warmUp.value
        let outcome = await settlement.value

        #expect(outcome == .refusedByLeaseOrCheckout)
        #expect(owner.cachedEngine === engine && owner.cachedPath == targetURL.path)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(calls.withLock { count in count } == 1)
        owner.endBeginClaim()
        #expect(await owner.prepareUpdateEviction(targetPath: targetURL.path) == .evicted)
    }

    @Test("a session lease granted during the target close refuses the next settlement iteration")
    func leaseDuringCloseIsRefusedNextIteration() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-close-lease")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3)]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let targetEngine = try CrispASREngine(modelPath: modelFileURL, library: library)
        let otherEngine = ScriptedASREngine(log: CallLog(), isMock: false)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            return ASREngineBuild(engine: call == 1 ? targetEngine : otherEngine)
        }
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }
        let borrow = await owner.borrowForSession(modelURL: targetURL)
        #expect(borrow.build.engine === targetEngine)
        owner.sessionDidStart(borrow.lease)
        owner.releaseSessionLease(borrow.lease)
        try targetEngine.prepare()
        try targetEngine.openStream()
        targetEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate))
        let entered = await Task.detached {
            await pollUntilOffMain { library.transcribeEntered }
        }.value
        #expect(entered)

        let settlement = Task { await owner.prepareUpdateEviction(targetPath: targetURL.path) }
        #expect(await pollUntil { owner.cachedEngine == nil }, "settlement dropped the target before closing")
        let next = await owner.borrowForSession(modelURL: otherURL)
        #expect(next.build.engine === otherEngine)
        #expect(owner.sessionLeaseHeld)
        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        let outcome = await settlement.value

        #expect(outcome == .refusedByLeaseOrCheckout)
        #expect(owner.cachedEngine === otherEngine && owner.cachedPath == otherURL.path)
        #expect(owner.sessionLeaseHeld)
        #expect(library.closeSessionCount == 1, "the target close drained after the hold released")
        #expect(!owner.runtimeQuarantined)
        #expect(calls.withLock { count in count } == 2)
    }

    @Test("a leaked target close reports closeLeaked and latches the quarantine")
    func closeLeakReportsCloseLeaked() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-leak")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3)]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let leakingEngine = try CrispASREngine(modelPath: modelFileURL, library: library)
        leakingEngine.closeDrainTimeout = 0.05
        let quarantine = ASRRuntimeQuarantine()
        let owner = ResidentASREngine(
            makeEngine: { _, _ in ASREngineBuild(engine: leakingEngine) },
            quarantine: quarantine
        )
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }
        let borrow = await owner.borrowForSession(modelURL: targetURL)
        #expect(borrow.build.engine === leakingEngine)
        owner.sessionDidStart(borrow.lease)
        owner.releaseSessionLease(borrow.lease)
        try leakingEngine.prepare()
        try leakingEngine.openStream()
        leakingEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate))
        let entered = await Task.detached {
            await pollUntilOffMain { library.transcribeEntered }
        }.value
        #expect(entered)

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)

        #expect(outcome == .closeLeaked)
        #expect(library.closeSessionCount == 0, "the held decode leaked the session")
        #expect(owner.runtimePoisoned && owner.quarantine.isQuarantined && owner.runtimeQuarantined)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil && owner.warmedModelPath == nil)
        #expect(!owner.retired, "settlement is never a permanent retirement")
        #expect(owner.scheduleWarmUpIfNeeded(modelURL: targetURL) == nil)
        #expect(await owner.prepareUpdateEviction(targetPath: targetURL.path) == .runtimePoisoned)
    }

    // MARK: - Hold freeze

    @Test("a held target freezes non-target warm-up and generic eviction until release")
    func holdFreezesCrossEvictionAndDefersWarmUp() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-settlement-hold")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            do {
                let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                return ASREngineBuild(engine: engine)
            } catch {
                return ASREngineBuild(failure: .createFailed(error.localizedDescription))
            }
        }
        await owner.warmUpIfNeeded(modelURL: targetURL)
        let heldEngine = try #require(owner.cachedEngine)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(library.openSessionCount == 1)

        owner.holdUpdateTarget(targetURL.path)
        #expect(owner.updateHoldTargetPath == targetURL.path)
        #expect(owner.scheduleWarmUpIfNeeded(modelURL: targetURL) == nil)
        await owner.warmUpIfNeeded(modelURL: otherURL)

        #expect(owner.cachedEngine === heldEngine && owner.cachedPath == targetURL.path)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(library.closeSessionCount == 0)
        #expect(calls.withLock { count in count } == 1)
        #expect(owner.deferredWarmUpPath == otherURL.path)
        #expect(await owner.evictCachedEngine() == false, "generic eviction refuses the held target")
        #expect(owner.cachedEngine === heldEngine && owner.warmedModelPath == targetURL.path)
        #expect(library.closeSessionCount == 0)

        let deferred = owner.releaseUpdateHold()
        #expect(deferred == otherURL.path)
        #expect(owner.updateHoldTargetPath == nil && owner.deferredWarmUpPath == nil)
        #expect(owner.cachedEngine === heldEngine && owner.warmedModelPath == targetURL.path)

        let outcome = await owner.prepareUpdateEviction(targetPath: targetURL.path)
        #expect(outcome == .evicted)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil && owner.warmedModelPath == nil)
        #expect(library.closeSessionCount == 1)

        await owner.warmUpIfNeeded(modelURL: otherURL)
        #expect(owner.cachedPath == otherURL.path && owner.warmedModelPath == otherURL.path)
        #expect(library.openSessionCount == 2)
        #expect(calls.withLock { count in count } == 2)
    }

    @Test("a held target never schedules or rebuilds its warm-up while the gate is held")
    func heldTargetNeverSchedulesWarmUp() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            return ASREngineBuild(engine: engine)
        }
        owner.holdUpdateTarget(targetURL.path)

        #expect(owner.scheduleWarmUpIfNeeded(modelURL: targetURL) == nil)
        await owner.warmUpIfNeeded(modelURL: targetURL)
        #expect(owner.warmedModelPath == nil)
        #expect(owner.cachedEngine == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(calls.withLock { count in count } == 0)
        #expect(await owner.prepareUpdateEviction(targetPath: targetURL.path) == .ready)
        #expect(owner.releaseUpdateHold() == nil)

        await owner.warmUpIfNeeded(modelURL: targetURL)
        #expect(owner.warmedModelPath == targetURL.path)
        #expect(calls.withLock { count in count } == 1)
    }

    @Test("a target warm-up queued before the hold skips when it reaches its plan")
    func queuedTargetWarmUpSkipsUnderHold() async throws {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let liteEngine = ScriptedASREngine(log: log, isMock: false)
        let targetEngine = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            log.record("factory")
            if call == 1 {
                release.wait()
                return ASREngineBuild(engine: liteEngine)
            }
            return ASREngineBuild(engine: targetEngine)
        }
        defer { release.signal() }
        let predecessor = try #require(owner.scheduleWarmUpIfNeeded(modelURL: otherURL))
        #expect(await pollUntil { log.names.contains("factory") })
        let successor = try #require(owner.scheduleWarmUpIfNeeded(modelURL: targetURL))
        owner.holdUpdateTarget(targetURL.path)

        release.signal()
        await predecessor.value
        await successor.value

        #expect(calls.withLock { count in count } == 1, "the held target skips its build")
        #expect(owner.cachedEngine === liteEngine && owner.cachedPath == otherURL.path)
        #expect(owner.warmedModelPath == otherURL.path)
        #expect(owner.deferredWarmUpPath == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
    }

    // MARK: - Quarantine racing warm-up

    @Test("a quarantine latched mid-prepare discards the engine and publishes no warmed path")
    func quarantineDuringPreparePublishesNothing() async {
        let park = SyncPark()
        let engine = GatedPrepareASREngine(park: park)
        let calls = Mutex(0)
        let quarantine = ASRRuntimeQuarantine()
        let owner = ResidentASREngine(
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
                return ASREngineBuild(engine: engine)
            },
            quarantine: quarantine
        )
        defer { park.open() }
        let warmUp = owner.scheduleWarmUpIfNeeded(modelURL: targetURL)
        #expect(await pollUntil { park.isEntered })
        #expect(owner.cachedEngine === engine)
        quarantine.latch()
        park.open()
        await warmUp?.value

        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(calls.withLock { count in count } == 1)
        #expect(!park.timedOut)
        let borrow = await owner.borrowForSession(modelURL: targetURL)
        #expect(borrow.build.engine == nil)
        #expect(borrow.build.failure == .createFailed(ASRRuntimeQuarantine.restartMessage))
    }

    @Test("a quarantine latched while the warm-up build runs discards the engine uninstalled")
    func quarantineDuringBuildDoesNotInstall() async throws {
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let engine = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let quarantine = ASRRuntimeQuarantine()
        let owner = ResidentASREngine(
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
                log.record("factory")
                release.wait()
                return ASREngineBuild(engine: engine)
            },
            quarantine: quarantine
        )
        defer { release.signal() }
        let warmUp = try #require(owner.scheduleWarmUpIfNeeded(modelURL: targetURL))
        #expect(await pollUntil { log.names.contains("factory") })
        quarantine.latch()
        release.signal()
        await warmUp.value

        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)
        #expect(calls.withLock { count in count } == 1)
        #expect(log.names == ["factory"], "the quarantined build never prepares")
    }
}

private final class GatedPrepareASREngine: ASREngine, @unchecked Sendable {
    let isMock = false
    var onEngineError: ((String) -> Void)?
    var processedSamples = 0
    var pushedSamples = 0
    private let park: SyncPark

    init(park: SyncPark) {
        self.park = park
    }

    func prepare() throws(ASREngineError) {
        park.park()
    }

    func openStream() throws(ASREngineError) {}

    func push(_ samples: [Float]) {}

    func poll() -> ASREvent? {
        nil
    }

    func finish() -> [ASREvent] {
        []
    }

    func flushUtterance() -> [ASREvent] {
        []
    }
}
