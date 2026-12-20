import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Which probe outcome a two-strike row scripts.
enum PoolProbeOutcome {
    case strike
    case success
    case otherFailure
}

/// Which failure source a ramp-reset row injects into the streak.
enum PoolRampResetSource {
    case engineFailure
    case lostWrite
    case emptyResult
    case cancelledResult
}

/// The expected geometry of one ramp-reset row.
struct PoolRampResetSpec {
    let sentenceCount: Int
    let landedAtFirstCheckpoint: Int
    let firstMessage: String
    let secondMessage: String
    let reachesCap: Bool
    let failureIndex: Int
    let landedFinalCount: Int
    let finalPeak: Int
}

/// Which way a mid-run bound change goes.
enum PoolBoundDirection {
    case decrease
    case increase
}

/// One pooled cooldown run driven to the drained-wait point: the prime wave
/// launched, the rate-limited opener processed, the other airborne sentence
/// landed during the cooldown, and the wait parked at zero in flight.
struct CooldownDrive {
    let job: ArchiveTranslationJob
    let fake: PeakTrackingEngine
    let gate: CountingGate
    let recorder: Recorder
    let clock: PoolFakeClock
    let sleepGate: PoolSleepGate
    let runTask: Task<Void, Never>
    let enteredAtPause: Int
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

