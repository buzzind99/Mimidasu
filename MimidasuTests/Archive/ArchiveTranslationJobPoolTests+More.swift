import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// One pooled two-window run driven past the pre-episode sentence's terminal
/// rate limit: its failure is recorded, the extended cooldown wait is parked,
/// and the run has not finished.
struct TwoStrikeDrive {
    let job: ArchiveTranslationJob
    let fake: PeakTrackingEngine
    let gate: CountingGate
    let recorder: Recorder
    let clock: PoolFakeClock
    let sleepGate: PoolSleepGate
    let runTask: Task<Void, Never>
}

/// One pooled run ramped to its cap and parked with a full window, ready
/// for a scripted episode among the airborne sentences.
struct AimDRampDrive {
    let job: ArchiveTranslationJob
    let fake: PeakTrackingEngine
    let gate: CountingGate
    let recorder: Recorder
    let clock: PoolFakeClock
    let sleepGate: PoolSleepGate
    let runTask: Task<Void, Never>
}

/// The pooled outcome cases: engine-side cancellations and empty results fail
/// only their sentence, a quota outcome stops refills, and only a probe
/// launched after expiry can strike the run down.
extension ArchiveTranslationJobPoolTests {

    /// Drives a two-wide run through a pre-episode sentence whose terminal
    /// rate limit lands after the first cooldown has expired: the failure is
    /// recorded, the window is extended, and the run is still alive.
    private func makeTwoStrikeDrive(
        probeOutcome: PeakScriptedOutcome,
        probeHookValue: TimeInterval?,
        probeHookFires: Int
    ) async -> TwoStrikeDrive {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s0", outcome: .throwError(.rateLimited), hookValue: 60, hookFires: 1)
        fake.script(text: "s1", outcome: .throwError(.rateLimited), hookValue: 60, hookFires: 1)
        fake.script(
            text: "s2", outcome: probeOutcome, hookValue: probeHookValue, hookFires: probeHookFires
        )
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        let clock = PoolFakeClock()
        let sleepGate = PoolSleepGate()
        wireClock(job, clock: clock, sleepGate: sleepGate)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 6)))
        let runTask = Task { await job.run() }
        #expect(await pollUntil(timeout: 10) { fake.enteredCount == 2 }, "the prime wave launches")
        await releaseUntil(gate) { job.runProgress?.isPausedForRateLimit == true }
        #expect(await pollUntil(timeout: 10) { job.runProgress?.isPausedForRateLimit == true }, "the opener opens the cooldown episode")

        clock.advance(by: .seconds(61))
        await releaseUntil(gate) { job.failureIndexes.count == 2 }
        #expect(
            await pollUntil(timeout: 10) {
                job.failureIndexes.count == 2
                    && sleepGate.parkCount >= 1
                    && fake.enteredCount == 2
            },
            "the pre-episode terminal records and extends without striking"
        )
        #expect(job.isBusy, "a pre-episode terminal must not stop the run")
        #expect(
            !recorder.events.contains { event in isFinishedEvent(event) },
            "no terminal posts for the pre-episode failure"
        )
        return TwoStrikeDrive(job: job, fake: fake, gate: gate, recorder: recorder, clock: clock, sleepGate: sleepGate, runTask: runTask)
    }

    @Test("an engine cancellation without a job cancel fails only its sentence")
    func pooledEngineCancellationFailsOnlyItsSentence() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s1", outcome: .throwCancellation)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        releasePermits(gate, 20)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 3)))
        let runTask = Task { await job.run() }
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(job.failureIndexes == [1])
        #expect(Set(recorder.landedIndexes) == [0, 2])
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [1])
        )
    }

    @Test("a foreign engine error fails only its sentence")
    func pooledForeignErrorFailsOnlyItsSentence() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s1", outcome: .throwForeign)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        releasePermits(gate, 20)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 3)))
        let runTask = Task { await job.run() }
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(job.failureIndexes == [1])
        #expect(Set(recorder.landedIndexes) == [0, 2])
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [1])
        )
    }

    @Test("an empty pooled result fails only its sentence")
    func pooledEmptyResultFailsOnlyItsSentence() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s1", outcome: .empty)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        releasePermits(gate, 20)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 3)))
        let runTask = Task { await job.run() }
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(job.failureIndexes == [1])
        #expect(Set(recorder.landedIndexes) == [0, 2])
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [1])
        )
    }

    @Test("a quota outcome stops refills while airborne work still lands")
    func quotaStopsRefillsButLandsAirborne() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s0", outcome: .throwError(.quotaExceeded))
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) { fake.enteredCount == 2 },
            "the prime wave launches"
        )
        await releaseUntil(gate) { job.failureIndexes.contains(0) }
        #expect(
            await pollUntil(timeout: 10) { job.failureIndexes.contains(0) },
            "the quota outcome processes"
        )
        let enteredAtQuota = fake.enteredCount
        #expect(enteredAtQuota <= 3, "at most one refill can precede the quota outcome")

        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.enteredCount == enteredAtQuota, "no launch follows the quota outcome")
        #expect(job.failureIndexes == [0])
        #expect(recorder.landedIndexes.contains(1), "the airborne success still lands")
        #expect(
            recorder.landedIndexes.allSatisfy { index in index <= 2 },
            "indexes past the early refill stay unattempted"
        )
        #expect(
            recorder.events.last != nil
                && isFinishedEvent(recorder.events.last ?? .started(total: 0))
        )
    }

    @Test("a probe launched after expiry that rate-limits stops the run")
    func probeRateLimitStrikesAndStopsRefills() async {
        let drive = await makeTwoStrikeDrive(
            probeOutcome: .throwError(.rateLimited), probeHookValue: 60, probeHookFires: 1
        )

        drive.clock.advance(by: .seconds(61))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount == 3
                    && drive.job.runProgress?.isPausedForRateLimit == false
            },
            "past the extended window a single probe launches"
        )

        drive.gate.release()
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)
        releasePermits(drive.gate, 10)

        #expect(drive.fake.enteredCount == 3, "the strike launches nothing more")
        #expect(drive.recorder.landedIndexes.isEmpty)
        #expect(Set(drive.job.failureIndexes) == [0, 1, 2], "unattempted indexes stay untouched")
        #expect(finishedMatches(drive.recorder.events.last, sessionID: 42, lang: "en", translated: 0))
    }

    @Test("a successful probe closes the episode and refills continue")
    func probeSuccessClosesEpisode() async {
        let drive = await makeTwoStrikeDrive(
            probeOutcome: .success, probeHookValue: nil, probeHookFires: 0
        )

        drive.clock.advance(by: .seconds(61))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) { drive.fake.enteredCount == 3 },
            "past the extended window a probe launches"
        )

        drive.gate.release()
        #expect(
            await pollUntil(timeout: 10) { drive.recorder.landedIndexes.contains(2) },
            "the probe lands and closes the episode"
        )

        releasePermits(drive.gate, 30)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(Set(drive.job.failureIndexes) == [0, 1])
        #expect(Set(drive.recorder.landedIndexes) == [2, 3, 4, 5])
        #expect(drive.fake.enteredCount == 6)
        #expect(finishedMatches(drive.recorder.events.last, sessionID: 42, lang: "en", translated: 4))
    }

    @Test("a probe failing some other way also closes the episode")
    func probeOtherFailureClosesEpisode() async {
        let drive = await makeTwoStrikeDrive(
            probeOutcome: .throwError(.serverError(500)), probeHookValue: nil, probeHookFires: 0
        )

        drive.clock.advance(by: .seconds(61))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) { drive.fake.enteredCount == 3 },
            "past the extended window a probe launches"
        )

        drive.gate.release()
        #expect(
            await pollUntil(timeout: 10) { drive.job.failureIndexes.contains(2) },
            "the probe failure records without striking"
        )

        releasePermits(drive.gate, 30)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(Set(drive.job.failureIndexes) == [0, 1, 2])
        #expect(Set(drive.recorder.landedIndexes) == [3, 4, 5])
        #expect(drive.fake.enteredCount == 6)
        #expect(finishedMatches(drive.recorder.events.last, sessionID: 42, lang: "en", translated: 3))
    }
}

