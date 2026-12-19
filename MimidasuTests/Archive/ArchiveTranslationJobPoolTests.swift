import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// A manually advanced clock for cooldown windows: the job reads time only
/// through its injected closure, so advancing this instant is what lets a
/// parked cooldown wait observe expiry.
final class PoolFakeClock: @unchecked Sendable {
    private let instant = Mutex(ContinuousClock.now)

    func now() -> ContinuousClock.Instant {
        instant.withLock { current in current }
    }

    func advance(by duration: Duration) {
        instant.withLock { current in current = current.advanced(by: duration) }
    }
}

/// A sleep stand-in that parks each call until the test releases a slice:
/// releasing before a park pre-authorizes the next one, so a stepwise
/// release can never be lost between two slices.
final class PoolSleepGate: @unchecked Sendable {
    private struct State {
        var permits = 0
        var parks = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    /// Sleep calls entered, parked or not — the observable that a cooldown
    /// wait is parked (and still parked after a slice).
    var parkCount: Int {
        state.withLock { current in current.parks }
    }

    func park() async {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { current -> CheckedContinuation<Void, Never>? in
                current.parks += 1
                guard current.permits == 0 else {
                    current.permits -= 1
                    return continuation
                }
                current.waiters.append(continuation)
                return nil
            }
            immediate?.resume()
        }
    }

    /// Resumes that many parked (or next) sleeps, oldest first.
    func releaseSlices(_ count: Int = 1) {
        for _ in 0 ..< count {
            let waiter = state.withLock { current -> CheckedContinuation<Void, Never>? in
                guard !current.waiters.isEmpty else {
                    current.permits += 1
                    return nil
                }
                return current.waiters.removeFirst()
            }
            waiter?.resume()
        }
    }

    /// Resumes every currently parked sleep.
    func releaseAll() {
        let parked = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            let waiters = current.waiters
            current.waiters.removeAll()
            return waiters
        }
        for waiter in parked {
            waiter.resume()
        }
    }
}

/// One pooled cooldown run driven to the drained-wait point: the prime wave
/// launched, the rate-limited opener processed, the other airborne sentence
/// landed during the cooldown, and the wait parked at zero in flight.
private struct CooldownDrive {
    let job: ArchiveTranslationJob
    let fake: PeakTrackingEngine
    let gate: CountingGate
    let recorder: Recorder
    let clock: PoolFakeClock
    let sleepGate: PoolSleepGate
    let runTask: Task<Void, Never>
    let enteredAtPause: Int
}

/// Pooled bulk-run behavior: the bounded sliding window starts narrow and
/// grows only on recorded successes, a rate-limit notice pauses new launches
/// (never landings) job-wide, quota and probe failures stop refills, and
/// cancel or credential loss stops launches while airborne work still lands.
@MainActor
@Suite("ArchiveTranslationJob pool", Tier1Trait())
struct ArchiveTranslationJobPoolTests {

    func wireJob(
        _ job: ArchiveTranslationJob,
        engine: PeakTrackingEngine,
        recorder: Recorder,
        kind: TranslationEngineKind = .openai,
        bound: Int
    ) {
        job.resolveEngine = { _, _ in
            .ready(engine: engine, kind: kind, capturedCredential: "cred")
        }
        job.land = recorder.recordLanding
        job.onEvent = recorder.recordEvent
        job.concurrencyBound = { bound }
    }

    func wireClock(
        _ job: ArchiveTranslationJob, clock: PoolFakeClock, sleepGate: PoolSleepGate
    ) {
        job.now = { clock.now() }
        job.sleep = { _ in await sleepGate.park() }
    }

    func releasePermits(_ gate: CountingGate, _ count: Int) {
        for _ in 0 ..< count {
            gate.release()
        }
    }

    /// Releases every gate and clock a run could be parked on, then waits
    /// bounded for the job to idle so a diverged drive fails fast instead
    /// of parking its run task forever.
    func unblockAndFinish(
        job: ArchiveTranslationJob, gate: CountingGate,
        clock: PoolFakeClock? = nil, sleepGate: PoolSleepGate? = nil,
        runTask: Task<Void, Never>
    ) async {
        for _ in 0 ..< 6 {
            clock?.advance(by: .seconds(3600))
            sleepGate?.releaseAll()
            releasePermits(gate, 40)
            sleepGate?.releaseAll()
            if await pollUntil(timeout: 2) { job.activity == .idle } {
                break
            }
        }
        #expect(job.activity == .idle, "the unblocked run finishes")
        if job.activity == .idle {
            await runTask.value
        }
    }

