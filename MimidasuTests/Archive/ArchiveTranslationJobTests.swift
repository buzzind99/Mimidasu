import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests the bulk archive-translation job: scope computation, ordered
/// one-sentence-at-a-time landing, progress and finish events, failure
/// accounting, the cooperative cancel (partial results stay, a fill-missing
/// re-run resumes), the one-job-at-a-time claim, and the engine-resolution
/// outcomes. The engine resolver, landing sink, and event hook are injected,
/// so the suite drives the job against a scripted engine double and
/// deterministic gates.
@MainActor
@Suite("ArchiveTranslationJob", Tier2Trait())
struct ArchiveTranslationJobTests {

    // MARK: - Fixtures

    private let language = "en"

    private func makeJob() -> ArchiveTranslationJob {
        ArchiveTranslationJob()
    }

    // MARK: - Scope computation

    @Test("the missing scope picks the indexes without a translation, in sentence order")
    func missingScopeIndexes() {
        let request = ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5, translated: [1, 3])

        let indexes = ArchiveTranslationJob.indexes(for: request)

        #expect(indexes == [0, 2, 4])
    }

    @Test("the all scope returns every index in sentence order")
    func allScopeIndexes() {
        let request = ArchiveTranslationJobFixtures.makeRequest(scope: .all)

        let indexes = ArchiveTranslationJob.indexes(for: request)

        #expect(indexes == [0, 1, 2])
    }

    @Test("the failedOnly scope keeps exactly the given indexes in sentence order")
    func failedOnlyScopeIndexes() {
        let request = ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5, scope: .failedOnly([3, 0, 99]))

        let indexes = ArchiveTranslationJob.indexes(for: request)

        #expect(indexes == [0, 3])
    }

    // MARK: - Ordered landing & progress

    @Test("a run lands one result per sentence in index order and publishes progress 1..N")
    func landsInIndexOrderAndPublishesProgress() async {
        let job = makeJob()
        let scriptedEngine = ScriptedEngine()
        job.resolveEngine = { engine, target in
            #expect(engine == .google)
            #expect(target.code == "en")
            return .ready(engine: scriptedEngine, kind: .google, capturedCredential: nil)
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding
        let request = ArchiveTranslationJobFixtures.makeRequest()

        #expect(job.claim(request))
        await job.run()

        #expect(scriptedEngine.recordedBatches == [["s0"], ["s1"], ["s2"]], "one sentence per engine call")
        #expect(recorder.landedSessionIDs == [42, 42, 42], "the sink receives the request's session id")
        #expect(recorder.landedIndexes == [0, 1, 2])
        #expect(recorder.landed == [
            SentenceTranslation(lang: language, text: "T:s0", engine: .google),
            SentenceTranslation(lang: language, text: "T:s1", engine: .google),
            SentenceTranslation(lang: language, text: "T:s2", engine: .google)
        ])
        #expect(recorder.events == [
            .started(total: 3),
            .progress(processed: 1, total: 3),
            .progress(processed: 2, total: 3),
            .progress(processed: 3, total: 3),
            .finished(sessionID: 42, lang: "en", translated: 3, failedIndexes: [])
        ])
        #expect(job.lastRun?.kind == .google)
        #expect(job.lastRun?.request == request)
        #expect(job.activity == .idle, "the request moves into `lastRun` once the run ends")
        #expect(!job.activity.isRunning)
    }

    // MARK: - Failures

    @Test("failures are skipped, reported in index order, and later sentences still run")
    func failuresAreSkippedAndReportedInOrder() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        engine.fail(on: ["s1", "s2"])
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .deepl, capturedCredential: nil) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding
        let request = ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 4, scope: .all)

        #expect(job.claim(request))
        await job.run()

        #expect(
            engine.recordedBatches == [["s0"], ["s1"], ["s2"], ["s3"]],
            "the loop never stops for a failure"
        )
        #expect(recorder.landedIndexes == [0, 3])
        #expect(job.translatedCount == 2)
        #expect(job.failureIndexes == [1, 2])
        #expect(job.lastRun?.processed == 4, "the progress count includes the failures")
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [1, 2])
        )
        #expect(job.activity == .idle)
    }

    @Test("a landing sink reporting a lost write counts the sentence as failed")
    func lostWriteCountsAsFailure() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        recorder.unlandedIndexes = [1]
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        await job.run()

        #expect(recorder.landedIndexes == [0, 1, 2], "the sink still sees every result")
        #expect(job.translatedCount == 2, "the lost write is not counted as a success")
        #expect(job.failureIndexes == [1], "the lost write becomes a retryable failure")
        #expect(job.lastRun?.processed == 3)
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [1])
        )
    }

    @Test("an engine-reported CancellationError fails that sentence and the walk continues")
    func engineCancellationFailsOnlyItsSentence() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        engine.cancel(on: ["s1"])
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(scope: .all)))
        await job.run()

        #expect(
            engine.recordedBatches == [["s0"], ["s1"], ["s2"]],
            "the walk continues past the engine-reported cancellation"
        )
        #expect(recorder.landedIndexes == [0, 2])
        #expect(job.failureIndexes == [1])
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 2, failedIndexes: [1])
        )
    }

    // MARK: - Cancel

    @Test("a cancel from inside the landing hook stops before the next sentence")
    func cancelFromLandingHookStopsBeforeTheNextSentence() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        recorder.cancelAfterLandings = 2
        recorder.cancel = { [weak job] in job?.cancel() }
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding
        let request = ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)

        #expect(job.claim(request))
        await job.run()

        #expect(recorder.landedIndexes == [0, 1], "the partial results stay landed")
        #expect(recorder.landed == [
            SentenceTranslation(lang: language, text: "T:s0", engine: .google),
            SentenceTranslation(lang: language, text: "T:s1", engine: .google)
        ])
        #expect(engine.recordedBatches == [["s0"], ["s1"]], "no sentence starts after the cancel")
        #expect(recorder.events == [
            .started(total: 5),
            .progress(processed: 1, total: 5),
            .progress(processed: 2, total: 5),
            .cancelled(translated: 2)
        ])
        #expect(job.activity == .idle)
        #expect(!job.activity.isRunning)
        #expect(job.lastRun?.processed == 2, "the cancel keeps the last published count")
    }

    @Test("a cancel between claim and run starts no resolution")
    func cancelBeforeRunStartsNoResolution() async {
        let job = makeJob()
        var resolutionCalls = 0
        job.resolveEngine = { _, _ in
            resolutionCalls += 1
            return .unavailable(reason: "a cancelled run must not resolve")
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        job.cancel()
        await job.run()

        #expect(resolutionCalls == 0, "a pre-run cancel starts no engine resolution")
        #expect(recorder.events.isEmpty, "the cancelled run reports nothing")
        #expect(job.activity == .idle)
    }

    @Test("cancelling while the resolution is parked ends the run without an event")
    func cancelDuringResolutionEndsWithoutEvent() async {
        let job = makeJob()
        let entered = Mutex(false)
        job.resolveEngine = { _, _ in
            entered.withLock { flag in flag = true }
            // Cancellation-aware: the job's own resolution task cancel is
            // what ends this wait promptly, not a gate opening.
            try? await Task.sleep(for: .seconds(5))
            return .unavailable(reason: "resolution cancelled")
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        let run = Task { await job.run() }
        #expect(
            await pollUntil { entered.withLock { flag in flag } },
            "the resolution starts"
        )

        let start = ContinuousClock.now
        job.cancel()
        await run.value

        #expect(
            ContinuousClock.now - start < .seconds(2),
            "the cancel must end the parked resolution instead of waiting out the sleep"
        )
        #expect(recorder.events.isEmpty, "a cancelled resolution reports nothing")
        #expect(job.activity == .idle)
    }

    @Test("a real cancel surfacing as a CancellationError stops the walk")
    func realCancelThroughCancellationErrorStopsWalk() async {
        let job = makeJob()
        let gate = AsyncGate()
        let engine = ScriptedEngine(gate: gate)
        engine.cancel(on: ["s0"])
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        let run = Task { await job.run() }
        #expect(
            await pollUntil(timeout: resultTimeout) { gate.enteredCount == 1 },
            "the first sentence parks in the engine"
        )
        job.cancel()
        gate.open()
        await run.value

        #expect(recorder.events.last == .cancelled(translated: 0))
        #expect(engine.recordedBatches == [["s0"]], "no sentence starts after the cancel")
        #expect(job.failureIndexes.isEmpty, "a real cancel is not a failure")
    }

    @Test("a missing-scope rerun after a cancel resumes with only the remaining indexes")
    func missingRerunAfterCancelResumesWithRemainingIndexes() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        recorder.cancelAfterLandings = 2
        recorder.cancel = { [weak job] in job?.cancel() }
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
        await job.run()
        #expect(recorder.landedIndexes == [0, 1])

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5, translated: Set(recorder.landedIndexes))))
        await job.run()

        #expect(recorder.landedIndexes == [0, 1, 2, 3, 4])
        #expect(
            engine.recordedBatches == [["s0"], ["s1"], ["s2"], ["s3"], ["s4"]],
            "only the sentences still missing ran"
        )
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 3, failedIndexes: [])
        )
    }

    @Test("an all-scope rerun after a cancel re-translates from the first sentence")
    func allScopeRerunAfterCancelStartsOver() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .appleFast, capturedCredential: nil) }
        let recorder = Recorder()
        recorder.cancelAfterLandings = 2
        recorder.cancel = { [weak job] in job?.cancel() }
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 5)))
        await job.run()
        #expect(recorder.landedIndexes == [0, 1])

        #expect(
            job.claim(
                ArchiveTranslationJobFixtures.makeRequest(
                    sentenceCount: 5, translated: Set(recorder.landedIndexes), scope: .all
                )
            )
        )
        await job.run()

        #expect(recorder.landedIndexes == [0, 1, 0, 1, 2, 3, 4])
        #expect(engine.recordedBatches == [
            ["s0"], ["s1"], ["s0"], ["s1"], ["s2"], ["s3"], ["s4"]
        ], "the full pass restarts from the first sentence")
    }

    @Test("a failedOnly rerun processes exactly the failed indexes in index order")
    func failedOnlyRerunProcessesTheFailuresInOrder() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        engine.fail(on: ["s1", "s2"])
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .openrouter, capturedCredential: nil) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 4, scope: .all)))
        await job.run()
        #expect(job.failureIndexes == [1, 2])

        engine.clearFailures()
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 4, scope: .failedOnly(Set(job.failureIndexes)))))
        await job.run()

        #expect(recorder.landedIndexes == [0, 3, 1, 2], "the retry lands the failed set after the first pass")
        #expect(engine.recordedBatches == [
            ["s0"], ["s1"], ["s2"], ["s3"], ["s1"], ["s2"]
        ])
        #expect(job.failureIndexes.isEmpty)
    }
}

