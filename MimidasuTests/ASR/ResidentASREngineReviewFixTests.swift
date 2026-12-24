import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
extension ResidentASREngineTests {
    @Test("eviction drains the old engine off the main actor")
    func evictionCloseRunsOffMainActor() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-offmain-close")
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3)]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let staleEngine = try CrispASREngine(modelPath: modelURL, library: library)
        let freshEngine = try CrispASREngine(
            modelPath: modelURL, library: FakeCrispASRLibrary()
        )
        let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-evict-stale.gguf")
        let freshURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-evict-fresh.gguf")
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            return ASREngineBuild(engine: call == 1 ? staleEngine : freshEngine)
        }
        let borrow = await owner.borrowForSession(modelURL: firstURL)
        #expect(borrow.build.engine === staleEngine)
        owner.releaseSessionLease(borrow.lease)
        try staleEngine.prepare()
        try staleEngine.openStream()
        staleEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate))
        let entered = await Task.detached {
            await pollUntilOffMain { library.transcribeEntered }
        }.value
        #expect(entered, "the old engine's decode is held")
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }

        let nextBorrow = Task { await owner.borrowForSession(modelURL: freshURL) }
        try #require(await pollUntil { owner.cachedEngine == nil })
        #expect(library.closeSessionCount == 0, "the draining close runs off the main actor")

        library.transcribeHoldSemaphore?.signal()
        let replaced = await nextBorrow.value
        #expect(replaced.build.engine === freshEngine)
        #expect(library.closeSessionCount == 1)
        #expect(!owner.runtimePoisoned)
        owner.releaseSessionLease(replaced.lease)
    }

    @Test("retirement during an active lease latches without closing under the borrower")
    func retirementDuringActiveLeaseLatchesWithoutClose() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-retire-leased")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = ResidentCrispCallCounter()
        let owner = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: library, calls: calls
        )
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-retire-leased.gguf")
        let borrow = await owner.borrowForSession(modelURL: modelURL)
        let engine = try #require(borrow.build.engine as? CrispASREngine)
        try engine.prepare()
        #expect(library.openSessionCount == 1)

        var shutdownCalls = 0
        await owner.retireWarmEngine { shutdownCalls += 1 }

        #expect(owner.retired && owner.runtimePoisoned)
        #expect(shutdownCalls == 0)
        #expect(library.closeSessionCount == 0, "no close under an active lease")
        #expect(owner.cachedEngine == nil && owner.warmedModelPath == nil)
        #expect(owner.sessionLeaseHeld)
        owner.releaseSessionLease(borrow.lease)
        #expect(!owner.hasActiveLease)
    }

    @Test("retirement during eviction stops a concurrent borrow from building or leasing")
    func retirementDuringEvictionStopsBorrow() async throws {
        let fixture = try await makeEvictionRaceFixture()
        defer { releaseEvictionRaceHold(fixture.library) }
        let pending = Task { await fixture.owner.borrowForSession(modelURL: fixture.freshURL) }
        try #require(await pollUntil { fixture.owner.cachedEngine == nil })
        var shutdownCalls = 0
        await fixture.owner.retireWarmEngine { shutdownCalls += 1 }

        releaseEvictionRaceHold(fixture.library)
        let borrow = await pending.value

        #expect(borrow.build.engine == nil && borrow.build.failure == nil && borrow.lease == nil)
        #expect(fixture.owner.cachedEngine == nil && fixture.owner.warmedModelPath == nil)
        #expect(!fixture.owner.hasActiveLease && fixture.owner.retired)
        #expect(fixture.calls.count == 1, "no builder call after retirement")
        #expect(shutdownCalls == 0)
        #expect(fixture.library.closeSessionCount == 1, "the eviction close drained cleanly")
    }

    @Test("retirement during eviction stops a concurrent checkout from building")
    func retirementDuringEvictionStopsCheckout() async throws {
        let fixture = try await makeEvictionRaceFixture()
        defer { releaseEvictionRaceHold(fixture.library) }
        let pending = Task {
            try await fixture.owner.checkoutWarmEngine(
                modelURL: fixture.freshURL, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        try #require(await pollUntil { fixture.owner.cachedEngine == nil })
        await fixture.owner.retireWarmEngine {}

        releaseEvictionRaceHold(fixture.library)
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await pending.value
        }

        #expect(
            thrown
                == .createFailed("no native ASR engine could be built for checkout")
        )
        #expect(fixture.owner.cachedEngine == nil && !fixture.owner.importLeaseHeld)
        #expect(fixture.calls.count == 1)
        #expect(fixture.library.closeSessionCount == 1)
    }

    @Test("retirement during eviction skips a concurrent warm-up build")
    func retirementDuringEvictionSkipsWarmUp() async throws {
        let fixture = try await makeEvictionRaceFixture()
        defer { releaseEvictionRaceHold(fixture.library) }
        let task = try #require(fixture.owner.scheduleWarmUpIfNeeded(modelURL: fixture.freshURL))
        try #require(await pollUntil { fixture.owner.cachedEngine == nil })
        await fixture.owner.retireWarmEngine {}

        releaseEvictionRaceHold(fixture.library)
        await task.value

        #expect(fixture.owner.cachedEngine == nil && fixture.owner.warmedModelPath == nil)
        #expect(fixture.owner.warmUpTask == nil && fixture.owner.warmUpTaskToken == nil)
        #expect(fixture.calls.count == 1, "the warm-up skips the builder after retirement")
        #expect(fixture.library.closeSessionCount == 1)
    }

    @Test("a non-native cached engine is dropped at retirement without a runtime shutdown")
    func retirementSkipsShutdownForNonNativeEngine() async {
        let log = CallLog()
        let scripted = ScriptedASREngine(log: log, isMock: false)
        let owner = makeIsolatedResident { _, _ in ASREngineBuild(engine: scripted) }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-non-native.gguf")
        await owner.warmUpIfNeeded(modelURL: url)
        #expect(owner.cachedEngine === scripted)
        #expect(owner.warmedModelPath == url.path)

        var shutdownCalls = 0
        await owner.retireWarmEngine { shutdownCalls += 1 }

        #expect(shutdownCalls == 0, "a non-native engine closes nothing and runs no shutdown")
        #expect(owner.retired && !owner.runtimePoisoned)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil && owner.warmedModelPath == nil)
    }

    @Test("a second checkout while one is in flight refuses with the distinct reason once")
    func secondCheckoutRefusedWhileFirstInFlight() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-second-checkout")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                let call = calls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 { release.wait() }
                do {
                    let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                    return ASREngineBuild(engine: engine)
                } catch {
                    return ASREngineBuild(failure: .createFailed(error.localizedDescription))
                }
            },
            makeCapture: { ScriptedCapture() },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
        defer { release.signal() }
        let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-first-checkout.gguf")
        let secondURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-second-checkout.gguf")
        var unavailable: [ASREngineError] = []
        var resolvedURLs: [URL] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        controller.onCheckoutResolved = { _, url in
            if let url { resolvedURLs.append(url) }
        }

        let first = Task { try await controller.checkoutWarmEngine(modelURL: firstURL) { true } }
        #expect(
            await pollUntil { calls.withLock { count in count } == 1 },
            "the first checkout is in flight"
        )
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: secondURL) { true }
        }

        let refusal = ASREngineError.createFailed(
            "Engine checkout refused while another checkout is in progress"
        )
        #expect(thrown == refusal)
        #expect(unavailable == [refusal], "the refusal surfaces once on the unavailable channel")
        #expect(controller.resident.checkoutInProgress, "the first checkout keeps its claim")

        release.signal()
        let loan = try await first.value
        #expect(resolvedURLs == [firstURL], "only the delivered checkout resolves")
        #expect(unavailable == [refusal])
        #expect(calls.withLock { count in count } == 1)
        #expect(controller.resident.importLeaseHeld)
        controller.releaseImportLease(loan.lease)
        #expect(!controller.resident.importLeaseHeld)
    }

    @Test("a stale acquisition failure leaves a newer lease and its warmed path intact")
    func staleAcquireFailureLeavesNewerLeaseAndWarmedPathIntact() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-stale-failure")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = ResidentCrispCallCounter()
        let owner = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: library, calls: calls
        )
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-stale-failure.gguf")

        let firstBorrow = await owner.borrowForSession(modelURL: modelURL)
        let firstLease = try #require(firstBorrow.lease)
        #expect(owner.sessionLeaseHeld)
        owner.releaseSessionLease(firstLease)
        #expect(!owner.sessionLeaseHeld)

        let secondBorrow = await owner.borrowForSession(modelURL: modelURL)
        let secondLease = try #require(secondBorrow.lease)
        #expect(secondLease.id != firstLease.id, "the second borrow granted a fresh lease")
        #expect(secondBorrow.build.engine === owner.cachedEngine)
        owner.sessionDidStart(secondLease)
        #expect(owner.warmedModelPath == modelURL.path)

        owner.sessionAcquireFailed(firstLease)

        #expect(owner.sessionLease?.id == secondLease.id, "the stale failure released nothing")
        #expect(owner.sessionLeaseHeld && owner.hasActiveLease)
        #expect(owner.warmedModelPath == modelURL.path, "the newer session's warmed path survives")

        owner.sessionAcquireFailed(secondLease)

        #expect(!owner.sessionLeaseHeld && !owner.hasActiveLease)
        #expect(owner.warmedModelPath == nil)
        #expect(calls.count == 1, "both borrows reused the one cached engine")
    }

    @Test("retirement drains the cached engine off the main actor while the main actor stays free")
    func retirementCloseRunsOffMainActorAndDoesNotBlock() async throws {
        let fixture = try await makeEvictionRaceFixture()
        defer { releaseEvictionRaceHold(fixture.library) }
        var shutdownCalls = 0
        let retireTask = Task {
            await fixture.owner.retireWarmEngine { shutdownCalls += 1 }
        }
        try #require(
            await pollUntil { fixture.owner.retired && fixture.owner.cachedEngine == nil },
            "retirement latched on the main actor before the drain finished"
        )
        #expect(fixture.library.closeSessionCount == 0, "the held decode is still draining off-main")
        #expect(!fixture.owner.runtimePoisoned, "the close has not timed out")
        #expect(shutdownCalls == 0, "shutdown waits for the clean close")

        releaseEvictionRaceHold(fixture.library)
        await retireTask.value

        #expect(fixture.library.closeSessionCount == 1)
        #expect(shutdownCalls == 1)
        #expect(fixture.owner.retired && !fixture.owner.runtimePoisoned)
        #expect(fixture.owner.cachedEngine == nil && fixture.owner.cachedPath == nil)
    }
}