    /// Releases permits one at a time until the observable holds, bounded
    /// by the airborne count: gate resume order is not launch order under
    /// load, so one release may complete the wrong child.
    func releaseUntil(
        _ gate: CountingGate, maxReleases: Int = 4,
        _ observable: @MainActor () -> Bool
    ) async {
        for _ in 0 ..< maxReleases {
            gate.release()
            if await pollUntil(timeout: 1, observable) {
                return
            }
        }
    }

    func isFinishedEvent(_ event: ArchiveTranslationJob.Event) -> Bool {
        if case .finished = event { return true }
        return false
    }

    /// Exact session/language/translated match for a finished terminal,
    /// leaving the failed-index set to its own order-free assertion:
    /// concurrent failures append in completion order, not index order.
    func finishedMatches(
        _ event: ArchiveTranslationJob.Event?, sessionID: Int64, lang: String, translated: Int
    ) -> Bool {
        guard let event,
              case let .finished(actualSession, actualLang, actualTranslated, _) = event
        else { return false }
        return actualSession == sessionID && actualLang == lang && actualTranslated == translated
    }

    func isCancelledEvent(_ event: ArchiveTranslationJob.Event) -> Bool {
        if case .cancelled = event { return true }
        return false
    }

    func isRevokedEvent(_ event: ArchiveTranslationJob.Event) -> Bool {
        if case .revoked = event { return true }
        return false
    }

    func isProgressEvent(_ event: ArchiveTranslationJob.Event) -> Bool {
        if case .progress = event { return true }
        return false
    }

    // MARK: - Window size

    @Test("the window reaches the cap only through a streak of recorded successes", Tier0Trait())
    func rampReachesCapThroughSuccessStreak() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 60)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2 && fake.peakInFlight == 2
            },
            "the cold window starts narrow"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                recorder.landedIndexes.count == 25
                    && fake.completionsCount == 25
                    && fake.currentInFlight == 3
                    && fake.peakInFlight == 3
            },
            "twenty-five successes widen the window by one"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                recorder.landedIndexes.count == 50
                    && fake.completionsCount == 50
                    && fake.currentInFlight == 4
                    && fake.peakInFlight == 4
            },
            "fifty successes widen the window to the cap"
        )

        releasePermits(gate, 30)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(Set(recorder.landedIndexes) == Set(0 ..< 60))
        #expect(fake.enteredCount == 60)
        #expect(fake.peakInFlight == 4)
        #expect(fake.recordedBatches.count == 60)
        #expect(
            fake.recordedBatches.allSatisfy { batch in batch.count == 1 },
            "one sentence per engine call"
        )
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 60, failedIndexes: [])
        )
    }

    @Test("a bound of one keeps the serial walk and its landing order", Tier0Trait())
    func boundOneStaysSerial() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 1)
        releasePermits(gate, 20)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
        let runTask = Task { await job.run() }
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.peakInFlight == 1)
        #expect(fake.enteredCount == 5)
        #expect(recorder.landedIndexes == [0, 1, 2, 3, 4])
        #expect(job.failureIndexes.isEmpty)
    }

    @Test("on-device and fixed-contract kinds never pool, whatever the bound")
    func appleGoogleDeepLStaySerial() async {
        for kind in [TranslationEngineKind.appleFast, .google, .deepl] {
            let gate = CountingGate()
            let fake = PeakTrackingEngine(gate: gate)
            let job = ArchiveTranslationJob()
            let recorder = Recorder()
            wireJob(job, engine: fake, recorder: recorder, kind: kind, bound: 4)
            releasePermits(gate, 20)

            #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
            let runTask = Task { await job.run() }
            await unblockAndFinish(job: job, gate: gate, runTask: runTask)

            #expect(fake.peakInFlight == 1, "\(kind.rawValue) never overlaps calls")
            #expect(fake.enteredCount == 5)
            #expect(recorder.landedIndexes.count == 5)
        }
    }

    @Test("a mid-pool cancel lands the airborne wave and launches nothing more")
    func cancelMidPoolLandsAirborneWithoutRefill() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 8)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2 && fake.peakInFlight == 2
            },
            "the prime wave parks in the engine"
        )

        job.cancel()
        releasePermits(gate, 20)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.enteredCount == 2, "no sentence launches after the cancel")
        #expect(Set(recorder.landedIndexes) == [0, 1], "airborne successes still land")
        #expect(job.failureIndexes.isEmpty)
        #expect(
            recorder.events.contains(.progress(processed: 2, total: 8)),
            "airborne landings still publish progress"
        )
        #expect(recorder.events.last == .cancelled(translated: 2))
    }

    @Test("a credential flipped after the prime wave stops refills and revokes")
    func credentialFlipStopsRefillAfterPrimeWave() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)
        let stillValid = Mutex(true)
        job.credentialStillValid = { _, _ in
            stillValid.withLock { current in current }
        }

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 6)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) { fake.enteredCount == 2 },
            "the prime wave launches on the captured credential"
        )

        stillValid.withLock { current in current = false }
        releasePermits(gate, 20)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.enteredCount == 2, "no sentence launches on the replaced credential")
        #expect(
            recorder.landedIndexes.allSatisfy { index in index == 0 || index == 1 },
            "only prime-wave sentences may land"
        )
        #expect(
            recorder.events.last != nil
                && isRevokedEvent(recorder.events.last ?? .started(total: 0)),
            "the run posts the revoked terminal"
        )
        #expect(
            !recorder.events.contains { event in isFinishedEvent(event) },
            "a revocation never also posts finished"
        )
    }
}

