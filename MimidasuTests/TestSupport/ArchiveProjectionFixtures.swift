import Foundation
@testable import Mimidasu
import Testing

/// Counts the projection's typed reads so a test can pin exactly which reads
/// one operation triggered.
@MainActor
final class LoadRecorder {
    var summariesCalls = 0
    var summaryCalls = 0
    var sessionCalls = 0
}

/// Shared seeds for the projection's suites: a sentence and its metadata, a
/// finalized recent, a counting projection, and a store whose database cannot
/// open.
@MainActor
enum ArchiveProjectionFixtures {
    static func metadata(startedAt: TimeInterval = 1_000_000) -> SessionMetadata {
        testMetadata(startedAt: startedAt)
    }

    static func sentence(_ index: Int, text: String = "こんにちは") -> Sentence {
        testSentence(index, text: text)
    }

    /// A finalized recent with one sentence, dated `startedAt`.
    @discardableResult
    static func finalizeSession(_ store: ArchiveStore, startedAt: TimeInterval) -> Int64? {
        guard let id = store.append(
            sentence: sentence(0), sessionID: nil,
            metadata: metadata(startedAt: startedAt)
        ) else { return nil }
        store.finalize(session: id, durationMS: 5000, saved: false)
        return id
    }

    /// The projection over `store` with counting reads for all three entry
    /// points.
    static func makeProjection(store: ArchiveStore, recorder: LoadRecorder) -> ArchiveProjection {
        ArchiveProjection(
            store: store,
            loadSummaries: {
                recorder.summariesCalls += 1
                return store.loadSummaries()
            },
            loadSummary: { id in
                recorder.summaryCalls += 1
                return store.summaryResult(id: id)
            },
            loadSession: { id in
                recorder.sessionCalls += 1
                return store.sessionResult(id: id)
            }
        )
    }

    /// A store whose database cannot open: a file where the parent directory
    /// should be.
    static func degradedStore(
        prefix: String = "mimidasu-archive-projection"
    ) -> (ArchiveStore, () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocker")
        try? Data().write(to: blocker)
        return (
            ArchiveStore(location: blocker.appendingPathComponent("archives.sqlite")),
            { try? FileManager.default.removeItem(at: root) }
        )
    }
}

/// Failed-read-recording spellings of the store's typed reads for terminal
/// asserts: `.success` returns its value (a `.success(nil)` stays nil — a
/// genuinely absent id), while `.failure` records a test issue and returns
/// the collapsed empty/absent value. Prefer these in terminal asserts over
/// `((try? x.get()) ?? [])` / `?? nil`, which would mask a store failure as
/// empty/absent. Do not use inside poll conditions — a poll already fails
/// on timeout. Call only on the test task — an issue recorded from
/// detached/background work does not attribute to the test and the failure
/// signal is lost, the same reason `SyncPark` reports via its `timedOut`
/// flag instead of recording.
extension ArchiveStore {
    func requireSummaries() -> [ArchivedSessionSummary] {
        switch loadSummaries() {
        case let .success(rows):
            return rows
        case let .failure(failure):
            Issue.record("loadSummaries failed: \(failure)")
            return []
        }
    }

    func requireSession(id: Int64) -> ArchivedSession? {
        switch sessionResult(id: id) {
        case let .success(session):
            return session
        case let .failure(failure):
            Issue.record("sessionResult failed: \(failure)")
            return nil
        }
    }

    func requireSummary(id: Int64) -> ArchivedSessionSummary? {
        switch summaryResult(id: id) {
        case let .success(summary):
            return summary
        case let .failure(failure):
            Issue.record("summaryResult failed: \(failure)")
            return nil
        }
    }
}
