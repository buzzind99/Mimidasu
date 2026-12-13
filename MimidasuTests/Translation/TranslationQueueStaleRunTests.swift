import Foundation
@testable import Mimidasu
import Testing

/// Tests the queue's stale-run and worker-lifecycle invariants that the
/// manual retry and the stop path rest on: an in-flight marker is owned by
/// its *flight* (a stale run retires its own and never touches a newer
/// run's, so `drain` neither stalls nor cuts a tail), the worker attach/
/// release handler fires on both edges (the seam `AppModel` mirrors into
/// observable state), and a batch airborne across a session boundary is
/// dropped — its sentences belong to a discarded transcript. The shared
/// doubles keep the suite hermetic.
@MainActor
@Suite("TranslationQueue stale runs")
struct TranslationQueueStaleRunTests {

    // MARK: - Fixtures

    private let sentenceText = "テスト"

    // MARK: - Helpers

    private func makeEchoEngine() -> EchoTranslationEngine {
        EchoTranslationEngine()
    }

    // MARK: - In-flight ownership

    /// A stale run whose batch *succeeds* must still retire its own flight.
    /// The shared-state resets are generation-guarded because a live run owns
    /// them — but if the stale run is the last thing in the air (the newer run
    /// parked on an empty `pending`), nobody else would ever clear the flag,
    /// and every later `drain` (each stop) would spin out its full timeout.
    /// The in-flight marker is therefore owned by the flight, not the run.
    @Test("a stale run's successful batch releases in-flight so drain is not stalled")
    func staleRunSuccessReleasesInFlight() async {
        let engine = GatedTranslationEngine()
        let queue = TranslationQueue()
        let sink = TranslationQueueSink(captureWorkerEvents: true)
        queue.setHandlers(
            result: { index, translation in
                sink.receive(index: index, translation: translation)
            },
            status: { status in sink.receive(status: status) }
        )

        _ = Task { await queue.run(with: engine) }
        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        #expect(
            await pollUntil(timeout: resultTimeout) { engine.isEntered },
            "the batch is airborne"
        )
        #expect(queue.inFlight, "the flight is in the air")

        // A newer run attaches and parks: `pending` is empty — the batch left
        // the array before its flight — so the live run will never touch the
        // in-flight marker itself.
        let live = Task { await queue.run(with: makeEchoEngine()) }
        defer {
            engine.openGate()
            live.cancel()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) { queue.hasWorker },
            "the live run attached"
        )

        engine.openGate()
        #expect(
            await pollUntil(timeout: resultTimeout) { sink.results.count == 1 },
            "the stale run's results are delivered (deliver is unguarded)"
        )

        // The discriminator: with the flight left dangling, this would spin
        // out the whole timeout and return false.
        let drained = await queue.drain(timeout: 2)
        #expect(drained, "the stale flight retired its own in-flight marker")
        #expect(!queue.inFlight)
    }

    /// The queue reports worker attach/release to its handler — the seam
    /// `AppModel` mirrors into observable state for the retry gate.
    @Test("the worker handler observes engine attach and release")
    func workerHandlerObservesAttachAndRelease() async {
        let queue = TranslationQueue()
        let sink = TranslationQueueSink(captureWorkerEvents: true)
        queue.setHandlers(
            result: { index, translation in sink.receive(index: index, translation: translation) },
            status: { status in sink.receive(status: status) },
            workerChanged: { active in sink.receive(workerActive: active) }
        )

        let worker = Task { await queue.run(with: makeEchoEngine()) }
        #expect(
            await pollUntil(timeout: resultTimeout) { sink.workerEvents.first == true },
            "attach is reported"
        )
        // Awaited, not just cancelled: the release event fires in the run's
        // `defer`, so the value's return is what makes the assertion below
        // deterministic.
        worker.cancel()
        await worker.value

        #expect(sink.workerEvents == [true, false], "release is reported: \(sink.workerEvents)")
    }

    // MARK: - Airborne batch across a session boundary

    /// A batch that left `pending` *before* `resetForNewSession` is invisible
    /// to it, so the queue itself must retire the batch when its results come
    /// back — otherwise one session's translations land on the next session's
    /// rows of the same indexes. Success variant: results are dropped.
    @Test("a batch airborne across a session boundary delivers nothing")
    func sessionBoundaryDropsAnAirborneSuccess() async {
        let engine = GatedTranslationEngine()
        let echo = makeEchoEngine()
        let queue = TranslationQueue()
        let sink = TranslationQueueSink(captureWorkerEvents: true)
        queue.setHandlers(
            result: { index, translation in
                sink.receive(index: index, translation: translation)
            },
            status: { status in sink.receive(status: status) }
        )

        _ = Task { await queue.run(with: engine) }
        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        #expect(
            await pollUntil(timeout: resultTimeout) { engine.isEntered },
            "the old session's batch is airborne"
        )

        // The boundary passes mid-flight; a new session's run attaches and
        // parks with nothing to do.
        queue.resetForNewSession()
        let live = Task { await queue.run(with: echo) }
        defer {
            engine.openGate()
            live.cancel()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) { queue.hasWorker },
            "the new session's run attached"
        )

        engine.openGate()
        #expect(
            await pollUntil(timeout: settleTimeout) { !sink.results.isEmpty } == false,
            "the old session's results have no destination — they must be dropped"
        )
        #expect(
            echo.recordedBatches.isEmpty,
            "the new session's run must never pump the dropped batch: \(echo.recordedBatches)"
        )
    }

    /// Failure variant: a stale run whose batch fails across the boundary must
    /// neither re-queue it (the parked new run would pump it) nor nudge the
    /// new run's wake — both would replay old-session indexes onto the new
    /// session's rows.
    @Test("a batch failing across a session boundary is dropped, not re-queued")
    func sessionBoundaryDropsAnAirborneFailure() async {
        let engine = GatedTranslationEngine(failsOnRelease: true)
        let echo = makeEchoEngine()
        let queue = TranslationQueue()
        let sink = TranslationQueueSink(captureWorkerEvents: true)
        queue.setHandlers(
            result: { index, translation in
                sink.receive(index: index, translation: translation)
            },
            status: { status in sink.receive(status: status) }
        )

        _ = Task { await queue.run(with: engine) }
        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        #expect(
            await pollUntil(timeout: resultTimeout) { engine.isEntered },
            "the old session's batch is airborne"
        )

        queue.resetForNewSession()
        let live = Task { await queue.run(with: echo) }
        defer {
            engine.openGate()
            live.cancel()
        }
        #expect(
            await pollUntil(timeout: resultTimeout) { queue.hasWorker },
            "the new session's run attached and parked"
        )

        engine.openGate()
        #expect(
            await pollUntil(timeout: settleTimeout) {
                !sink.results.isEmpty || !echo.recordedBatches.isEmpty
            } == false,
            "the failed batch must not re-enter the new session's pending: results=\(sink.results) batches=\(echo.recordedBatches)"
        )
    }
}