    /// The one script-parameterized drive builder: scripts the given
    /// sentences, launches the prime wave, and drains it into the cooldown
    /// wait in the style the caller picks — the airborne sibling lands
    /// during the freeze, both noticing sentences fail and park the job, or
    /// a pre-episode terminal extends the window without striking.
    func makePoolDrive(
        scripts: [PoolDriveScript], sentenceCount: Int, bound: Int, drain: PoolCooldownDrain,
        validBox: ValidityBox? = nil, boundProvider: (@Sendable () -> Int)? = nil
    ) async -> CooldownDrive {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        for entry in scripts {
            fake.script(text: entry.text, outcome: entry.outcome, hookValue: entry.hookValue, hookFires: entry.hookFires)
        }
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: bound)
        if let boundProvider {
            job.concurrencyBound = boundProvider
        }
        if let validBox { job.credentialStillValid = { _, _ in validBox.isValid } }
        let clock = PoolFakeClock()
        let sleepGate = PoolSleepGate()
        wireClock(job, clock: clock, sleepGate: sleepGate)

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: sentenceCount)))
        let runTask = Task { await job.run() }
        // The drain fills in `enteredAtPause`; the placeholder is replaced below.
        let partialDrive = CooldownDrive(
            job: job, fake: fake, gate: gate, recorder: recorder, clock: clock, sleepGate: sleepGate,
            runTask: runTask, enteredAtPause: 0
        )
        let enteredAtPause: Int = switch drain {
        case .airborneLands:
            await drainAirborneLands(partialDrive)
        case .bothNoticesPark:
            await drainBothNoticesPark(partialDrive)
        case .twoStrikeExtends:
            await drainTwoStrikeExtends(partialDrive)
        }
        return CooldownDrive(
            job: job, fake: fake, gate: gate, recorder: recorder, clock: clock, sleepGate: sleepGate,
            runTask: runTask, enteredAtPause: enteredAtPause
        )
    }

    private func drainAirborneLands(_ drive: CooldownDrive) async -> Int {
        #expect(await pollUntil(timeout: 10) { drive.fake.enteredCount == 2 }, "the prime wave launches")
        await releaseUntil(drive.gate) { drive.job.runProgress?.isPausedForRateLimit == true }
        #expect(await pollUntil(timeout: 10) { drive.job.runProgress?.isPausedForRateLimit == true }, "the opener pauses new launches")
        let landedAtPause = drive.recorder.landedIndexes.count
        let enteredAtPause = drive.fake.enteredCount
        await releaseUntil(drive.gate) { drive.recorder.landedIndexes.count > landedAtPause }
        #expect(
            await pollUntil(timeout: 10) {
                drive.recorder.landedIndexes.count > landedAtPause
                    && drive.job.runProgress?.isPausedForRateLimit == true
                    && drive.fake.enteredCount == enteredAtPause
            },
            "the airborne sentence lands during the cooldown without a refill"
        )
        #expect(await pollUntil(timeout: 10) { drive.sleepGate.parkCount >= 1 }, "the drained job parks in the cooldown wait")
        return enteredAtPause
    }

    private func drainBothNoticesPark(_ drive: CooldownDrive) async -> Int {
        #expect(
            await pollUntil(timeout: 10) { drive.fake.enteredCount == 2 },
            "both noticing sentences launch together"
        )
        releasePermits(drive.gate, 2)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.completionsCount == 2
                    && drive.job.failureIndexes.count == 2
                    && drive.sleepGate.parkCount >= 1
                    && drive.fake.enteredCount == 2
            },
            "both failures process and the drained job parks"
        )
        return drive.fake.enteredCount
    }

    private func drainTwoStrikeExtends(_ drive: CooldownDrive) async -> Int {
        #expect(await pollUntil(timeout: 10) { drive.fake.enteredCount == 2 }, "the prime wave launches")
        await releaseUntil(drive.gate) { drive.job.runProgress?.isPausedForRateLimit == true }
        #expect(
            await pollUntil(timeout: 10) { drive.job.runProgress?.isPausedForRateLimit == true },
            "the opener opens the cooldown episode"
        )

        drive.clock.advance(by: .seconds(61))
        await releaseUntil(drive.gate) { drive.job.failureIndexes.count == 2 }
        #expect(
            await pollUntil(timeout: 10) {
                drive.job.failureIndexes.count == 2
                    && drive.sleepGate.parkCount >= 1
                    && drive.fake.enteredCount == 2
            },
            "the pre-episode terminal records and extends without striking"
        )
        #expect(drive.job.isBusy, "a pre-episode terminal must not stop the run")
        #expect(
            !drive.recorder.events.contains { event in matchesEvent(event, .finished) },
            "no terminal posts for the pre-episode failure"
        )
        return drive.fake.enteredCount
    }

    @Test("a pooled engine-side failure fails only its sentence", arguments: [
        PeakScriptedOutcome.throwCancellation,
        .throwForeign,
        .empty
    ])
    func pooledEngineCancellationFailsOnlyItsSentence(outcome: PeakScriptedOutcome) async {
        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        fake.script(text: "s1", outcome: outcome)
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
                && matchesEvent(recorder.events.last ?? .started(total: 0), .finished)
        )
    }

    @Test("only a probe that rate-limits strikes the run down; any other probe closes the episode", arguments: [
        PoolProbeOutcome.strike,
        .success,
        .otherFailure
    ])
    func probeRateLimitStrikesAndStopsRefills(probeOutcomeKind: PoolProbeOutcome) async {
        var probeOutcome = PeakScriptedOutcome.success
        var probeHookValue: TimeInterval?
        var probeHookFires = 0
        switch probeOutcomeKind {
        case .strike:
            probeOutcome = .throwError(.rateLimited)
            probeHookValue = 60
            probeHookFires = 1
        case .success:
            probeOutcome = .success
        case .otherFailure:
            probeOutcome = .throwError(.serverError(500))
        }

        let drive = await makePoolDrive(
            scripts: [
                PoolDriveScript(text: "s0", outcome: .throwError(.rateLimited), hookValue: 60, hookFires: 1),
                PoolDriveScript(text: "s1", outcome: .throwError(.rateLimited), hookValue: 60, hookFires: 1),
                PoolDriveScript(text: "s2", outcome: probeOutcome, hookValue: probeHookValue, hookFires: probeHookFires)
            ],
            sentenceCount: 6, bound: 2, drain: .twoStrikeExtends
        )

        drive.gate.discardBankedPermits()
        drive.clock.advance(by: .seconds(61))
        drive.sleepGate.releaseSlices(3)
        if probeOutcomeKind == .strike {
            #expect(
                await pollUntil(timeout: 10) {
                    drive.fake.enteredCount == 3
                        && drive.job.runProgress?.isPausedForRateLimit == false
                },
                "past the extended window a single probe launches"
            )
        } else {
            #expect(
                await pollUntil(timeout: 10) { drive.fake.enteredCount == 3 },
                "past the extended window a probe launches"
            )
        }

        switch probeOutcomeKind {
        case .strike:
            await probeStrikeTail(drive)
        case .success:
            await probeSuccessTail(drive)
        case .otherFailure:
            await probeOtherFailureTail(drive)
        }
    }

    private func probeStrikeTail(_ drive: CooldownDrive) async {
        drive.gate.release()
        await unblockAndFinish(job: drive.job, gate: drive.gate, clock: drive.clock, sleepGate: drive.sleepGate, runTask: drive.runTask)
        releasePermits(drive.gate, 10)

        #expect(drive.fake.enteredCount == 3, "the strike launches nothing more")
        #expect(drive.recorder.landedIndexes.isEmpty)
        #expect(Set(drive.job.failureIndexes) == [0, 1, 2], "unattempted indexes stay untouched")
        #expect(finishedMatches(drive.recorder.events.last, sessionID: 42, lang: "en", translated: 0))
    }

    private func probeSuccessTail(_ drive: CooldownDrive) async {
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

    private func probeOtherFailureTail(_ drive: CooldownDrive) async {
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

    @Test("a recorded failure resets the growth streak without shrinking the window, whatever feeds it", arguments: [
        PoolRampResetSource.engineFailure,
        .lostWrite,
        .emptyResult,
        .cancelledResult
    ])
    func aimdRampResetsOnFailure(source: PoolRampResetSource) async {
        var failureIndex = 12
        var sentenceCount = 85
        var landedAtFirstCheckpoint = 24
        var landedFinalCount = 84
        var finalPeak = 4
        var reachesCap = true
        var firstCheckpointMessage = "one failure inside the first streak earns no widening"
        var secondCheckpointMessage = "twenty-five clean successes after the reset widen by one"

        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        switch source {
        case .engineFailure:
            fake.script(text: "s12", outcome: .throwError(.serverError(500)))
        case .emptyResult:
            fake.script(text: "s12", outcome: .empty)
        case .cancelledResult:
            fake.script(text: "s12", outcome: .throwCancellation)
        case .lostWrite:
            failureIndex = 3
            sentenceCount = 60
            landedAtFirstCheckpoint = 25
            landedFinalCount = 60
            finalPeak = 3
            reachesCap = false
            recorder.unlandedIndexes = [3]
            firstCheckpointMessage = "the lost write reaches the sink but records as a failure, so no widening"
            secondCheckpointMessage = "twenty-five stored successes after the reset widen by one"
        }
        wireJob(job, engine: fake, recorder: recorder, bound: 4)

        let spec = PoolRampResetSpec(
            sentenceCount: sentenceCount, landedAtFirstCheckpoint: landedAtFirstCheckpoint,
            firstMessage: firstCheckpointMessage, secondMessage: secondCheckpointMessage, reachesCap: reachesCap,
            failureIndex: failureIndex, landedFinalCount: landedFinalCount, finalPeak: finalPeak
        )
        await driveRampResetStreak(gate: gate, fake: fake, job: job, recorder: recorder, spec: spec)
    }

    private func driveRampResetStreak(
        gate: CountingGate, fake: PeakTrackingEngine, job: ArchiveTranslationJob, recorder: Recorder, spec: PoolRampResetSpec
    ) async {
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: spec.sentenceCount)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2 && fake.peakInFlight == 2
            },
            "the cold window starts narrow"
        )

        // Drive the failure's own completion sequentially instead of banking
        // 25 permits and assuming the failure sentence is among the first 25
        // completions: gate resume order is not launch order, so its first
        // segment can be starved behind later refills. The top-up then
        // releases only the permits still needed to reach 25 completions,
        // keeping the window capped at 2 for the checkpoint.
        await releaseUntil(gate, maxReleases: 30, pollTimeout: 0.1) {
            job.failureIndexes.contains(spec.failureIndex)
        }
        let completionsAtFailure = fake.completionsCount
        if completionsAtFailure < 25 {
            releasePermits(gate, 25 - completionsAtFailure)
        }
        // The sequential drive above can release a permit past the failure
        // landing under load, so raw counts overshoot 25; the exact
        // accounting survives as invariants over whatever count landed:
        // exactly one failure, every other completion translated, and the
        // landed count offset by the scenario's lost-write case.
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount >= 25
                    && job.translatedCount == fake.completionsCount - 1
                    && recorder.landedIndexes.count == fake.completionsCount + (spec.landedAtFirstCheckpoint - 25)
                    && job.failureIndexes == [spec.failureIndex]
                    && fake.currentInFlight == 2
                    && fake.peakInFlight == 2
            },
            "\(spec.firstMessage)"
        )

        releasePermits(gate, 25)
        #expect(
            await pollUntil(timeout: 10) {
                fake.completionsCount >= 50
                    && job.translatedCount == fake.completionsCount - 1
                    && job.failureIndexes == [spec.failureIndex]
                    && fake.currentInFlight == 3
                    && fake.peakInFlight == 3
            },
            "\(spec.secondMessage)"
        )

        if spec.reachesCap {
            releasePermits(gate, 25)
            #expect(
                await pollUntil(timeout: 10) {
                    fake.completionsCount >= 75
                        && job.translatedCount == fake.completionsCount - 1
                        && fake.currentInFlight == 4
                        && fake.peakInFlight == 4
                },
                "the next clean streak reaches the cap"
            )
        }

        releasePermits(gate, 30)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(job.failureIndexes == [spec.failureIndex])
        #expect(job.translatedCount == spec.sentenceCount - 1)
        #expect(Set(recorder.landedIndexes).count == spec.landedFinalCount)
        #expect(fake.enteredCount == spec.sentenceCount)
        #expect(fake.peakInFlight == spec.finalPeak)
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
    func driveAimDEpisode(_ drive: AimDRampDrive) async {
        // The two-release bound is load-bearing: it caps the permits this
        // drive can bank, so the four-wide wave launches exactly (entered
        // 54) and only the two scripted failures complete (52).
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

        let enteredBeforeProbes = drive.fake.enteredCount
        drive.gate.discardBankedPermits()
        drive.clock.advance(by: .seconds(31))
        drive.sleepGate.releaseSlices(3)
        #expect(
            await pollUntil(timeout: 10) {
                drive.fake.enteredCount == enteredBeforeProbes + 2 && drive.fake.currentInFlight == 2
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
                recorder.events.contains { event in matchesEvent(event, .cancelled) }
            },
            "the cancelled host task ends the run as cancelled"
        )
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        #expect(fake.enteredCount == 2)
        #expect(recorder.landedIndexes.isEmpty)
        #expect(job.failureIndexes.isEmpty, "suppressed outcomes record no failure")
        #expect(
            recorder.events.filter { event in matchesEvent(event, .progress) }.isEmpty,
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

    @Test("a mid-run bound change only ever shrinks this run, whatever its direction", arguments: [
        PoolBoundDirection.decrease,
        .increase
    ])
    func midRunBoundDecreaseStopsRefills(direction: PoolBoundDirection) async {
        var initialBound = 4
        var flippedBound = 1
        switch direction {
        case .decrease:
            initialBound = 4
            flippedBound = 1
        case .increase:
            initialBound = 2
            flippedBound = 4
        }

        let gate = CountingGate()
        let fake = PeakTrackingEngine(gate: gate)
        let job = ArchiveTranslationJob()
        let recorder = Recorder()
        wireJob(job, engine: fake, recorder: recorder, bound: initialBound)
        let boundBox = Mutex(initialBound)
        job.concurrencyBound = { boundBox.withLock { current in current } }

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 8)))
        let runTask = Task { await job.run() }
        #expect(
            await pollUntil(timeout: 10) {
                fake.enteredCount == 2 && fake.currentInFlight == 2
            },
            "the prime wave parks in the engine"
        )

        boundBox.withLock { current in current = flippedBound }
        releasePermits(gate, 20)
        await unblockAndFinish(job: job, gate: gate, runTask: runTask)

        switch direction {
        case .decrease:
            #expect(fake.enteredCount == 2, "no sentence launches at the lowered bound")
            #expect(Set(recorder.landedIndexes) == [0, 1])
            #expect(job.failureIndexes.isEmpty, "unlaunched indexes are neither landed nor failed")
            #expect(
                recorder.events.last
                    == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [])
            )
        case .increase:
            #expect(fake.peakInFlight == 2, "the raise never widens this run")
            #expect(fake.enteredCount == 8)
            #expect(Set(recorder.landedIndexes) == Set(0 ..< 8))
            #expect(job.failureIndexes.isEmpty)
        }
    }
}