/// A reference-type validity flag for credential-flip choreography:
/// handed to a drive, then flipped later from the test body while the
/// run is parked.
final class ValidityBox: @unchecked Sendable {
    private let value = Mutex<Bool>(true)

    var isValid: Bool {
        get { value.withLock { current in current } }
        set { value.withLock { current in current = newValue } }
    }
}

/// The shared-cooldown cases: a parked wait wakes slice by slice, launch
/// gating freezes refills without holding landings, and a cancel or a
/// credential trip during the wait ends the run from inside the wait.
extension ArchiveTranslationJobPoolTests {

    /// Drives a two-wide run to its drained cooldown wait: the opener has
    /// fired and thrown its rate limit, the sentence launched alongside it
    /// has landed during the cooldown, and the job is parked in the wait.
    private func makeCooldownDrive(
        hookValue: TimeInterval?,
        hookFires: Int,
        validBox: ValidityBox? = nil
    ) async -> CooldownDrive {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(
            text: "s0",
            outcome: .throwError(.rateLimited),
            hookValue: hookValue,
            hookFires: hookFires
        )
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        if let validBox {
            job.credentialStillValid = { _, _ in
                validBox.isValid
            }
        }
        let clock = PoolFakeClock()
        let sleepGate = PoolSleepGate()
        wireClock(job, clock: clock, sleepGate: sleepGate)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 4)))
        let runTask = Task { await job.run() }
        #expect(await pollUntil(timeout: 10) { fake.enteredCount == 2 }, "the prime wave launches")
        await releaseUntil(gate) { job.runProgress?.isPausedForRateLimit == true }
        #expect(await pollUntil(timeout: 10) { job.runProgress?.isPausedForRateLimit == true }, "the opener pauses new launches")
        let landedAtPause = recorder.landedIndexes.count
        let enteredAtPause = fake.enteredCount
        await releaseUntil(gate) { recorder.landedIndexes.count > landedAtPause }
        #expect(
            await pollUntil(timeout: 10) {
                recorder.landedIndexes.count > landedAtPause
                    && job.runProgress?.isPausedForRateLimit == true
                    && fake.enteredCount == enteredAtPause
            },
            "the airborne sentence lands during the cooldown without a refill"
        )
        #expect(await pollUntil(timeout: 10) { sleepGate.parkCount >= 1 }, "the drained job parks in the cooldown wait")
        return CooldownDrive(
            job: job, fake: fake, gate: gate, recorder: recorder, clock: clock,
            sleepGate: sleepGate, runTask: runTask, enteredAtPause: enteredAtPause
        )
    }

    @Test("a rate limit freezes launches, not landings, until the hint expires")
    func cooldownFreezesLaunchesNotLandings() async {
        let drive = await makeCooldownDrive(hookValue: 60, hookFires: 1)

        drive.clock.advance(by: .seconds(61))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount > 2
                    && drive.job.runProgress?.isPausedForRateLimit == false
            },
            "expiry launches probes and clears the pause"
        )

        releasePermits(drive.gate, 20)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.job.failureIndexes == [0])
        #expect(Set(drive.recorder.landedIndexes) == [1, 2, 3])
        #expect(drive.fake.enteredCount == 4)
        #expect(
            drive.recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 3, failedIndexes: [0])
        )
    }

    @Test("a rate limit without a hint waits out the job default window")
    func missingHintUsesDefaultCooldown() async {
        let cooldown = ArchiveTranslationJob.rateLimitCooldownDefault
        let drive = await makeCooldownDrive(hookValue: nil, hookFires: 1)
        let parksBefore = drive.sleepGate.parkCount

        drive.clock.advance(by: .seconds(cooldown - 1))
        drive.sleepGate.releaseSlices(2)
        #expect(
            await pollUntil(timeout: 10) {
                drive.sleepGate.parkCount > parksBefore && drive.fake.enteredCount == drive.enteredAtPause
            },
            "the wait re-parks and launches nothing before the default expires"
        )
        #expect(drive.fake.enteredCount == drive.enteredAtPause, "launches stay frozen inside the default window")

        drive.clock.advance(by: .seconds(2))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount > 2
                    && drive.job.runProgress?.isPausedForRateLimit == false
            },
            "passing the default window resumes launches"
        )

        releasePermits(drive.gate, 20)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.job.failureIndexes == [0])
        #expect(Set(drive.recorder.landedIndexes) == [1, 2, 3])
    }

    @Test("a terminal rate limit whose notice never fired still opens a cooldown")
    func synthesizedEpisodeFromUnfiredRateLimit() async {
        let cooldown = ArchiveTranslationJob.rateLimitCooldownDefault
        let drive = await makeCooldownDrive(hookValue: nil, hookFires: 0)

        drive.clock.advance(by: .seconds(cooldown + 1))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount > 2
                    && drive.job.runProgress?.isPausedForRateLimit == false
            },
            "the synthesized window expires and launches resume"
        )

        releasePermits(drive.gate, 20)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.job.failureIndexes == [0])
        #expect(Set(drive.recorder.landedIndexes) == [1, 2, 3])
    }

    /// Drives the two noticing sentences to the drained wait: both have
    /// fired and failed, and the longer notice owns the frozen window.
    private func makeMaxHintDrive() async -> CooldownDrive {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(
            text: "s0", outcome: .throwError(.serverError(500)), hookValue: 60, hookFires: 1
        )
        fake.script(
            text: "s1", outcome: .throwError(.serverError(500)), hookValue: nil, hookFires: 1
        )
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        let clock = PoolFakeClock()
        let sleepGate = PoolSleepGate()
        wireClock(job, clock: clock, sleepGate: sleepGate)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 4)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) { fake.enteredCount == 2 },
            "both noticing sentences launch together"
        )
        releasePermits(gate, 2)
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount == 2
                    && job.failureIndexes.count == 2
                    && sleepGate.parkCount >= 1
                    && fake.enteredCount == 2
            },
            "both failures process and the drained job parks"
        )
        return CooldownDrive(
            job: job, fake: fake, gate: gate, recorder: recorder, clock: clock,
            sleepGate: sleepGate, runTask: runTask, enteredAtPause: fake.enteredCount
        )
    }

    @Test("the longest notice wins when concurrent fires disagree")
    func maxHintWinsOverMissingHint() async {
        let drive = await makeMaxHintDrive()
        let parksBefore = drive.sleepGate.parkCount

        drive.clock.advance(by: .seconds(11))
        drive.sleepGate.releaseSlices(2)
        #expect(
            await pollUntil(timeout: 10) {
                drive.sleepGate.parkCount > parksBefore && drive.fake.enteredCount == drive.enteredAtPause
            },
            "the long hint keeps launches frozen past the default window"
        )
        #expect(drive.fake.enteredCount == 2)

        drive.clock.advance(by: .seconds(50))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount > 2 && drive.job.runProgress?.isPausedForRateLimit == false
            },
            "past the long hint, launches resume"
        )

        releasePermits(drive.gate, 20)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(Set(drive.job.failureIndexes) == [0, 1])
        #expect(drive.job.translatedCount == 2)
        #expect(Set(drive.recorder.landedIndexes) == [2, 3])
        #expect(
            drive.recorder.events.last != nil
                && isFinishedEvent(drive.recorder.events.last ?? .started(total: 0))
        )
    }

    @Test("a cancel inside the cooldown wait bails out without launching")
    func cancelDuringCooldownWait() async {
        let drive = await makeCooldownDrive(hookValue: 60, hookFires: 1)

        drive.job.cancel()
        drive.sleepGate.releaseSlices(1)
        #expect(
            await pollUntil(timeout: 10) {
                drive.recorder.events.contains { event in isCancelledEvent(event) }
            },
            "the wait bails and the run posts its cancelled terminal"
        )
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.fake.enteredCount == drive.enteredAtPause, "no launch escapes the cancelled wait")
        #expect(drive.recorder.landedIndexes.contains(1))
        #expect(drive.job.failureIndexes == [0])
        #expect(drive.job.translatedCount == drive.enteredAtPause - 1)
        #expect(
            drive.recorder.events.last != nil
                && isCancelledEvent(drive.recorder.events.last ?? .started(total: 0))
        )
    }

    @Test("a credential trip inside the cooldown wait revokes without launching")
    func credentialTripDuringCooldownWait() async {
        let validBox = ValidityBox()
        let drive = await makeCooldownDrive(hookValue: 60, hookFires: 1, validBox: validBox)

        validBox.isValid = false
        drive.sleepGate.releaseSlices(1)
        #expect(
            await pollUntil(timeout: 10) {
                drive.recorder.events.contains { event in isRevokedEvent(event) }
            },
            "the wait bails and the run posts its revoked terminal"
        )
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.fake.enteredCount == drive.enteredAtPause, "no launch escapes the revoked wait")
        #expect(drive.recorder.landedIndexes.contains(1))
        #expect(
            drive.recorder.events.last != nil
                && isRevokedEvent(drive.recorder.events.last ?? .started(total: 0))
        )
    }

    @Test("a credential rotation after the last launch still finishes normally")
    func rotationAfterLastLaunchStillFinishes() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        let validBox = ValidityBox()
        job.credentialStillValid = { _, _ in validBox.isValid }

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 2)))
        let runTask = Task { await job.run() }
        #expect(await pollUntil(timeout: 10) { fake.enteredCount == 2 }, "the prime wave launches both sentences")
        validBox.isValid = false
        releasePermits(gate, 2)
        #expect(await pollUntil(timeout: 10) { job.activity == .idle }, "both sentences land and the run finishes")
        #expect(
            !recorder.events.contains { event in isRevokedEvent(event) },
            "an exhausted cursor never rechecks the credential"
        )
        #expect(finishedMatches(recorder.events.last, sessionID: 42, lang: "en", translated: 2))
        #expect(job.failureIndexes.isEmpty)
        #expect(Set(recorder.landedIndexes) == [0, 1])
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)
    }

    @Test("a closing probe clears the extended deadline so refills launch at once")
    func probeCloseClearsExtendedDeadline() async {
        let drive = await makeAimDRampDrive()
        drive.fake.script(text: "s50", outcome: .throwError(.rateLimited), hookValue: 10, hookFires: 1)
        drive.fake.script(text: "s51", outcome: .throwError(.rateLimited), hookValue: 10, hookFires: 1)
        drive.fake.script(text: "s52", outcome: .throwError(.rateLimited), hookValue: 10, hookFires: 1)
        drive.fake.script(text: "s53", outcome: .throwError(.rateLimited), hookValue: 10, hookFires: 1)
        drive.fake.script(text: "s54", outcome: .throwError(.serverError(500)), hookValue: 60, hookFires: 1)
        drive.fake.script(text: "s55", outcome: .throwError(.serverError(500)), hookValue: 60, hookFires: 1)

        await releaseUntil(drive.gate, maxReleases: 4) { drive.job.runProgress?.isPausedForRateLimit == true }
        #expect(await pollUntil(timeout: 10) { drive.job.runProgress?.isPausedForRateLimit == true }, "the opener pauses new launches")
        await releaseUntil(drive.gate, maxReleases: 4) { drive.job.failureIndexes.count == 4 }
        #expect(
            await pollUntil(timeout: 10) {
                drive.job.failureIndexes.count == 4
                    && drive.sleepGate.parkCount >= 1
                    && drive.fake.enteredCount == 54
            },
            "the wave drains into the cooldown wait"
        )

        drive.clock.advance(by: .seconds(11))
        drive.sleepGate.releaseSlices(3)
        #expect(await pollUntil(timeout: 10) { drive.fake.enteredCount == 56 && drive.fake.currentInFlight == 2 }, "probes launch two-wide")
        let probeWaveEntered = drive.fake.enteredCount
        await releaseUntil(drive.gate, maxReleases: 2) { drive.job.failureIndexes.contains(54) || drive.job.failureIndexes.contains(55) }
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount > probeWaveEntered
                    && drive.job.runProgress?.isPausedForRateLimit == false
            },
            "the closing probe clears the deadline and refills launch"
        )

        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.fake.enteredCount == 70)
        #expect(Set(drive.job.failureIndexes) == [50, 51, 52, 53, 54, 55])
        #expect(Set(drive.recorder.landedIndexes).count == 64)
        #expect(finishedMatches(drive.recorder.events.last, sessionID: 42, lang: "en", translated: 64))
    }
}
