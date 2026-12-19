import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Pins `ArchiveTranslationJob`'s activity projection: the synchronous
/// claim from the click onward, the scoped `activity(for:)` read, the
/// claimed → running → idle walk with its separate `runProgress` value, and
/// `lastRun`'s preservation across runs that never begin. Drives the job
/// directly against the shared scripted engine and gate doubles.
@MainActor
@Suite("ArchiveTranslationJob activity", Tier2Trait())
struct ArchiveTranslationJobActivityTests {

    // MARK: - Fixtures

    private let sessionID: Int64 = 42

    private func makeJob() -> ArchiveTranslationJob {
        ArchiveTranslationJob()
    }

    /// Runs one full successful run so the following non-begun cases can pin
    /// that `lastRun` survives them.
    private func seedSuccessfulRun(
        on job: ArchiveTranslationJob
    ) async throws -> ArchiveTranslationJob.LastRun {
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        try #require(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        await job.run()
        return try #require(job.lastRun, "the seed run leaves a record")
    }

    // MARK: - Claim

    @Test("a claim publishes the claimed activity synchronously and refuses a second claim")
    func claimPublishesClaimedActivitySynchronously() {
        let job = makeJob()
        let request = ArchiveTranslationJobFixtures.makeRequest()

        let claimed = job.claim(request)

        #expect(claimed, "the free slot accepts the claim")
        #expect(
            job.activity == .claimed(ArchiveTranslationJob.RunStatus(request)),
            "the claim is visible before any run"
        )
        #expect(job.runProgress == nil, "the claim publishes no run progress")
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()) == false, "a second claim is refused")
        #expect(
            job.activity == .claimed(ArchiveTranslationJob.RunStatus(request)),
            "the refused claim leaves the activity unchanged"
        )
    }

    @Test("a refused claim keeps the accepted request for the run")
    func refusedClaimKeepsTheAcceptedRequest() async {
        let job = makeJob()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        job.land = { _, _, _ in .stored(displayed: true) }
        let original = ArchiveTranslationJobFixtures.makeRequest()

        #expect(job.claim(original))
        let refused = ArchiveTranslationJobFixtures.makeRequest(
            sentenceCount: 1, engine: .deepl, lang: "fr", sessionID: 7
        )
        #expect(!job.claim(refused), "a second claim is refused")
        #expect(
            job.activity == .claimed(ArchiveTranslationJob.RunStatus(original)),
            "the refused claim leaves the accepted status in place"
        )

        await job.run()

        #expect(job.lastRun?.request == original, "the walk still uses the accepted request")
    }

    @Test("activity(for:) scopes the claim to the run's session")
    func activityForScopesTheClaimToItsSession() {
        let job = makeJob()
        #expect(job.activity(for: sessionID) == .idle, "a fresh job is idle")

        let request = ArchiveTranslationJobFixtures.makeRequest()
        #expect(job.activity(for: request.sessionID + 1) == .idle)
        #expect(job.claim(request))

        #expect(
            job.activity(for: request.sessionID)
                == .claimed(ArchiveTranslationJob.RunStatus(request))
        )
        #expect(job.activity(for: request.sessionID + 1) == .idle, "a foreign session never sees the claim")
    }

    // MARK: - The walk

    @Test("the walk moves claimed to running to idle and leaves a final lastRun")
    func walkMovesClaimedToRunningToIdle() async {
        let job = makeJob()
        let resolutionGate = AsyncGate()
        let engineGate = AsyncGate()
        let engine = ScriptedEngine(gate: engineGate)
        job.resolveEngine = { _, _ in
            await resolutionGate.wait()
            return .ready(engine: engine, kind: .google, capturedCredential: nil)
        }
        job.land = { _, _, _ in .stored(displayed: true) }
        let request = ArchiveTranslationJobFixtures.makeRequest()

        #expect(job.claim(request))

        let run = Task { await job.run() }
        #expect(
            await pollUntil(timeout: resultTimeout) { resolutionGate.enteredCount == 1 },
            "the run parks in engine resolution"
        )
        #expect(
            job.activity == .claimed(ArchiveTranslationJob.RunStatus(request)),
            "engine resolution keeps the run claimed"
        )
        #expect(!job.activity.isRunning, "no engine work starts while resolving")
        #expect(job.lastRun == nil, "nothing has begun while the resolver runs")
        #expect(job.runProgress == nil, "a claimed run publishes no run progress")

        resolutionGate.open()
        #expect(
            await pollUntil(timeout: resultTimeout) { engineGate.enteredCount == 1 },
            "the walk parks in its first engine call"
        )
        #expect(
            job.activity == .running(ArchiveTranslationJobFixtures.makeStatus())
        )
        #expect(
            job.runProgress
                == ArchiveTranslationJobFixtures.makeRunProgress(kind: .google, processed: 0, total: 3)
        )
        #expect(job.activity.isRunning, "the walk reports running once the engine starts")
        #expect(job.activity(for: request.sessionID) == job.activity, "the running state is scoped to its session")
        #expect(job.activity(for: request.sessionID + 1) == .idle, "a foreign session never sees the walk")
        #expect(
            job.lastRun == ArchiveTranslationJob.LastRun(request: request, kind: .google, total: 3, processed: 0)
        )

        engineGate.open()
        await run.value

        #expect(job.activity == .idle)
        #expect(
            job.lastRun == ArchiveTranslationJob.LastRun(request: request, kind: .google, total: 3, processed: 3)
        )
    }

    @Test("running progress advances per sentence and counts failures")
    func runningProgressAdvancesAndCountsFailures() async {
        let job = makeJob()
        let gate = PermitGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        engine.fail(on: ["s1"])
        job.resolveEngine = { _, _ in .ready(engine: engine, kind: .google, capturedCredential: nil) }
        job.land = { _, _, _ in .stored(displayed: true) }
        let request = ArchiveTranslationJobFixtures.makeRequest(scope: .all)

        #expect(job.claim(request))
        let run = Task { await job.run() }

        #expect(
            await pollUntil(timeout: resultTimeout) { engine.recordedBatches.count == 1 },
            "the walk parks on the first sentence"
        )
        #expect(
            job.activity == .running(ArchiveTranslationJobFixtures.makeStatus())
        )
        #expect(
            job.runProgress
                == ArchiveTranslationJobFixtures.makeRunProgress(kind: .google, processed: 0, total: 3)
        )
        let runningActivity = job.activity

        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) { job.runProgress?.processed == 1 },
            "the first landing advances the progress"
        )
        #expect(job.activity == runningActivity, "the first tick leaves the running status unchanged")

        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) { job.runProgress?.processed == 2 },
            "the failed sentence still advances the progress"
        )
        #expect(job.failureIndexes == [1], "the failure is reported in index order")
        #expect(
            job.activity == .running(ArchiveTranslationJobFixtures.makeStatus()),
            "a progress tick leaves the running status unchanged"
        )
        #expect(
            job.runProgress
                == ArchiveTranslationJobFixtures.makeRunProgress(kind: .google, processed: 2, total: 3),
            "the progress count includes the failure"
        )

        gate.release()
        await run.value

        #expect(job.activity == .idle)
        #expect(job.lastRun?.processed == 3)
    }

    // MARK: - Non-begun outcomes keep lastRun

    @Test("an unavailable resolution keeps the previous lastRun and ends idle")
    func unavailableResolutionKeepsPreviousLastRun() async throws {
        let job = makeJob()
        let seeded = try await seedSuccessfulRun(on: job)

        let reason = "No API key stored for Google Translate."
        job.resolveEngine = { _, _ in .unavailable(reason: reason) }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(engine: .deepl)))
        await job.run()

        #expect(job.activity == .idle)
        #expect(job.runProgress == nil)
        #expect(job.lastRun == seeded, "the non-begun run leaves the previous record")
        #expect(recorder.events == [.unavailable(reason: reason)])
        #expect(recorder.landedIndexes.isEmpty, "no result lands on an unavailable run")
    }

    @Test("a cancel during resolution ends idle and silently keeps lastRun")
    func cancelDuringResolutionKeepsPreviousLastRun() async throws {
        let job = makeJob()
        let seeded = try await seedSuccessfulRun(on: job)

        let resolutionGate = AsyncGate()
        let engine = ScriptedEngine()
        job.resolveEngine = { _, _ in
            await resolutionGate.wait()
            return .ready(engine: engine, kind: .google, capturedCredential: nil)
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding
        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest(engine: .deepl)))
        let run = Task { await job.run() }
        #expect(
            await pollUntil(timeout: resultTimeout) { resolutionGate.enteredCount == 1 },
            "the run parks in engine resolution"
        )

        job.cancel()
        resolutionGate.open()
        await run.value

        #expect(job.activity == .idle)
        #expect(job.runProgress == nil)
        #expect(job.lastRun == seeded, "the cancelled resolution leaves the record untouched")
        #expect(recorder.events.isEmpty, "a cancelled resolution reports nothing")
        #expect(recorder.landedIndexes.isEmpty)
        #expect(engine.recordedBatches.isEmpty, "no engine call starts after the cancel")
    }

    @Test("an empty scope finishes at zero in its own language, skips the resolver, and keeps lastRun")
    func emptyScopeKeepsPreviousLastRunAndSkipsResolver() async throws {
        let job = makeJob()
        let seeded = try await seedSuccessfulRun(on: job)

        let resolutions = Mutex(0)
        job.resolveEngine = { _, _ in
            resolutions.withLock { count in count += 1 }
            return .unavailable(reason: "unused")
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        let emptyRequest = ArchiveTranslationJobFixtures.makeRequest(
            translated: [0, 1, 2], lang: "de"
        )
        #expect(job.claim(emptyRequest))
        await job.run()

        #expect(job.activity == .idle)
        #expect(job.runProgress == nil)
        #expect(job.lastRun == seeded, "the empty scope leaves the record untouched")
        #expect(
            recorder.events
                == [.finished(sessionID: 42, lang: "de", translated: 0, failedIndexes: [])],
            "the finish carries the empty request's own language, not the predecessor's English"
        )
        #expect(resolutions.withLock { count in count } == 0, "the resolver is never consulted")
    }

    @Test("a second run snapshots a fresh lastRun with reset progress")
    func secondRunSnapshotsFreshLastRun() async {
        let job = makeJob()
        let firstEngine = ScriptedEngine()
        job.resolveEngine = { _, _ in .ready(engine: firstEngine, kind: .google, capturedCredential: nil) }
        job.land = { _, _, _ in .stored(displayed: true) }
        let first = ArchiveTranslationJobFixtures.makeRequest()

        #expect(job.claim(first))
        await job.run()
        #expect(
            job.lastRun == ArchiveTranslationJob.LastRun(request: first, kind: .google, total: 3, processed: 3)
        )
        #expect(job.runProgress == nil, "the first run clears its progress")

        let engineGate = AsyncGate()
        let secondEngine = ScriptedEngine(gate: engineGate)
        job.resolveEngine = { _, _ in .ready(engine: secondEngine, kind: .deepl, capturedCredential: nil) }
        let second = ArchiveTranslationJobFixtures.makeRequest(sentenceCount: 1, scope: .all, engine: .deepl, lang: "de")

        #expect(job.claim(second))
        #expect(
            job.lastRun == ArchiveTranslationJob.LastRun(request: first, kind: .google, total: 3, processed: 3),
            "the claim leaves the previous record"
        )
        #expect(job.runProgress == nil, "the claim publishes no progress")

        let run = Task { await job.run() }
        #expect(
            await pollUntil(timeout: resultTimeout) { engineGate.enteredCount == 1 },
            "the second run parks in its first engine call"
        )
        #expect(
            job.lastRun == ArchiveTranslationJob.LastRun(request: second, kind: .deepl, total: 1, processed: 0),
            "the fresh snapshot resets the progress"
        )
        #expect(
            job.activity
                == .running(ArchiveTranslationJobFixtures.makeStatus(lang: "de", engine: .deepl))
        )
        #expect(
            job.runProgress
                == ArchiveTranslationJobFixtures.makeRunProgress(kind: .deepl, processed: 0, total: 1),
            "the second run starts its progress at zero"
        )

        engineGate.open()
        await run.value

        #expect(
            job.lastRun == ArchiveTranslationJob.LastRun(request: second, kind: .deepl, total: 1, processed: 1)
        )
        #expect(job.runProgress == nil)
    }
}

