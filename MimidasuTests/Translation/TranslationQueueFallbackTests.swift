import Foundation
@testable import Mimidasu
import Testing

/// Queue-level tests for the failure ladder: fallback re-entry
/// (a second `run(with:)` after a dead one) preserves `pending` + cache, the
/// generation token retires a dead run without clobbering the live one,
/// cancellation mid-batch re-queues, and `noteRetry` surfaces retry progress
/// without clobbering terminal or post-batch states.
///
/// Every wait is bounded by `pollUntil(timeout:)`, so a lost delivery fails
/// on the named expectation instead of stalling the suite.
@MainActor
@Suite("TranslationQueue fallback ladder", Tier2Trait())
struct TranslationQueueFallbackTests {

    // MARK: - Fixtures

    private let sentenceText = "テスト"
    private let otherSentenceText = "こんにちは"

    // MARK: - Fallback re-entry preserves pending + cache

    /// The fallback flow at the queue level: a dead external run exits
    /// with `.unavailable` and its batch back in `pending`; the replacement
    /// (Apple) run replays it 1:1; the cache seeded by the replacement run
    /// serves repeats without touching the engine again.
    @Test("fallback re-entry replays pending and seeds the cache")
    func fallbackReentryReplaysPendingAndSeedsCache() async {
        let dead = EchoTranslationEngine(transform: { _ in throw RuntimeError("dead engine") })
        let replacement = EchoTranslationEngine()
        let queue = TranslationQueue()
        let sink = TranslationQueueSink()
        queue.setHandlers(
            result: { index, _ in sink.record(result: index) },
            status: { status in sink.record(status: status) }
        )

        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        queue.enqueue(makeSentence(index: 1, text: otherSentenceText))

        _ = Task { await queue.run(with: dead) }
        #expect(
            await pollUntil(timeout: resultTimeout) {
                if case .unavailable = queue.status {
                    return true
                }
                return false
            },
            "the dead engine publishes .unavailable"
        )
        #expect(sink.resultIndexes.isEmpty, "the dead run must not deliver")