/// The claim-lifecycle and engine-resolution cases of the suite, split from
/// the main declaration at the type-body-length gate.
extension ArchiveTranslationJobTests {

    // MARK: - Claim lifecycle

    @Test("a run without the prepare claim is refused with no events")
    func unpreparedRunIsRefused() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        await job.run()

        #expect(recorder.events.isEmpty)
        #expect(recorder.landedIndexes.isEmpty)
        #expect(engine.recordedBatches.isEmpty)
        #expect(job.activity == .idle)
    }

    @Test("a second prepare is refused while a run is airborne")
    func secondPrepareWhileAirborneIsRefused() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        let gate = AsyncGate()
        job.resolveEngine = { _, _ in
            await gate.wait()
            return .ready(engine: engine, kind: .google, capturedCredential: nil)
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        let request = ArchiveTranslationJobFixtures.makeRequest()
        #expect(job.claim(request))
        let run = Task { await job.run() }
        #expect(
            await pollUntil(timeout: resultTimeout) { gate.enteredCount == 1 },
            "the run parks in engine resolution"
        )
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()) == false, "the airborne run holds the claim")

        gate.open()
        await run.value
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()), "the finished run frees the slot")
    }

    // MARK: - Engine resolution outcomes

    @Test("a cancelled resolution stays silent")
    func cancelledResolutionStaysSilent() async {
        let job = makeJob()
        job.resolveEngine = { _, _ in .cancelled }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        await job.run()

        #expect(recorder.events.isEmpty)
        #expect(recorder.landedIndexes.isEmpty)
        #expect(job.activity == .idle)
        #expect(!job.activity.isRunning)
    }
}

