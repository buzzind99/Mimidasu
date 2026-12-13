@testable import Mimidasu
import Synchronization

/// Records `TranslationQueue` handler callbacks so tests assert on real
/// deliveries. `receive(index:translation:)` keeps the full delivered pair;
/// `record(result:)` is the index-only spelling for suites that assert on
/// delivery order alone (both feed `resultIndexes`). Worker attach/release
/// events are kept only when `captureWorkerEvents` is set. Lock-guarded
/// because handlers fire off the main actor.
final class TranslationQueueSink: @unchecked Sendable {
    private struct State {
        var results: [(index: Int, translation: SentenceTranslation)] = []
        var resultIndexes: [Int] = []
        var statuses: [TranslationStatus] = []
        var workerEvents: [Bool] = []
    }

    private let state = Mutex(State())
    private let captureWorkerEvents: Bool

    init(captureWorkerEvents: Bool = false) {
        self.captureWorkerEvents = captureWorkerEvents
    }

    var results: [(index: Int, translation: SentenceTranslation)] {
        state.withLock { current in current.results }
    }

    var resultIndexes: [Int] {
        state.withLock { current in current.resultIndexes }
    }

    var statuses: [TranslationStatus] {
        state.withLock { current in current.statuses }
    }

    var workerEvents: [Bool] {
        state.withLock { current in current.workerEvents }
    }

    func receive(index: Int, translation: SentenceTranslation) {
        state.withLock { current in
            current.results.append((index, translation))
            current.resultIndexes.append(index)
        }
    }

    func record(result index: Int) {
        state.withLock { current in current.resultIndexes.append(index) }
    }

    func receive(status: TranslationStatus) {
        record(status: status)
    }

    func record(status: TranslationStatus) {
        state.withLock { current in current.statuses.append(status) }
    }

    func receive(workerActive: Bool) {
        guard captureWorkerEvents else { return }
        state.withLock { current in current.workerEvents.append(workerActive) }
    }
}
