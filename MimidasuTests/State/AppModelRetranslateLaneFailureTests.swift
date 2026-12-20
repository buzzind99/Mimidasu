import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests the re-translate lane's failure surfaces, split out of the lane
/// runner suite at the type-body-length gate: the failure toast with the
/// queue's shared copy, and the silent drop of a cancelled flight.
@MainActor
@Suite("AppModel re-translate lane failures", Tier2Trait())
struct AppModelRetranslateLaneFailureTests {

    // MARK: - Fixtures

    private let harness = RetranslateHarness(suite: "test.AppModelRetranslateLaneFailure")

    /// The plan routes externals by the stored key, so a lane-flight fixture
    /// that injects an engine must also store the key the click checks.
    private func saveTestKey(_ provider: TranslationProvider, on model: AppModel) {
        try? model.translationSettings.saveKey("sk-test-\(provider.rawValue)", for: provider)
    }

    /// A transport that always answers 401 — keeps the lane's live engine
    /// build path (no injected factory) one request away from the network.
    private func unauthorizedTransport() -> HTTPTranslationTransport {
        HTTPTranslationTransport(timeout: 5) { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil
            )!
            return (Data(), response)
        }
    }

    // MARK: - Failure surfaces

    @Test("a keyed external whose engine cannot build reports unavailable")
    func keyedExternalBuildFailureReportsUnavailable() async {
        let model = await harness.makeModel()
        model.retranslate.retranslateEngineFactory = { _, _ in nil }
        model.translationSettings.selectRetranslate(.google)
        saveTestKey(.google, on: model)
        model.phase = .running
        let sentence = makeSentence(index: 7)
        model.sessionController.onSentence?(sentence)
        model.applyTranslation(
            index: 7, translation: SentenceTranslation(lang: "en", text: "Original")
        )

        model.retranslate.retranslateSentence(sentence)

        #expect(model.retranslate.pendingRetranslations.isEmpty, "the failed build leaves no marker")
        #expect(
            model.pane.entries[0].translations == [SentenceTranslation(lang: "en", text: "Original")],
            "the row keeps its previous translation"
        )
        let toast = model.toasts.toasts.first(where: { candidate in
            candidate.key == ToastKey.retranslate
        })
        #expect(toast?.title == "Re-translate unavailable")
        #expect(
            toast?.body
                == "Couldn't build a \(TranslationProvider.google.displayName) engine — try again in a moment."
        )

        // The failed build ran before the lane evicted anything: attaching a
        // worker still delivers the sentence that was queued at click time.
        let worker = await harness.attachWorker(model)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                model.pane.entries[0].translations
                    == [SentenceTranslation(lang: "en", text: "EN:テスト")]
            },
            "the failed build left the queued sentence in the backlog"
        )
        worker.cancel()
    }

    @Test("a keyed external with no factory builds the live session's engine")
    func keyedExternalLaneBuildsLiveEngine() async {
        let model = await harness.makeModel(translationTransport: unauthorizedTransport())
        model.translationSettings.selectRetranslate(.google)
        saveTestKey(.google, on: model)
        model.phase = .running
        let sentence = makeSentence(index: 7)
        model.sessionController.onSentence?(sentence)

        model.retranslate.retranslateSentence(sentence)

        #expect(
            await pollUntil(timeout: resultTimeout) {
                model.toasts.toasts.contains { toast in
                    toast.key == ToastKey.retranslate && toast.title == "Re-translate failed"
                }
            },
            "the live-built engine's flight reports its failure"
        )
        #expect(model.retranslate.pendingRetranslations.isEmpty)
    }

    @Test("a failed lane run posts the failure toast and clears the marker")
    func failedLaneRunPostsFailureToastAndClearsMarker() async {
        let model = await harness.makeModel()
        model.retranslate.retranslateEngineFactory = { _, _ in LaneEmptyEngine() }
        model.translationSettings.selectRetranslate(.google)
        saveTestKey(.google, on: model)
        model.phase = .running
        let sentence = makeSentence(index: 7)
        model.sessionController.onSentence?(sentence)
        model.applyTranslation(index: 7, translation: SentenceTranslation(lang: "en", text: "Original"))

        model.retranslate.retranslateSentence(sentence)

        #expect(
            await pollUntil(timeout: resultTimeout) {
                model.retranslate.pendingRetranslations.isEmpty
            },
            "the failed run has no deliverer — the marker clears"
        )
        let toast = model.toasts.toasts.first(where: { candidate in candidate.key == ToastKey.retranslate })
        #expect(toast?.title == "Re-translate failed")
        #expect(
            toast?.body == TranslationQueue.describe(
                TranslationEngineError.badResponse("Expected 1 non-empty translation, got 0")
            )
        )
        #expect(
            model.pane.entries[0].translations == [SentenceTranslation(lang: "en", text: "Original")],
            "the row keeps its previous translation"
        )
    }

    @Test("a lane failure crossing a stop posts nothing — the stop already cleared the toasts")
    func laneFailureCrossingStopPostsNoToast() async {
        let model = await harness.makeModel()
        let engine = GatedTranslationEngine(prefix: "JA:", batchSize: 4, failsOnRelease: true)
        model.retranslate.retranslateEngineFactory = { _, _ in engine }
        model.translationSettings.selectRetranslate(.google)
        saveTestKey(.google, on: model)
        model.phase = .running
        // A served backlog keeps a stop's translation-tail drain instant.
        let worker = Task { await model.translationQueue.run(with: QueueEchoEngine()) }
        defer { worker.cancel() }
        #expect(
            await pollUntil(timeout: resultTimeout) { model.translationQueue.hasWorker },
            "the queue worker must be attached"
        )
        let sentence = makeSentence(index: 7)
        model.sessionController.onSentence?(sentence)
        // Settle the worker's initial delivery, then overwrite the row: the
        // "Original" text is what the failed flight must not replace.
        #expect(
            await pollUntil(timeout: resultTimeout) {
                model.pane.entries[0].translations == [SentenceTranslation(lang: "en", text: "EN:テスト")]
            },
            "the worker's initial delivery landed"
        )
        model.applyTranslation(index: 7, translation: SentenceTranslation(lang: "en", text: "Original"))

        // The flight parks mid-air; the stop's cancellation spins the
        // bounded wait out and the failure surfaces once the stop has
        // landed — the fixture's `try?` keeps it a real failure, not a
        // `CancellationError`.
        model.retranslate.retranslateSentence(sentence)
        #expect(
            await pollUntil(timeout: resultTimeout) { engine.recordedBatches.count == 1 },
            "the flight parks in the engine"
        )
        await model.performStop()
        engine.openGate()
        _ = await model.retranslate.waitForLaneChainIdle()

        #expect(
            !model.toasts.toasts.contains(where: { toast in toast.key == ToastKey.retranslate }),
            "a failure whose catch runs after the stop must not repost over the cleared stack"
        )
        #expect(model.retranslate.pendingRetranslations.isEmpty, "no marker outlives the stop")
        #expect(
            model.pane.entries[0].translations == [SentenceTranslation(lang: "en", text: "Original")],
            "the failed flight must not swap the row"
        )
    }

    @Test("a cancelled lane flight is dropped silently")
    func cancelledLaneFlightIsDroppedSilently() async {
        let model = await harness.makeModel()
        let engine = LaneCancellableEngine()
        model.retranslate.retranslateEngineFactory = { _, _ in engine }
        model.translationSettings.selectRetranslate(.google)
        saveTestKey(.google, on: model)
        model.phase = .running
        let sentence = makeSentence(index: 7)
        model.sessionController.onSentence?(sentence)
        model.applyTranslation(index: 7, translation: SentenceTranslation(lang: "en", text: "Original"))

        model.retranslate.retranslateSentence(sentence)
        #expect(
            await pollUntil(timeout: resultTimeout) { engine.recordedBatches.count == 1 },
            "the flight entered the engine"
        )
        // Cancel the newest link while the session stays live: the parked
        // engine call throws CancellationError, whose catch path retires the
        // markers. A generic failure would post the failure toast instead.
        model.retranslate.cancelNewestLaneLink()
        _ = await model.retranslate.waitForLaneChainIdle()
        #expect(
            model.retranslate.pendingRetranslations.isEmpty,
            "the cancelled flight retired its markers"
        )

        #expect(
            !model.toasts.toasts.contains(where: { toast in toast.key == ToastKey.retranslate }),
            "a cancelled flight posts nothing"
        )
        #expect(
            model.pane.entries[0].translations == [SentenceTranslation(lang: "en", text: "Original")],
            "the cancelled flight must not swap the row"
        )
    }
}

