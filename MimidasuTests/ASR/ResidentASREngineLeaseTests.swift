import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
extension ResidentASREngineTests {

    // MARK: - Live-session and import leases

    @Test("live-session lease spans acquisition through stop finish and blocks eviction")
    func liveSessionLeaseSpansAcquisitionAndStopFinish() async throws {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let capture = ScriptedCapture(log: log, startGate: AsyncGate())
        let gate = try #require(capture.startGate)
        let park = SyncPark()
        defer {
            gate.open()
            park.open()
        }
        let calls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
                return ASREngineBuild(engine: engine)
            },
            makeCapture: { capture },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-live.gguf")
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-live-other.gguf")
        let beginTask = Task { try await controller.begin(modelURL: modelURL, modelID: "id") }

        try #require(await pollUntil { gate.isEntered }, "begin is parked in capture start")
        #expect(controller.resident.sessionLeaseHeld)
        #expect(controller.resident.hasActiveLease)
        #expect(controller.resident.cachedEngine === engine)
        #expect(controller.resident.warmedModelPath == nil, "readiness lands only after full acquisition")
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: otherURL) == nil)
        #expect(calls.withLock { count in count } == 1)

        gate.open()
        let started = try await beginTask.value
        #expect(started)
        #expect(controller.resident.warmedModelPath == modelURL.path)
        #expect(controller.resident.sessionLeaseHeld)

        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { failure in unavailable.append(failure) }
        let refused = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: otherURL) { true }
        }
        let refusal = ASREngineError.createFailed(
            "Engine checkout refused while a live session holds the engine"
        )
        #expect(refused == refusal)
        #expect(unavailable == [refusal])
        #expect(controller.resident.sessionLeaseHeld)

        engine.finishPark = park
        let stopTask = Task { await controller.stop() }
        try #require(await pollUntil { park.isEntered }, "stop is parked in engine finish")
        #expect(controller.resident.sessionLeaseHeld, "the lease is held through finish")
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: otherURL) == nil)
        park.open()
        await stopTask.value

        #expect(!controller.resident.sessionLeaseHeld && !controller.resident.hasActiveLease)
        #expect(controller.resident.warmedModelPath == modelURL.path)
        #expect(controller.resident.cachedEngine === engine)
        #expect(calls.withLock { count in count } == 1)
        #expect(!park.timedOut)
    }

    @Test("a failed begin acquisition releases its lease and clears readiness")
    func failedBeginAcquisitionReleasesLease() async {
        let failure = ASREngineError.createFailed("prepare failed")
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, prepareError: failure, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-begin-fail.gguf")
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { error in unavailable.append(error) }

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: modelURL, modelID: "id")
        }

        #expect(thrown == failure)
        #expect(unavailable.contains(failure))
        #expect(!controller.resident.sessionLeaseHeld && !controller.resident.hasActiveLease)
        #expect(controller.resident.warmedModelPath == nil)
        #expect(controller.resident.cachedEngine === engine)
        #expect(controller.resident.cachedPath == modelURL.path)
    }

    @Test("a model-less mock borrow leaves the cached engine and warmed path intact without a lease")
    func modelLessMockBorrowLeavesCacheAndWarmedPathIntact() async {
        let log = CallLog()
        let native = ScriptedASREngine(log: log, isMock: false)
        let mock = ScriptedASREngine(log: log, isMock: true)
        let calls = Mutex(0)
        let owner = makeIsolatedResident { url, _ in
            _ = calls.withLock { count in count += 1 }
            if url == nil { return ASREngineBuild(engine: mock) }
            return ASREngineBuild(engine: native)
        }
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-mockless.gguf")

        await owner.warmUpIfNeeded(modelURL: modelURL)
        let borrow = await owner.borrowForSession(modelURL: nil)

        #expect(borrow.build.engine === mock)
        #expect(borrow.lease == nil)
        #expect(!owner.sessionLeaseHeld && !owner.hasActiveLease)
        #expect(owner.cachedEngine === native)
        #expect(owner.cachedPath == modelURL.path)
        #expect(owner.warmedModelPath == modelURL.path)
        #expect(calls.withLock { count in count } == 2)
    }

    @Test("a leased cached engine is never evicted by another borrow or warm-up")
    func leasedCachedEngineIsNotEvictedByBorrowOrWarmUp() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-leased-cache")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = ResidentCrispCallCounter()
        let owner = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: library, calls: calls
        )
        let modelP = URL(fileURLWithPath: "/tmp/mimidasu-resident-leased-p.gguf")
        let modelQ = URL(fileURLWithPath: "/tmp/mimidasu-resident-leased-q.gguf")
        await owner.warmUpIfNeeded(modelURL: modelP)
        let borrow = await owner.borrowForSession(modelURL: modelP)
        #expect(borrow.build.engine === owner.cachedEngine)
        #expect(owner.sessionLeaseHeld && owner.hasActiveLease)
        #expect(library.openSessionCount == 1)

        #expect(owner.scheduleWarmUpIfNeeded(modelURL: modelQ) == nil)
        let refused = await owner.borrowForSession(modelURL: modelQ)
        #expect(refused.build.engine == nil)
        #expect(refused.build.failure == ASREngineError.createFailed(
            "ASR engine is in use by an active lease"
        ))
        #expect(refused.lease == nil)
        #expect(calls.count == 1)
        #expect(library.closeSessionCount == 0, "the leased cached engine is never closed")
        #expect(owner.cachedPath == modelP.path)

        owner.releaseSessionLease(borrow.lease)
        let next = await owner.borrowForSession(modelURL: modelQ)
        #expect(next.build.engine != nil)
        #expect(next.lease != nil)
        #expect(calls.count == 2)
        #expect(library.closeSessionCount == 1, "after release the different-path borrow evicts")
        #expect(owner.cachedPath == modelQ.path)
        owner.releaseSessionLease(next.lease)
    }

    @Test("import lease outlives the checkout claim and blocks eviction until release")
    func importLeaseOutlivesCheckoutClaimAndBlocksEviction() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-import")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = ResidentCrispCallCounter()
        let owner = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: library, calls: calls
        )
        let modelP = URL(fileURLWithPath: "/tmp/mimidasu-resident-import-p.gguf")
        let modelQ = URL(fileURLWithPath: "/tmp/mimidasu-resident-import-q.gguf")

        let loan = try await owner.checkoutWarmEngine(
            modelURL: modelP, shouldContinue: { true }, wireEngine: { _ in }
        )
        #expect(loan.lease.modelPath == modelP.path)
        #expect(loan.engine === owner.cachedEngine)
        #expect(owner.cachedPath == modelP.path)
        #expect(owner.warmedModelPath == modelP.path)
        #expect(owner.importLeaseHeld && owner.hasActiveLease)
        #expect(!owner.checkoutInProgress, "the checkout claim ends on delivery")
        #expect(library.openSessionCount == 1)
        #expect(calls.count == 1)

        #expect(owner.scheduleWarmUpIfNeeded(modelURL: modelQ) == nil)
        #expect(calls.count == 1)
        #expect(library.closeSessionCount == 0)

        var beginRefusal: ASREngineError?
        do {
            try owner.checkBeginAllowed()
        } catch let error as ASREngineError {
            beginRefusal = error
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(beginRefusal == ASREngineError.createFailed(
            "Session start refused while a file import is using the engine"
        ))

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await owner.checkoutWarmEngine(
                modelURL: modelQ, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        let refusal = try #require(thrown)
        #expect(refusal == ASREngineError.createFailed(
            "Engine checkout refused while an import engine is in use"
        ))
        #expect(owner.importLeaseHeld)
        #expect(owner.cachedEngine === loan.engine)
        #expect(calls.count == 1)
        #expect(library.closeSessionCount == 0)

        owner.releaseImportLease(loan.lease)
        owner.releaseImportLease(loan.lease)
        #expect(!owner.importLeaseHeld && !owner.hasActiveLease)

        await owner.warmUpIfNeeded(modelURL: modelQ)
        #expect(calls.count == 2)
        #expect(library.closeSessionCount == 1, "the released engine is evicted on the swap")
        #expect(owner.cachedPath == modelQ.path)
        #expect(owner.warmedModelPath == modelQ.path)
        #expect(!(owner.cachedEngine === loan.engine))
        #expect(library.openSessionCount == 2)
    }

    @Test("cache-hit checkout reuses the engine and a stale lease release is a no-op")
    func cacheHitCheckoutReusesEngineAndIgnoresStaleRelease() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-cache-hit")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = ResidentCrispCallCounter()
        let owner = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: library, calls: calls
        )
        let modelP = URL(fileURLWithPath: "/tmp/mimidasu-resident-hit-p.gguf")
        let modelQ = URL(fileURLWithPath: "/tmp/mimidasu-resident-hit-q.gguf")
        let staleLoan = try await owner.checkoutWarmEngine(
            modelURL: modelP, shouldContinue: { true }, wireEngine: { _ in }
        )
        owner.releaseImportLease(staleLoan.lease)
        await owner.warmUpIfNeeded(modelURL: modelQ)
        #expect(calls.count == 2)
        #expect(owner.warmedModelPath == modelQ.path)
        let cached = try #require(owner.cachedEngine)

        let loan = try await owner.checkoutWarmEngine(
            modelURL: modelQ, shouldContinue: { true }, wireEngine: { _ in }
        )
        #expect(calls.count == 2, "a cache hit checkout does not rebuild")
        #expect(loan.engine === cached)
        #expect(owner.warmedModelPath == modelQ.path)
        #expect(library.openSessionCount == 2, "the cached engine's warm session is reused")
        #expect(library.closeSessionCount == 1)
        owner.releaseImportLease(staleLoan.lease)
        #expect(owner.importLeaseHeld, "a stale lease token release is a no-op")
        owner.releaseImportLease(loan.lease)
        #expect(!owner.importLeaseHeld)
    }

    @Test("cancelled checkout holds no lease and leaves the owner claim-free")
    func cancelledCheckoutHoldsNoLease() async {
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            _ = calls.withLock { count in count += 1 }
            return ASREngineBuild()
        }
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-cancel.gguf")

        await #expect(throws: CancellationError.self) {
            _ = try await owner.checkoutWarmEngine(
                modelURL: url, shouldContinue: { false }, wireEngine: { _ in }
            )
        }

        #expect(calls.withLock { count in count } == 0)
        #expect(!owner.importLeaseHeld && !owner.hasActiveLease)
        #expect(!owner.checkoutInProgress)
        #expect(owner.cachedEngine == nil && owner.warmedModelPath == nil)
    }

    @Test("failed checkout holds no lease for mock, non-native, or failed builds")
    func failedCheckoutHoldsNoLease() async throws {
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-failed-checkout.gguf")
        let mockOwner = makeIsolatedResident { _, _ in ASREngineBuild(engine: MockASREngine()) }
        let mockThrown = await #expect(throws: ASREngineError.self) {
            _ = try await mockOwner.checkoutWarmEngine(
                modelURL: url, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        let mockError = try #require(mockThrown)
        #expect(mockError == .createFailed("no native ASR engine could be built for checkout"))
        #expect(!mockOwner.importLeaseHeld && !mockOwner.hasActiveLease)
        #expect(!mockOwner.checkoutInProgress)
        #expect(mockOwner.cachedEngine == nil && mockOwner.warmedModelPath == nil)

        let scriptedOwner = makeIsolatedResident { _, _ in
            ASREngineBuild(engine: ScriptedASREngine(isMock: false))
        }
        let scriptedThrown = await #expect(throws: ASREngineError.self) {
            _ = try await scriptedOwner.checkoutWarmEngine(
                modelURL: url, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        let scriptedError = try #require(scriptedThrown)
        #expect(scriptedError == .createFailed("no native ASR engine could be built for checkout"))
        #expect(!scriptedOwner.importLeaseHeld && !scriptedOwner.hasActiveLease)
        #expect(!scriptedOwner.checkoutInProgress)
        #expect(scriptedOwner.warmedModelPath == nil)

        let failure = ASREngineError.runtimeNotFound("missing dylib")
        let failedOwner = makeIsolatedResident { _, _ in ASREngineBuild(failure: failure) }
        let failedThrown = await #expect(throws: ASREngineError.self) {
            _ = try await failedOwner.checkoutWarmEngine(
                modelURL: url, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        let failedError = try #require(failedThrown)
        #expect(failedError == failure)
        #expect(!failedOwner.importLeaseHeld && !failedOwner.hasActiveLease)
        #expect(!failedOwner.checkoutInProgress)
        #expect(failedOwner.cachedEngine == nil && failedOwner.warmedModelPath == nil)
    }

    @Test("quit latch keeps the import lease held without closing until the producer releases")
    func quitLatchKeepsImportLeaseHeldUntilRelease() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-quit-latch")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let owner = makeResidentCrispOwner(
            modelFileURL: modelFileURL, library: library, calls: ResidentCrispCallCounter()
        )
        let url = URL(fileURLWithPath: "/tmp/mimidasu-resident-quit-latch.gguf")
        let loan = try await owner.checkoutWarmEngine(
            modelURL: url, shouldContinue: { true }, wireEngine: { _ in }
        )
        #expect(library.openSessionCount == 1)

        owner.latchRetiredWithoutClose()

        #expect(owner.retired && owner.runtimePoisoned)
        #expect(library.closeSessionCount == 0, "the latch never closes under the borrower")
        #expect(owner.cachedEngine == nil && owner.warmedModelPath == nil)
        #expect(owner.importLeaseHeld && owner.hasActiveLease)
        owner.releaseImportLease(loan.lease)
        #expect(!owner.importLeaseHeld && !owner.hasActiveLease)
    }

    // MARK: - Mutual exclusion and stale warm-up

    @Test("checkout during an in-flight begin refuses with the exact error once")
    func checkoutRefusedWhileBeginInFlight() async throws {
        let log = CallLog()
        let capture = ScriptedCapture(log: log)
        let gate = AsyncGate()
        capture.startGate = gate
        let engine = ScriptedASREngine(log: log, isMock: false)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            makeCapture: { capture },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
        defer { gate.open() }
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { error in unavailable.append(error) }
        let beginURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-begin-inflight.gguf")
        let checkoutURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-checkout-refused.gguf")
        let beginTask = Task { try await controller.begin(modelURL: beginURL, modelID: "id") }

        try #require(await pollUntil { gate.isEntered }, "begin is suspended in acquisition")
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.checkoutWarmEngine(modelURL: checkoutURL) { true }
        }

        let expected = ASREngineError.createFailed(
            "Engine checkout refused while a session start is in progress"
        )
        #expect(thrown == expected)
        #expect(unavailable == [expected], "the refusal surfaces exactly once")
        #expect(!controller.resident.checkoutInProgress)
        #expect(controller.resident.sessionLeaseHeld, "begin's lease is untouched")

        gate.open()
        #expect(try await beginTask.value)
        await controller.stop()
        #expect(!controller.resident.sessionLeaseHeld)
    }

    @Test("begin during an active import lease refuses with the exact error once")
    func beginRefusedWhileImportLeaseHeld() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-begin-import")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let calls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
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
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-import-begin.gguf")
        let loan = try await controller.checkoutWarmEngine(modelURL: modelURL) { true }
        #expect(controller.resident.importLeaseHeld)
        var unavailable: [ASREngineError] = []
        controller.onEngineUnavailable = { error in unavailable.append(error) }
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-import-begin-other.gguf")

        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await controller.begin(modelURL: otherURL, modelID: "id")
        }

        let expected = ASREngineError.createFailed(
            "Session start refused while a file import is using the engine"
        )
        #expect(thrown == expected)
        #expect(unavailable == [expected])
        #expect(!controller.resident.beginInProgress)
        #expect(controller.resident.importLeaseHeld)
        #expect(controller.resident.cachedEngine === loan.engine)
        #expect(calls.withLock { count in count } == 1)
        #expect(library.closeSessionCount == 0)
        controller.releaseImportLease(loan.lease)
        #expect(!controller.resident.importLeaseHeld)
    }

    @Test("a stale warm-up cannot close the engine begin built")
    func staleWarmUpCannotCloseEngineBeginBuilt() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-stale")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let release = DispatchSemaphore(value: 0)
        let log = CallLog()
        let calls = Mutex(0)
        let engines = Mutex<[CrispASREngine]>([])
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, _ in
                let call = calls.withLock { count -> Int in
                    count += 1
                    return count
                }
                log.record("factory \(url?.lastPathComponent ?? "nil")")
                if call == 1 { release.wait() }
                do {
                    let engine = try CrispASREngine(modelPath: modelFileURL, library: library)
                    engines.withLock { list in list.append(engine) }
                    return ASREngineBuild(engine: engine)
                } catch {
                    return ASREngineBuild(failure: .createFailed(error.localizedDescription))
                }
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true },
            quarantine: ASRRuntimeQuarantine()
        )
        defer { release.signal() }
        let warmUpURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-stale-warm.gguf")
        let beginURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-stale-begin.gguf")
        let warmUp = Task { await controller.warmUpIfNeeded(modelURL: warmUpURL) }
        #expect(await pollUntil { log.names.contains("factory mimidasu-resident-stale-warm.gguf") })
        let begin = Task { try await controller.begin(modelURL: beginURL, modelID: "id") }
        #expect(await pollUntil { controller.resident.beginInProgress })
        let extraURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-stale-extra.gguf")
        #expect(controller.scheduleWarmUpIfNeeded(modelURL: extraURL) == nil)

        release.signal()
        _ = await warmUp.value
        let started = try await begin.value
        #expect(started)
        let built = engines.withLock { list in list }
        #expect(built.count == 2)
        #expect(controller.resident.cachedEngine === built[1])
        #expect(controller.resident.warmedModelPath == beginURL.path)
        #expect(controller.resident.sessionLeaseHeld)
        #expect(controller.resident.warmUpTask == nil)
        #expect(library.closeSessionCount == 1, "only the stale warm-up engine was closed")
        #expect(library.openSessionCount == 2)

        await controller.stop()
        #expect(!controller.resident.sessionLeaseHeld)
        #expect(controller.resident.cachedEngine === built[1])
        #expect(library.closeSessionCount == 1, "begin's engine stays open after stop")

        let evict = try #require(controller.scheduleWarmUpIfNeeded(modelURL: warmUpURL))
        await evict.value
        let builtAfter = engines.withLock { list in list }
        #expect(builtAfter.count == 3)
        #expect(library.closeSessionCount == 2, "the next swap after stop evicts the released engine")
        #expect(controller.resident.cachedEngine === builtAfter[2])
        #expect(controller.resident.warmedModelPath == warmUpURL.path)
    }

    // MARK: - Import run integration

    @Test("a file import run holds the owner's import lease until the producer ends")
    func fileImportRunHoldsImportLeaseUntilProducerEnds() async throws {
        let tmp = try TemporaryDirectory(prefix: "mimidasu-resident-import-run")
        let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let library = FakeCrispASRLibrary()
        let crispEngine = try CrispASREngine(modelPath: modelFileURL, library: library)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { _, _ in ASREngineBuild(engine: crispEngine) },
            makeCapture: { ScriptedCapture() },
            warmUpEnabled: { false },
            quarantine: ASRRuntimeQuarantine()
        )
        let gate = AsyncGate()
        defer { gate.open() }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.gate = gate
            state.gateAtServe = 2
        }
        let checkoutFn: @Sendable (URL, @escaping @Sendable () -> Bool) async throws
            -> CheckedOutImportEngine = { _, shouldContinue in
                let loan = try await controller.checkoutWarmEngine(
                    modelURL: modelFileURL, shouldContinue: shouldContinue
                )
                return CheckedOutImportEngine(engine: loan.engine) {
                    await MainActor.run {
                        controller.releaseImportLease(loan.lease)
                    }
                }
            }
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: decoder, checkoutFn: checkoutFn
        )
        let leaseHeldAtTerminal = Mutex<Bool?>(nil)
        let recordedTerminal = harness.job.onTerminal
        harness.job.onTerminal = { outcome in
            leaseHeldAtTerminal.withLock { current in
                current = controller.resident.importLeaseHeld
            }
            recordedTerminal?(outcome)
        }
        await FileImportJobFixtures.pressAndProceed(harness)

        try #require(await pollUntil(timeout: resultTimeout) { gate.isEntered })
        #expect(!controller.resident.checkoutInProgress)
        #expect(controller.resident.importLeaseHeld, "the lease outlives the checkout call")
        #expect(controller.resident.hasActiveLease)
        #expect(controller.resident.cachedEngine === crispEngine)
        #expect(harness.recorder.terminals.isEmpty)

        gate.open()
        #expect(await pollUntil(timeout: resultTimeout) {
            harness.recorder.terminals == [.restaged]
        })
        #expect(
            leaseHeldAtTerminal.withLock { current in current } == false,
            "the import lease releases before terminal delivery"
        )
        #expect(await pollUntil(timeout: resultTimeout) {
            !controller.resident.importLeaseHeld
        })
        #expect(!controller.resident.hasActiveLease)
    }

    @Test("warm-up builds without a native engine clear the warmed path and cache")
    func warmUpWithoutNativeEngineClearsWarmedPath() async {
        let log = CallLog()
        let calls = Mutex(0)
        let owner = makeIsolatedResident { _, _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            log.record("factory")
            if call == 1 { return ASREngineBuild() }
            return ASREngineBuild(engine: MockASREngine())
        }
        let firstURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-empty.gguf")
        let secondURL = URL(fileURLWithPath: "/tmp/mimidasu-resident-mock.gguf")

        await owner.warmUpIfNeeded(modelURL: firstURL)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(owner.warmUpTask == nil && owner.warmUpTaskToken == nil)

        await owner.warmUpIfNeeded(modelURL: secondURL)
        #expect(owner.cachedEngine == nil && owner.cachedPath == nil)
        #expect(owner.warmedModelPath == nil)
        #expect(calls.withLock { count in count } == 2)
    }
}