/// The credential-walk scenarios parameterized below: a rotation or
/// deletion mid-walk, an unchanged credential, an on-device run that never
/// captures, a resolution-carried credential with no capture closure, and
/// an unreadable captured credential.
enum CredentialWalkScenario: String, CaseIterable, Sendable {
    case midWalkRotation
    case unchangedCompletes
    case appleNeverCaptures
    case midWalkDeletion
    case resolutionOnlyNoCapture
    case unreadableNil
}

/// The mutable credential-walk state the scenario closures consult and
/// flip: the mid-walk rotation latch and deletion key, the
/// resolution-only key, the deletion comparison log, and the on-device
/// capture count.
final class CredentialWalkState: Sendable {
    let rotated = Mutex(false)
    let currentKey = Mutex<String?>("key-one")
    let resolutionKey = Mutex("key-two")
    let comparedCaptures = Mutex<[String?]>([])
    let captures = Mutex(0)
}

/// The credential-revocation cases: the walk re-reads the external
/// credential per sentence by equality against the captured one, so a
/// rotation or deletion stops the run with landed work kept — and posts
/// exactly the revoked terminal, never a finish alongside it.
extension ArchiveTranslationJobTests {

    @Test("credential walks revoke, complete, or skip capture per scenario", arguments: CredentialWalkScenario.allCases)
    func credentialWalk(scenario: CredentialWalkScenario) async {
        let job = makeJob()
        let engine = ScriptedEngine()
        let recorder = Recorder()
        let state = CredentialWalkState()
        installCredentialResolution(scenario: scenario, job: job, engine: engine, state: state)
        installCredentialValidation(scenario: scenario, job: job, recorder: recorder, state: state)
        job.onEvent = recorder.recordEvent

        if scenario == .appleNeverCaptures {
            #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(engine: .appleFast)))
        } else {
            #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        }
        await job.run()

        assertCredentialWalk(scenario: scenario, job: job, engine: engine, recorder: recorder, state: state)
    }

    private func installCredentialResolution(
        scenario: CredentialWalkScenario, job: ArchiveTranslationJob, engine: ScriptedEngine,
        state: CredentialWalkState
    ) {
        job.resolveEngine = { _, _ in
            switch scenario {
            case .appleNeverCaptures:
                .ready(engine: engine, kind: .appleFast, capturedCredential: nil)
            case .resolutionOnlyNoCapture:
                .ready(engine: engine, kind: .google, capturedCredential: "key-one")
            case .midWalkRotation, .unchangedCompletes, .midWalkDeletion, .unreadableNil:
                .ready(engine: engine, kind: .google, capturedCredential: nil)
            }
        }
        switch scenario {
        case .midWalkRotation, .unchangedCompletes:
            job.captureCredential = { _ in "key-one" }
        case .appleNeverCaptures:
            job.captureCredential = { _ in
                state.captures.withLock { current in current += 1 }
                return "key-one"
            }
        case .midWalkDeletion:
            job.captureCredential = { _ in state.currentKey.withLock { current in current } }
        case .resolutionOnlyNoCapture:
            break
        case .unreadableNil:
            job.captureCredential = { _ in nil }
        }
    }

    private func installCredentialValidation(
        scenario: CredentialWalkScenario, job: ArchiveTranslationJob, recorder: Recorder,
        state: CredentialWalkState
    ) {
        switch scenario {
        case .midWalkRotation:
            job.credentialStillValid = { _, _ in !state.rotated.withLock { current in current } }
        case .unchangedCompletes, .unreadableNil:
            job.credentialStillValid = { _, captured in captured == "key-one" }
        case .appleNeverCaptures:
            job.credentialStillValid = { _, _ in false }
        case .midWalkDeletion:
            job.credentialStillValid = { _, captured in
                state.comparedCaptures.withLock { current in current.append(captured) }
                return captured == state.currentKey.withLock { current in current }
            }
        case .resolutionOnlyNoCapture:
            job.credentialStillValid = { _, captured in
                captured == state.resolutionKey.withLock { current in current }
            }
        }
        switch scenario {
        case .midWalkRotation:
            job.land = { sessionID, index, translation in
                let landing = recorder.recordLanding(sessionID, index, translation)
                state.rotated.withLock { current in current = true }
                return landing
            }
        case .midWalkDeletion:
            job.land = { sessionID, index, translation in
                let landing = recorder.recordLanding(sessionID, index, translation)
                state.currentKey.withLock { current in current = nil }
                return landing
            }
        case .unchangedCompletes, .appleNeverCaptures, .resolutionOnlyNoCapture, .unreadableNil:
            job.land = recorder.recordLanding
        }
    }

    private func assertCredentialWalk(
        scenario: CredentialWalkScenario, job: ArchiveTranslationJob, engine: ScriptedEngine,
        recorder: Recorder, state: CredentialWalkState
    ) {
        switch scenario {
        case .midWalkRotation:
            #expect(recorder.landedIndexes == [0], "the first sentence landed before the rotation")
            #expect(recorder.events.contains(.revoked(provider: .google, translated: 1)))
            #expect(!hasFinishedEvent(recorder.events), "a revocation never also posts finished")
            #expect(!hasCancelledEvent(recorder.events), "a revocation is not a user cancel")
            #expect(engine.recordedBatches == [["s0"]])
        case .midWalkDeletion:
            #expect(recorder.landedIndexes == [0], "the first sentence landed before the deletion")
            #expect(engine.recordedBatches == [["s0"]])
            #expect(
                state.comparedCaptures.withLock { current in current } == ["key-one", "key-one"],
                "each check compares the captured credential against the stored one"
            )
            #expect(recorder.events.contains(.revoked(provider: .google, translated: 1)))
            #expect(recorder.events.last == .revoked(provider: .google, translated: 1))
            #expect(
                !hasFinishedEvent(recorder.events),
                "a deletion revocation never also posts finished"
            )
        case .resolutionOnlyNoCapture:
            #expect(job.captureCredential == nil, "only the comparison closure is wired")
            #expect(engine.recordedBatches.isEmpty, "nothing sends on the changed credential")
            #expect(recorder.landedIndexes.isEmpty)
            #expect(recorder.events.last == .revoked(provider: .google, translated: 0))
        case .unchangedCompletes, .appleNeverCaptures, .unreadableNil:
            #expect(recorder.landedIndexes == [0, 1, 2])
            #expect(
                recorder.events.last
                    == .finished(sessionID: 42, lang: "en", translated: 3, failedIndexes: [])
            )
        }
        if scenario == .unchangedCompletes {
            #expect(!hasRevokedEvent(recorder.events))
        }
        if scenario == .appleNeverCaptures {
            #expect(state.captures.withLock { current in current } == 0)
        }
    }

    private func hasFinishedEvent(_ events: [ArchiveTranslationJob.Event]) -> Bool {
        events.contains { event in if case .finished = event { return true }; return false }
    }

    private func hasCancelledEvent(_ events: [ArchiveTranslationJob.Event]) -> Bool {
        events.contains { event in if case .cancelled = event { return true }; return false }
    }

    private func hasRevokedEvent(_ events: [ArchiveTranslationJob.Event]) -> Bool {
        events.contains { event in if case .revoked = event { return true }; return false }
    }

    @Test("a key rotated between resolution and the first sentence revokes before any send")
    func resolutionCaptureRevokesBeforeFirstSend() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        let currentKey = Mutex("key-one")
        job.resolveEngine = { _, _ in
            // The rotation lands after the engine was built with key-one
            // but before the walk's first send.
            currentKey.withLock { current in current = "key-two" }
            return .ready(engine: engine, kind: .google, capturedCredential: "key-one")
        }
        // The fallback baseline was captured before resolution as key-one;
        // the rotation to key-two still trips the check before any send.
        job.captureCredential = { _ in
            currentKey.withLock { current in current }
        }
        job.credentialStillValid = { _, captured in
            captured == currentKey.withLock { current in current }
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        await job.run()

        #expect(engine.recordedBatches.isEmpty, "nothing sends on the replaced credential")
        #expect(recorder.landedIndexes.isEmpty)
        #expect(recorder.events.contains(.revoked(provider: .google, translated: 0)))
        #expect(recorder.events.last == .revoked(provider: .google, translated: 0))
    }

    @Test("a resolution with no captured credential revokes a rotation during resolution")
    func fallbackCaptureRevokesResolutionRotation() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        let currentKey = Mutex("key-one")
        let captures = Mutex(0)
        job.resolveEngine = { _, _ in
            // The rotation lands after the engine was built with key-one
            // but before the walk's first send; the resolution carries no
            // credential of its own.
            currentKey.withLock { current in current = "key-two" }
            return .ready(engine: engine, kind: .google, capturedCredential: nil)
        }
        job.captureCredential = { _ in
            captures.withLock { count in count += 1 }
            return currentKey.withLock { current in current }
        }
        job.credentialStillValid = { _, captured in
            captured == currentKey.withLock { current in current }
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        await job.run()

        #expect(captures.withLock { count in count } == 1, "the baseline is captured before resolution")
        #expect(engine.recordedBatches.isEmpty, "nothing sends on the replaced credential")
        #expect(recorder.landedIndexes.isEmpty)
        #expect(recorder.events.last == .revoked(provider: .google, translated: 0))
    }
}