/// Lane fixture that answers an empty batch — a count mismatch the queue
/// treats as a failed batch, here surfaced as the lane's failure toast.
private final class LaneEmptyEngine: TranslationEngine, @unchecked Sendable {
    let preferredBatchSize = 4
    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?

    func translate(_ texts: [String]) async throws -> [String] {
        []
    }
}

/// Lane fixture whose `translate` parks cancellably — cancelling the lane
/// task surfaces as `CancellationError` out of the engine call itself.
private final class LaneCancellableEngine: TranslationEngine, @unchecked Sendable {
    let preferredBatchSize = 4
    var onRetry: (@Sendable (RetryProgress) -> Void)?
    var onRateLimit: (@Sendable (TimeInterval?) -> Void)?

    private struct ParkState {
        var opened = false
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = Mutex([[String]]())
    private let parkState = Mutex(ParkState())

    var recordedBatches: [[String]] {
        state.withLock { batches in batches }
    }

    func translate(_ texts: [String]) async throws -> [String] {
        state.withLock { batches in batches.append(texts) }
        try Task.checkCancellation()
        // Cancellation releases a parked wait (the handler below) and lets
        // `checkCancellation` surface it. The wait is also bounded: if the
        // cancellation under test never arrives, the park times out and the
        // call returns normally so the failure assertions report the
        // regression instead of the suite hanging on the gate.
        await withTaskCancellationHandler {
            await parkBounded()
        } onCancel: {
            openPark()
        }
        try Task.checkCancellation()
        return texts.map { text in "JA:\(text)" }
    }

    private func parkBounded() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.parkUntilOpened() }
            group.addTask { try? await Task.sleep(for: .seconds(30)) }
            await group.next()
            group.cancelAll()
        }
    }

    private func parkUntilOpened() async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = parkState.withLock { current -> Bool in
                    if current.opened || current.cancelled.contains(waiterID) {
                        return true
                    }
                    current.waiters[waiterID] = continuation
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            parkState.withLock { current in
                current.cancelled.insert(waiterID)
                current.waiters.removeValue(forKey: waiterID)?.resume()
            }
        }
        parkState.withLock { current in
            current.waiters[waiterID] = nil
            current.cancelled.remove(waiterID)
        }
    }

    private func openPark() {
        let waiters = parkState.withLock { current -> [CheckedContinuation<Void, Never>] in
            current.opened = true
            let parked = Array(current.waiters.values)
            current.waiters.removeAll()
            return parked
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}