        let replacementWorker = Task { await queue.run(with: replacement) }
        #expect(
            await pollUntil(timeout: resultTimeout) { sink.resultIndexes.count == 2 },
            "the replacement run replays both pending sentences"
        )

        #expect(sink.resultIndexes == [0, 1], "the surviving pending must replay in order")
        #expect(queue.status == .ready)
        #expect(replacement.recordedBatches.count == 1, "a burst replays as one batch")

        // Cache seeded by the replacement run: a repeat posts synchronously
        // and never reaches the engine again.
        queue.enqueue(makeSentence(index: 5, text: sentenceText))
        #expect(sink.resultIndexes == [0, 1, 5])
        #expect(replacement.recordedBatches.count == 1)

        replacementWorker.cancel()
    }

    // MARK: - Stale-run nudge

    /// A dead run's failure — its engine throws after a newer run took over —
    /// re-queues its batch and nudges the newer run's parked wake loop, so the
    /// re-queued work is replayed instead of stranded. Both workers are gated
    /// so the handover is deterministic.
    @Test("a stale run's failure nudges the parked newer run to replay")
    func staleRunFailureNudgesParkedNewerRunToReplay() async {
        let queue = TranslationQueue()
        let sink = TranslationQueueSink()
        queue.setHandlers(
            result: { index, _ in sink.record(result: index) },
            status: { status in sink.record(status: status) }
        )

        // Worker A takes the sentence into an in-flight batch and stays there.
        let dead = GatedTranslationEngine(releaseError: TranslationEngineError.network)
        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        let deadWorker = Task { await queue.run(with: dead) }
        #expect(
            await pollUntil(timeout: resultTimeout) { queue.status == .translating },
            "worker A holds the sentence in an in-flight batch"
        )

        // Worker B replaces A (bumps the generation) and parks with nothing
        // pending, since A still holds the batch.
        let replacement = EchoTranslationEngine()
        let liveWorker = Task { await queue.run(with: replacement) }
        #expect(
            await pollUntil(timeout: resultTimeout) { queue.status == .ready },
            "worker B parks after publishing .ready"
        )

        dead.openGate()

        #expect(
            await pollUntil(timeout: resultTimeout) { sink.resultIndexes == [0] },
            "the stale run's re-queued batch replays on the newer run"
        )
        #expect(replacement.recordedBatches.count == 1, "the newer run replays the batch once")

        deadWorker.cancel()
        liveWorker.cancel()
    }

    // MARK: - Cancellation mid-batch requeues

    /// Cancelling the worker while a batch is in flight must re-queue the
    /// batch (status `.idle`, not an error) so a later run replays it.
    @Test("an engine cancelled mid-batch requeues its batch")
    func cancelledMidBatchRequeues() async {
        let queue = TranslationQueue()
        let sink = TranslationQueueSink()
        queue.setHandlers(
            result: { index, _ in sink.record(result: index) },
            status: { status in sink.record(status: status) }
        )

        queue.enqueue(makeSentence(index: 0, text: sentenceText))

        // Parked on the counting gate, so the batch stays observably in
        // flight for as long as the test needs instead of for a timed
        // window. The parked acquire is cancellation-responsive: the
        // engine releases the gate from its cancellation handler and
        // `checkCancellation` then throws, so cancelling the worker
        // interrupts the flight instead of stalling the suite.
        let gate = CountingGate()
        let parked = PeakTrackingEngine(gate: gate)
        let worker = Task { await queue.run(with: parked) }
        #expect(
            await pollUntil(timeout: resultTimeout) { queue.status == .translating },
            "the batch is observably in flight"
        )

        worker.cancel()
        await worker.value

        #expect(queue.status == .idle)
        #expect(sink.resultIndexes.isEmpty)
        let drained = await queue.drain(timeout: 0.05)
        #expect(!drained, "the cancelled batch must be re-queued, not lost")

        // The replay: a fresh run translates the surviving batch.
        let replacement = EchoTranslationEngine()
        let replacementWorker = Task { await queue.run(with: replacement) }
        #expect(
            await pollUntil(timeout: resultTimeout) { sink.resultIndexes.count == 1 },
            "the replacement run replays the re-queued batch"
        )
        #expect(sink.resultIndexes == [0])

        replacementWorker.cancel()
    }

    // MARK: - noteRetry

    /// An external engine's retry report surfaces as `.retrying` between
    /// `.translating` and the next outcome, with the footer copy. The engine
    /// is held in flight until the report is observed, so the ordering is
    /// deterministic instead of a timing bet.
    @Test("noteRetry renders translating → retrying → ready with footer copy")
    func noteRetrySurfacesBetweenTranslatingAndReady() async {
        let queue = TranslationQueue()
        let sink = TranslationQueueSink()
        queue.setHandlers(
            result: { index, _ in sink.record(result: index) },
            status: { status in sink.record(status: status) }
        )
        let engine = GatedTranslationEngine(firesRetryOnEntry: true)
        engine.onRetry = { progress in
            Task { @MainActor in queue.noteRetry(progress) }
        }

        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        let worker = Task { await queue.run(with: engine) }
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sink.statuses.contains(.retrying("External translation failed, 2 retries left"))
            },
            "the retry report surfaces while the batch is still in flight"
        )
        engine.openGate()
        #expect(
            await pollUntil(timeout: resultTimeout) { sink.resultIndexes.count == 1 },
            "the released batch delivers"
        )
        worker.cancel()

        #expect(sink.resultIndexes == [0])
        #expect(sink.statuses == [.ready, .translating, .retrying("External translation failed, 2 retries left"), .ready])
    }

    /// A late retry report (the main-actor hop landing after the batch
    /// failed out) must not clobber `.unavailable`.
    @Test("a stale noteRetry cannot clobber .unavailable")
    func staleNoteRetryCannotClobberUnavailable() async {
        let queue = TranslationQueue()
        queue.setHandlers(result: { _, _ in }, status: { _ in })
        let engine = EchoTranslationEngine(transform: { _ in throw RuntimeError("dead") })

        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        let worker = Task { await queue.run(with: engine) }
        #expect(
            await pollUntil(timeout: resultTimeout) {
                if case .unavailable = queue.status {
                    return true
                }
                return false
            },
            "the dead engine publishes .unavailable"
        )
        worker.cancel()

        queue.noteRetry(RetryProgress(stage: .batchRetry, attemptsLeft: 1))

        guard case .unavailable = queue.status else {
            Issue.record("expected .unavailable to survive, got \(queue.status)")
            return
        }
    }

    /// A late retry report landing after the batch already succeeded (the
    /// main-actor hop losing the race to the result) must not clobber
    /// `.ready` with "N retries left" — the batch outcome is the truth.
    @Test("a stale noteRetry cannot clobber .ready")
    func staleNoteRetryCannotClobberReady() async {
        let queue = TranslationQueue()
        let sink = TranslationQueueSink()
        queue.setHandlers(
            result: { index, _ in sink.record(result: index) },
            status: { status in sink.record(status: status) }
        )
        let engine = EchoTranslationEngine()

        queue.enqueue(makeSentence(index: 0, text: sentenceText))
        let worker = Task { await queue.run(with: engine) }
        #expect(
            await pollUntil(timeout: resultTimeout) { sink.resultIndexes.count == 1 },
            "the batch delivers and settles at .ready"
        )
        #expect(queue.status == .ready)
        worker.cancel()

        queue.noteRetry(RetryProgress(stage: .batchRetry, attemptsLeft: 1))

        #expect(queue.status == .ready, "expected .ready to survive, got \(queue.status)")
    }
}

/// Small error for mock engines.
private struct RuntimeError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