/// The credential baseline installed before the walk: a resolution that
/// adds an external provider captures through the resolved provider when
/// the request named none, and a capture closure wired mid-walk supplies
/// the baseline lazily at the next per-sentence check.
extension ArchiveTranslationJobTests {

    @Test("a resolution adding an external provider captures the baseline after beginRun")
    func resolvedExternalProviderCapturesAfterBegin() async {
        let job = ArchiveTranslationJob()
        let engine = ScriptedEngine()
        let captures = Mutex<[String]>([])
        job.resolveEngine = { _, _ in
            .ready(engine: engine, kind: .google, capturedCredential: nil)
        }
        job.captureCredential = { provider in
            captures.withLock { providers in providers.append(provider.rawValue) }
            return "key-one"
        }
        job.credentialStillValid = { provider, captured in
            provider == .google && captured == "key-one"
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = recorder.recordLanding
        let request = ArchiveTranslationJobFixtures.makeRequest(engine: .session)

        #expect(job.claim(request))
        await job.run()

        #expect(captures.withLock { providers in providers } == ["google"])
        #expect(recorder.landedIndexes == [0, 1, 2])
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 3, failedIndexes: [])
        )
    }

    @Test("a capture closure wired mid-walk lazily captures the baseline at the next check")
    func lateWiredCaptureLazilyCapturesAtNextCheck() async {
        let job = ArchiveTranslationJob()
        let engine = ScriptedEngine()
        let captures = Mutex(0)
        job.resolveEngine = { _, _ in
            .ready(engine: engine, kind: .google, capturedCredential: nil)
        }
        job.credentialStillValid = { _, captured in
            captured == "key-one"
        }
        let recorder = Recorder()
        job.onEvent = recorder.recordEvent
        job.land = { [weak job] sessionID, index, translation in
            if index == 0, let strongJob = job {
                strongJob.captureCredential = { _ in
                    captures.withLock { count in count += 1 }
                    return "key-one"
                }
            }
            return recorder.recordLanding(sessionID, index, translation)
        }

        #expect(job.claim(ArchiveTranslationJobFixtures.makeRequest()))
        await job.run()

        #expect(captures.withLock { count in count } == 1)
        #expect(engine.recordedBatches == [["s0"], ["s1"], ["s2"]])
        #expect(
            recorder.events.last
                == .finished(sessionID: 42, lang: "en", translated: 3, failedIndexes: [])
        )
    }
}
