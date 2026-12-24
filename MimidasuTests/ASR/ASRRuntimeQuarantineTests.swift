import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
@Suite("ASR runtime quarantine", Tier1Trait())
struct ASRRuntimeQuarantineTests {
    private let restartMessage = "Restart Mimidasu to use speech models again."

    @Test("latch is sticky and reset clears it for a fresh instance")
    func latchAndReset() {
        let quarantine = ASRRuntimeQuarantine()
        #expect(!quarantine.isQuarantined)
        #expect(ASRRuntimeQuarantine.restartMessage == restartMessage)
        quarantine.latch()
        #expect(quarantine.isQuarantined)
        quarantine.latch()
        #expect(quarantine.isQuarantined)
        quarantine.resetForTesting()
        #expect(!quarantine.isQuarantined)
    }

    @Test("residents and controllers default to the shared quarantine")
    func sharedIsDefault() {
        let resident = ResidentASREngine()
        #expect(resident.quarantine === ASRRuntimeQuarantine.shared)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue()
        )
        #expect(controller.runtimeQuarantine === ASRRuntimeQuarantine.shared)
    }

    @Test("a latched quarantine refuses every entry point and reset restores them")
    func quarantineRefusesEntryPointsUntilReset() async {
        let quarantine = ASRRuntimeQuarantine()
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let calls = Mutex(0)
        let owner = ResidentASREngine(
            makeEngine: { _, _ in
                _ = calls.withLock { count in count += 1 }
                return ASREngineBuild(engine: engine)
            },
            quarantine: quarantine
        )
        let modelURL = URL(fileURLWithPath: "/tmp/mimidasu-quarantine-model.gguf")
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-quarantine-other.gguf")
        await owner.warmUpIfNeeded(modelURL: modelURL)
        #expect(owner.cachedEngine === engine)
        #expect(owner.warmedModelPath == modelURL.path)

        quarantine.latch()
        #expect(owner.runtimeQuarantined)
        #expect(owner.quarantine.isQuarantined)
        let expected = ASREngineError.createFailed(restartMessage)
        #expect(owner.scheduleWarmUpIfNeeded(modelURL: otherURL) == nil)
        await owner.warmUpIfNeeded(modelURL: otherURL)
        #expect(calls.withLock { count in count } == 1)
        let borrow = await owner.borrowForSession(modelURL: modelURL)
        #expect(borrow.build.engine == nil)
        #expect(borrow.build.failure == expected)
        #expect(borrow.lease == nil)
        #expect(owner.cachedEngine === engine, "a quarantined borrow leaves the cache untouched")
        #expect(calls.withLock { count in count } == 1)
        #expect(throws: expected) {
            try owner.checkBeginAllowed()
        }
        #expect(throws: expected) {
            try owner.checkCheckoutAllowed()
        }
        let thrown = await #expect(throws: ASREngineError.self) {
            _ = try await owner.checkoutWarmEngine(
                modelURL: modelURL, shouldContinue: { true }, wireEngine: { _ in }
            )
        }
        #expect(thrown == expected)
        #expect(!owner.checkoutInProgress && !owner.importLeaseHeld)
        #expect(await owner.prepareUpdateEviction(targetPath: modelURL.path) == .runtimePoisoned)
        #expect(owner.cachedEngine === engine && owner.warmedModelPath == modelURL.path)

        quarantine.resetForTesting()
        #expect(!owner.runtimeQuarantined)
        let again = await owner.borrowForSession(modelURL: modelURL)
        #expect(again.build.engine === engine)
        #expect(again.lease != nil)
        owner.releaseSessionLease(again.lease)
    }

    @Test("a leaked close on one owner quarantines another owner sharing the latch until reset")
    func leakedCloseQuarantinesOtherOwners() async throws {
        let quarantine = ASRRuntimeQuarantine()
        let log = CallLog()
        let otherEngine = ScriptedASREngine(log: log, isMock: false)
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-quarantine-peer.gguf")
        let freshURL = URL(fileURLWithPath: "/tmp/mimidasu-quarantine-fresh.gguf")
        let peer = ResidentASREngine(
            makeEngine: { _, _ in ASREngineBuild(engine: otherEngine) },
            quarantine: quarantine
        )
        await peer.warmUpIfNeeded(modelURL: otherURL)
        #expect(peer.cachedEngine === otherEngine)
        #expect(!peer.runtimeQuarantined)

        let fixture = try await makeLeakingLeaseFixture(quarantine: quarantine)
        defer { fixture.releaseHold() }
        let leaker = fixture.owner
        #expect(await leaker.evictCachedEngine())
        #expect(leaker.runtimePoisoned && leaker.runtimeQuarantined)
        #expect(quarantine.isQuarantined)
        #expect(fixture.library.closeSessionCount == 0, "the held decode leaked the session")
        #expect(leaker.cachedEngine == nil && leaker.warmedModelPath == nil)

        #expect(peer.runtimeQuarantined, "the quarantine is process-wide, not owner-local")
        #expect(!peer.runtimePoisoned)
        let expected = ASREngineError.createFailed(restartMessage)
        #expect(peer.scheduleWarmUpIfNeeded(modelURL: freshURL) == nil)
        let refused = await peer.borrowForSession(modelURL: otherURL)
        #expect(refused.build.engine == nil)
        #expect(refused.build.failure == expected)
        #expect(refused.lease == nil)
        #expect(peer.cachedEngine === otherEngine, "the peer cache is untouched by the quarantine")
        #expect(throws: expected) {
            try peer.checkBeginAllowed()
        }
        #expect(throws: expected) {
            try peer.checkCheckoutAllowed()
        }

        quarantine.resetForTesting()
        #expect(!peer.runtimeQuarantined)
        let recovered = await peer.borrowForSession(modelURL: otherURL)
        #expect(recovered.build.engine === otherEngine)
        peer.releaseSessionLease(recovered.lease)
        #expect(leaker.runtimeQuarantined, "the leaking owner keeps its local poison latch")
        #expect(await leaker.prepareUpdateEviction(targetPath: fixture.modelURL.path) == .runtimePoisoned)
        leaker.rearmWarmCacheForTesting()
        #expect(!leaker.runtimeQuarantined)
    }

    @Test("clean retirement leaves quarantine clear while the abandoned latch quarantines past rearm")
    func retirementQuarantineLatches() async {
        let log = CallLog()
        let engine = ScriptedASREngine(log: log, isMock: false)
        let quarantine = ASRRuntimeQuarantine()
        let owner = ResidentASREngine(
            makeEngine: { _, _ in ASREngineBuild(engine: engine) },
            quarantine: quarantine
        )
        let url = URL(fileURLWithPath: "/tmp/mimidasu-quarantine-retire.gguf")
        await owner.warmUpIfNeeded(modelURL: url)
        await owner.retireWarmEngine {}
        #expect(owner.retired && !owner.runtimePoisoned && !quarantine.isQuarantined)
        #expect(!owner.runtimeQuarantined)

        owner.rearmWarmCacheForTesting()
        await owner.warmUpIfNeeded(modelURL: url)
        #expect(owner.cachedEngine === engine)

        owner.latchRetiredWithoutClose()
        #expect(owner.retired && owner.runtimePoisoned && quarantine.isQuarantined)
        #expect(owner.runtimeQuarantined)
        owner.rearmWarmCacheForTesting()
        #expect(!owner.retired && !owner.runtimePoisoned)
        #expect(quarantine.isQuarantined && owner.runtimeQuarantined, "rearm clears only the owner's latch")
        let refused = await owner.borrowForSession(modelURL: url)
        #expect(refused.build.engine == nil)
        #expect(refused.build.failure == .createFailed(restartMessage))

        quarantine.resetForTesting()
        #expect(!owner.runtimeQuarantined)
        let rebuilt = await owner.borrowForSession(modelURL: url)
        #expect(rebuilt.build.engine === engine)
        owner.releaseSessionLease(rebuilt.lease)
    }
}