/// The adaptation cases: recorded failures reset the growth streak, an
/// episode halves the window once, host cancellation suppresses outcomes,
/// a second run starts clean, and a mid-run bound change only ever shrinks.
extension ArchiveTranslationJobPoolTests {

    @Test("a recorded failure resets the growth streak without shrinking the window")
    func aimdRampResetsOnFailure() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s12", outcome: .throwError(.serverError(500)))
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 85)))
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
                fake.completionsCount == 25
                    && job.translatedCount == 24
                    && recorder.landedIndexes.count == 24
                    && fake.currentInFlight == 2
                    && fake.peakInFlight == 2
            },
            "one failure inside the first streak earns no widening"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount == 50
                    && job.translatedCount == 49
                    && fake.currentInFlight == 3
                    && fake.peakInFlight == 3
            },
            "twenty-five clean successes after the reset widen by one"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount == 75
                    && job.translatedCount == 74
                    && fake.currentInFlight == 4
                    && fake.peakInFlight == 4
            },
            "the next clean streak reaches the cap"
        )

        releasePermits(gate, 30)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(job.failureIndexes == [12])
        #expect(Set(recorder.landedIndexes).count == 84)
        #expect(fake.enteredCount == 85)
        #expect(fake.peakInFlight == 4)
    }

    @Test("a lost write counts as a failure for the growth streak")
    func lostWriteResetsRamp() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        recorder.unlandedIndexes = [3]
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
                fake.completionsCount == 25
                    && job.translatedCount == 24
                    && recorder.landedIndexes.count == 25
                    && fake.currentInFlight == 2
                    && fake.peakInFlight == 2
            },
            "the lost write reaches the sink but records as a failure, so no widening"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount == 50
                    && job.translatedCount == 49
                    && fake.currentInFlight == 3
                    && fake.peakInFlight == 3
            },
            "twenty-five stored successes after the reset widen by one"
        )

        releasePermits(gate, 30)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(job.failureIndexes == [3])
        #expect(job.translatedCount == 59)
        #expect(recorder.landedIndexes.count == 60, "the sink saw every result")
        #expect(fake.peakInFlight == 3)
    }

    /// Drives a four-wide run through its clean ramp to the cap: the window
    /// starts narrow and widens twice, parking a full wave at the cap.
    func makeAimDRampDrive() async -> AimDRampDrive {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s50", outcome: .throwError(.rateLimited), hookValue: 30, hookFires: 1)
        fake.script(
            text: "s51", outcome: .throwError(.serverError(500)), hookValue: 30, hookFires: 1
        )
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)
        let clock = PoolFakeClock()
        let sleepGate = PoolSleepGate()
        wireClock(job, clock: clock, sleepGate: sleepGate)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 70)))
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
                fake.completionsCount == 25 && recorder.landedIndexes.count == 25
                    && fake.currentInFlight == 3 && fake.peakInFlight == 3
            },
            "the first clean streak widens by one"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount == 50 && recorder.landedIndexes.count == 50
                    && fake.currentInFlight == 4 && fake.peakInFlight == 4
            },
            "the second clean streak reaches the cap"
        )
        return AimDRampDrive(job: job, fake: fake, gate: gate, recorder: recorder, clock: clock, sleepGate: sleepGate, runTask: runTask)
    }

    /// Drives the ramped run through one extended episode: the opener
    /// halves the window once, probes relaunch two-wide after expiry, and
    /// the first probe landing closes the episode.
    private func driveAimDEpisode(_ drive: AimDRampDrive) async {
        await releaseUntil(drive.gate, maxReleases: 2) { drive.job.failureIndexes.count == 2 }
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.completionsCount == 52
                    && drive.job.failureIndexes.count == 2
                    && drive.job.runProgress?.isPausedForRateLimit == true
                    && drive.fake.enteredCount == 54
            },
            "both episode failures process and halve the window once"
        )

        releasePermits(drive.gate, 2)
        #expect(
            await pollUntil(timeout: 10) {
                drive.recorder.landedIndexes.count == 52
                    && drive.sleepGate.parkCount >= 1
                    && drive.fake.enteredCount == 54
            },
            "the rest of the wave lands during the cooldown and the job parks"
        )

        drive.clock.advance(by: .seconds(31))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount == 56 && drive.fake.currentInFlight == 2
            },
            "probes launch two-wide, proving the window halved only once"
        )

        await releaseUntil(drive.gate, maxReleases: 2) {
            drive.recorder.landedIndexes.contains(54) || drive.recorder.landedIndexes.contains(55)
        }
        #expect(
            await pollUntil(timeout: 10) {
                drive.recorder.landedIndexes.contains(54) || drive.recorder.landedIndexes.contains(55)
            },
            "the first probe lands and closes the episode"
        )
    }

    @Test("an episode halves the window once, however often it is extended")
    func aimdHalvesOncePerEpisode() async {
        let drive = await makeAimDRampDrive()
        await driveAimDEpisode(drive)

        releasePermits(drive.gate, 40)
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)

        #expect(drive.fake.enteredCount == 70)
        #expect(drive.fake.peakInFlight == 4, "the lifetime peak still names the ramp, not the halved wave")
        #expect(Set(drive.job.failureIndexes) == [50, 51])
        #expect(Set(drive.recorder.landedIndexes).count == 68)
        #expect(
            drive.recorder.events.last != nil
                && isFinishedEvent(drive.recorder.events.last ?? .started(total: 0))
        )
    }

    @Test("cancelling the host task suppresses the cancelled outcomes entirely")
    func hostTaskCancelSuppressesOutcomes() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 8)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2
            },
            "the prime wave parks in the engine"
        )

        runTask.cancel()
        #expect(
            await pollUntil(timeout: 10) {
                recorder.events.contains { event in isCancelledEvent(event) }
            },
            "the cancelled host task ends the run as cancelled"
        )
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.enteredCount == 2)
        #expect(recorder.landedIndexes.isEmpty)
        #expect(job.failureIndexes.isEmpty, "suppressed outcomes record no failure")
        #expect(
            recorder.events.filter { event in isProgressEvent(event) }.isEmpty,
            "suppressed outcomes publish no progress"
        )
        #expect(recorder.events.last == .cancelled(translated: 0))
        #expect(job.activity == .idle)
    }

    @Test("a second run on the same job starts with a clean window and no cooldown")
    func secondRunResetsPoolState() async {
        let gate1 = CountingGate()
        let fake1 = PeakTrackingEngine(gate: gate1)
        fake1.script(text: "s0", outcome: .throwError(.quotaExceeded))
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake1, recorder: recorder, bound: 2)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
        let runTask1 = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) { fake1.enteredCount == 2 },
            "the first run primes its wave"
        )
        releasePermits(gate1, 2)
        await unblockAndFinish(job: job, gate: gate1, runTask: runTask1)
        #expect(job.failureIndexes == [0])
        let landedBefore = recorder.landedIndexes.count

        // The second run rides the real clock and sleep: nothing about it is
        // parked, so a clean reset shows up as an unobstructed refill.
        let gate2 = CountingGate()
        let fake2 = PeakTrackingEngine(gate: gate2)
        job.resolveEngine = { _, _ in
            .ready(engine: fake2, kind: .openai, capturedCredential: "cred")
        }
        releasePermits(gate2, 20)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
        let runTask2 = Task { await job.run() }
        #expect(await pollUntil(timeout: 10) { fake2.enteredCount == 5 }, "the second run refills immediately, with no inherited freeze")
        await unblockAndFinish(job: job, gate: gate2, runTask: runTask2)

        #expect(job.failureIndexes.isEmpty, "the first run's failures do not leak")
        #expect(
            Set(recorder.landedIndexes.dropFirst(landedBefore)) == Set(0 ..< 5),
            "the second run lands its whole request"
        )
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 5, failedIndexes: [])
        )
    }

    @Test("lowering the bound mid-run stops launches and finishes the wave")
    func midRunBoundDecreaseStopsRefills() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 4)
        let boundBox = Mutex(4)
        job.concurrencyBound = { boundBox.withLock { current in current } }

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 8)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2 && fake.peakInFlight == 2
            },
            "the prime wave parks in the engine"
        )

        boundBox.withLock { current in current = 1 }
        releasePermits(gate, 20)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.enteredCount == 2, "no sentence launches at the lowered bound")
        #expect(Set(recorder.landedIndexes) == [0, 1])
        #expect(job.failureIndexes.isEmpty, "unlaunched indexes are neither landed nor failed")
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [])
        )
    }

    @Test("lowering the bound during a cooldown wait stops the wait promptly")
    func boundDropDuringCooldownWaitBailsPromptly() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s0", outcome: .throwError(.rateLimited), hookValue: 60, hookFires: 1)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        let boundBox = Mutex(2)
        job.concurrencyBound = { boundBox.withLock { current in current } }
        let clock = PoolFakeClock()
        let sleepGate = PoolSleepGate()
        wireClock(job, clock: clock, sleepGate: sleepGate)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 4)))
        let runTask = Task { await job.run() }
        #expect(await pollUntil(timeout: 10) { fake.enteredCount == 2 }, "the prime wave launches")
        await releaseUntil(gate) { job.runProgress?.isPausedForRateLimit == true }
        #expect(await pollUntil(timeout: 10) { job.runProgress?.isPausedForRateLimit == true }, "the opener pauses new launches")
        let (landedAtPause, enteredAtPause) = (recorder.landedIndexes.count, fake.enteredCount)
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

        let flippedAt = clock.now()
        boundBox.withLock { current in current = 1 }
        sleepGate.releaseSlices(1)
        #expect(await pollUntil(timeout: 10) { job.activity == .idle }, "the dropped bound bails out of the wait")
        #expect(clock.now() < flippedAt.advanced(by: .seconds(60)), "the run finished before the cooldown expired")
        await unblockAndFinish(job: job, gate: gate, clock: clock, sleepGate: sleepGate, runTask: runTask)

        #expect(fake.enteredCount == enteredAtPause, "no launch follows the bound drop")
        #expect(job.failureIndexes == [0])
        #expect(recorder.landedIndexes.contains(1))
        #expect(finishedMatches(recorder.events.last, sessionID: 42, lang: "en", translated: recorder.landedIndexes.count))
    }

    @Test("raising the bound mid-run waits for the next run")
    func midRunBoundIncreaseIgnoredThisRun() async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: 2)
        let boundBox = Mutex(2)
        job.concurrencyBound = { boundBox.withLock { current in current } }

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 8)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2
            },
            "the prime wave parks in the engine"
        )

        boundBox.withLock { current in current = 4 }
        releasePermits(gate, 20)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.peakInFlight == 2, "the raise never widens this run")
        #expect(fake.enteredCount == 8)
        #expect(Set(recorder.landedIndexes) == Set(0 ..< 8))
        #expect(job.failureIndexes.isEmpty)
    }
}