/// The job's guard against a malformed engine response: an answer carrying no
/// result, or an empty translation, is that sentence's retryable failure —
/// the walk continues and the malformed answer never lands.
extension ArchiveTranslationJobTests {

    // MARK: - Malformed responses

    @Test("a malformed answer fails its sentence and the walk continues", arguments: [
        [""],
        []
    ])
    func malformedAnswerCountsAsFailure(result: [String]) async {
        let job = ArchiveTranslationJob()
        let engine = FixedResultEngine(result: result)
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 3, scope: .all)))
        await job.run()

        #expect(recorder.landedIndexes.isEmpty, "a malformed answer never lands")
        #expect(job.translatedCount == 0)
        #expect(job.failureIndexes == [0, 1, 2], "every sentence fails")
        #expect(recorder.events.last == .finished(sessionID: 42, lang: "en", translated: 0, failedIndexes: [0, 1, 2]))
    }
}

/// Deterministic engine double: answers every call with a fixed array — the
/// malformed responses the job has to reject (no result at all, an empty
/// translation).
private final class FixedResultEngine: TranslationEngine, @unchecked Sendable {
    let preferredBatchSize = 1
    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?

    private let result: [String]

    init(result: [String]) { self.result = result }

    func translate(_ texts: [String]) async throws -> [String] { result }
}