private struct LeakingLeaseFixture {
    let tmp: TemporaryDirectory
    let owner: ResidentASREngine
    let library: FakeCrispASRLibrary
    let modelURL: URL

    func releaseHold() {
        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
    }
}

@MainActor
private func makeLeakingLeaseFixture(
    quarantine: ASRRuntimeQuarantine
) async throws -> LeakingLeaseFixture {
    let tmp = try TemporaryDirectory(prefix: "mimidasu-quarantine-leak")
    let modelFileURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
    let library = FakeCrispASRLibrary()
    library.vadReplies = [.failure(-3)]
    library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
    let leakingEngine = try CrispASREngine(modelPath: modelFileURL, library: library)
    leakingEngine.closeDrainTimeout = 0.05
    let owner = ResidentASREngine(
        makeEngine: { _, _ in ASREngineBuild(engine: leakingEngine) },
        quarantine: quarantine
    )
    let staleURL = URL(fileURLWithPath: "/tmp/mimidasu-quarantine-stale.gguf")
    let borrow = await owner.borrowForSession(modelURL: staleURL)
    owner.sessionDidStart(borrow.lease)
    owner.releaseSessionLease(borrow.lease)
    try leakingEngine.prepare()
    try leakingEngine.openStream()
    leakingEngine.push([Float](repeating: 0.1, count: 12 * CrispASREngine.sampleRate))
    let entered = await Task.detached {
        await pollUntilOffMain { library.transcribeEntered }
    }.value
    #expect(entered)
    return LeakingLeaseFixture(
        tmp: tmp, owner: owner, library: library, modelURL: staleURL
    )
}