private struct EvictionRaceFixture {
    let tmp: TemporaryDirectory
    let owner: ResidentASREngine
    let library: FakeCrispASRLibrary
    let firstURL: URL
    let freshURL: URL
    let calls: ResidentCrispCallCounter
}

@MainActor
private func makeEvictionRaceFixture() async throws -> EvictionRaceFixture {
    let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-retire-race")
    let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
    let library = FakeCrispASRLibrary()
    library.vadReplies = [.failure(-3)]
    library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
    let freshEngine = try CrispASREngine(
        modelPath: modelURL, library: FakeCrispASRLibrary()
    )
    let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-retire-race-a.gguf")
    let freshURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-retire-race-b.gguf")
    let calls = ResidentCrispCallCounter()
    let owner = makeIsolatedResident { _, _ in
        do {
            if calls.bump() == 1 {
                return try ASREngineBuild(engine: CrispASREngine(
                    modelPath: modelURL, library: library
                ))
            }
            return ASREngineBuild(engine: freshEngine)
        } catch {
            return ASREngineBuild(failure: .createFailed(error.localizedDescription))
        }
    }
    let borrow = await owner.borrowForSession(modelURL: firstURL)
    let shared = try #require(borrow.build.engine as? CrispASREngine)
    owner.releaseSessionLease(borrow.lease)
    try shared.prepare()
    try shared.openStream()
    shared.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate))
    let entered = await Task.detached {
        await pollUntilOffMain { library.transcribeEntered }
    }.value
    #expect(entered, "the cached engine's decode is held before eviction")
    return EvictionRaceFixture(
        tmp: tmp, owner: owner, library: library,
        firstURL: firstURL, freshURL: freshURL, calls: calls
    )
}

private func releaseEvictionRaceHold(_ library: FakeCrispASRLibrary) {
    library.transcribeHoldSemaphore?.signal()
    library.transcribeHoldSemaphore = nil
}
