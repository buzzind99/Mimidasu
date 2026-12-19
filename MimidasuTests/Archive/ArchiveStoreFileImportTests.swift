import Foundation
@testable import Mimidasu
import Testing

/// The archive store's file-import side: provenance at insert, the swept and
/// scoped-interrupted durations, the cap's file exemption, and the upgrade
/// of a database created before provenance existed. Split from
/// `ArchiveStoreTests` so each suite stays a readable size; fixtures mirror
/// that suite's.
@MainActor
@Suite("ArchiveStore file import", Tier2Trait())
struct ArchiveStoreFileImportTests {

    // MARK: - Fixtures

    private func makeLocation(prefix: String = "mimidasu-archive-store") -> (URL, () -> Void) {
        makeStoreLocation(prefix: prefix, filename: "archives.sqlite")
    }

    private func makeStore() -> (ArchiveStore, () -> Void) {
        let (location, cleanup) = makeLocation()
        return (ArchiveStore(location: location), cleanup)
    }

    /// Appends one live sentence and returns the created session id.
    @discardableResult
    private func startSession(
        _ store: ArchiveStore, startedAt: TimeInterval = 1_000_000,
        text: String = "こんにちは", end: Double = 1.5
    ) -> Int64? {
        store.append(
            sentence: testSentence(0, text: text, span: end),
            sessionID: nil, metadata: testMetadata(startedAt: startedAt)
        )
    }

    /// A finalized live recent with one sentence, dated `startedAt`.
    @discardableResult
    private func finalizeRecent(
        _ store: ArchiveStore, startedAt: TimeInterval, durationS: Int = 5,
        text: String = "こんにちは"
    ) -> Int64? {
        guard let id = store.append(
            sentence: testSentence(0, text: text), sessionID: nil, metadata: testMetadata(startedAt: startedAt)
        ) else { return nil }
        store.finalize(session: id, durationMS: durationS * 1000, saved: false)
        return id
    }

    /// File-import metadata: the shared live fixture plus its provenance.
    private func fileMetadata(
        startedAt: TimeInterval = 1_000_000, name: String = "Lecture.mp3"
    ) -> SessionMetadata {
        var metadata = testMetadata(startedAt: startedAt)
        metadata.name = name
        metadata.sourceKind = .file
        metadata.sourceExt = "mp3"
        metadata.fileSizeBytes = 12345
        return metadata
    }

    /// The pre-provenance `sessions` shape, hand-copied so an upgrade test
    /// seeds the exact table an older build created.
    private static let oldSessionsCreate = """
    CREATE TABLE sessions (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        status       TEXT NOT NULL,
        started_at   INTEGER NOT NULL,
        ended_at     INTEGER,
        duration_ms  INTEGER,
        paused_ms    INTEGER NOT NULL DEFAULT 0,
        target_lang  TEXT,
        model        TEXT,
        chunk_ms     INTEGER,
        saved        INTEGER NOT NULL DEFAULT 0,
        name         TEXT
    )
    """

    /// The `sessions` column names a database file carries, read raw.
    private func sessionColumns(at location: URL) throws -> [String] {
        let database = try SQLiteDatabase(path: location.path)
        let statement = try database.statement("PRAGMA table_info(sessions)")
        var names: [String] = []
        while try statement.step() {
            if let name = statement.optionalText(1) {
                names.append(name)
            }
        }
        return names
    }

    // MARK: - File provenance

    @Test("file provenance round-trips at insert, with no duration bound yet")
    func fileProvenanceRoundTrips() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }

        guard let fileID = store.append(
            sentence: testSentence(0), sessionID: nil, metadata: fileMetadata()
        ) else {
            Issue.record("append should succeed")
            return
        }
        guard let file = store.requireSummary(id: fileID) else {
            Issue.record("file session should load")
            return
        }
        #expect(file.sourceKind == .file)
        #expect(file.isFileImport)
        #expect(file.sourceExt == "mp3")
        #expect(file.fileSizeBytes == 12345)
        #expect(file.name == "Lecture.mp3")
        #expect(file.durationS == nil, "duration_ms stays NULL at insert")

        guard let liveID = startSession(store) else {
            Issue.record("append should succeed")
            return
        }
        guard let live = store.requireSummary(id: liveID) else {
            Issue.record("live session should load")
            return
        }
        #expect(live.sourceKind == .live, "a new live row persists explicit live provenance")
        #expect(!live.isFileImport)
        #expect(live.sourceExt == nil)
        #expect(live.fileSizeBytes == nil)
        #expect(live.name == nil)
        #expect(live.durationS == nil, "a live recording row also carries no duration yet")
    }

    @Test("sweep gives a crashed file row the last sentence's end as its duration")
    func sweepFileRowTakesLastSentenceEnd() {
        let (location, cleanup) = makeLocation()
        defer { cleanup() }

        let first = ArchiveStore(location: location)
        guard let id = first.append(
            sentence: testSentence(0, span: 42.5), sessionID: nil, metadata: fileMetadata()
        ) else {
            Issue.record("append should succeed")
            return
        }
        let second = ArchiveStore(location: location)
        #expect(second.sweepInterrupted())

        guard let summary = second.requireSummary(id: id) else {
            Issue.record("swept file session should load")
            return
        }
        #expect(summary.status == .interrupted)
        #expect(summary.durationS == 42)
        #expect(summary.isFileImport)
    }

    @Test("finalizeInterrupted ends a recording file row at its last sentence's end")
    func finalizeInterruptedEndsFileRow() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }

        guard let id = store.append(
            sentence: testSentence(0, span: 42.5), sessionID: nil, metadata: fileMetadata()
        ) else {
            Issue.record("append should succeed")
            return
        }
        #expect(store.finalizeInterrupted(session: id))

        guard let summary = store.requireSummary(id: id) else {
            Issue.record("interrupted file session should load")
            return
        }
        #expect(summary.status == .interrupted)
        #expect(summary.durationS == 42)
        #expect(summary.saved == false)
        #expect(summary.isFileImport)

        // A second interrupted finalize leaves the landed row alone, and a
        // completed live row is never rewritten as interrupted.
        #expect(store.finalizeInterrupted(session: id))
        #expect(store.requireSummary(id: id)?.durationS == 42)

        guard let liveID = finalizeRecent(store, startedAt: 2000) else {
            Issue.record("seed should succeed")
            return
        }
        #expect(store.finalizeInterrupted(session: liveID))
        #expect(store.requireSummary(id: liveID)?.status == .complete)
        #expect(store.requireSummary(id: liveID)?.durationS == 5)
    }

    @Test("the recents cap never counts or evicts file rows")
    func capLeavesFileRowsAlone() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }

        var fileIDs: [Int64] = []
        for offset in 0 ..< 11 {
            guard let id = store.append(
                sentence: testSentence(0), sessionID: nil,
                metadata: fileMetadata(startedAt: TimeInterval(1000 + offset))
            ) else {
                Issue.record("file seed \(offset) should persist")
                return
            }
            store.finalize(session: id, durationMS: 60000, saved: false)
            fileIDs.append(id)
        }
        guard let keptID = store.append(
            sentence: testSentence(0, span: 9.5), sessionID: nil,
            metadata: fileMetadata(startedAt: 500)
        ) else {
            Issue.record("file seed should persist")
            return
        }
        #expect(store.finalizeInterrupted(session: keptID))
        fileIDs.append(keptID)

        // Eleven live recents churn the cap; the older file rows must not
        // count toward it or be evicted by it.
        for offset in 0 ..< 11 {
            guard finalizeRecent(store, startedAt: TimeInterval(2000 + offset)) != nil else {
                Issue.record("live seed \(offset) should persist")
                return
            }
        }

        let listed = store.requireSummaries()
        let fileListed = listed.filter { summary in summary.isFileImport }.map(\.id)
        #expect(fileListed == Array(fileIDs.dropLast().reversed()) + [keptID])
        #expect(
            listed.filter { summary in summary.sourceKind == .file }.count == fileIDs.count,
            "file rows keep their explicit provenance"
        )
        let liveRecentCount = listed.filter { summary in !summary.saved && !summary.isFileImport }.count
        #expect(liveRecentCount == ArchiveStore.recentCap)
        #expect(
            listed.filter { summary in summary.sourceKind == .live }.count == ArchiveStore.recentCap,
            "the kept live recents persist explicit live provenance and stay under the cap"
        )
        #expect(store.requireSummary(id: keptID)?.status == .interrupted)
        #expect(store.requireSummary(id: keptID)?.durationS == 9)
    }

    @Test("a database created before provenance existed upgrades at open")
    func oldShapeDatabaseUpgradesAtOpen() throws {
        let (location, cleanup) = makeLocation()
        defer { cleanup() }

        let seeded = try SQLiteDatabase.writable(path: location.path)
        try seeded.execute("PRAGMA foreign_keys = ON")
        try seeded.execute(Self.oldSessionsCreate)
        try seeded.execute("""
        CREATE TABLE sentences (
            session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            idx          INTEGER NOT NULL,
            start_s      REAL NOT NULL,
            end_s        REAL NOT NULL,
            lang         TEXT NOT NULL,
            transcript   TEXT NOT NULL,
            PRIMARY KEY (session_id, idx)
        )
        """)
        try seeded.execute(
            "INSERT INTO sessions (status, started_at, ended_at, duration_ms, paused_ms, "
                + "target_lang, model, chunk_ms, saved, name) "
                + "VALUES ('complete', 1000, 1005, 5000, 0, 'en', 'test-model', 160, 0, NULL)"
        )
        let oldID = seeded.lastInsertRowID()
        try seeded.execute(
            "INSERT INTO sentences (session_id, idx, start_s, end_s, lang, transcript) "
                + "VALUES (\(oldID), 0, 0.0, 1.5, 'ja', 'こんにちは')"
        )
        seeded.close()

        let store = ArchiveStore(location: location)
        #expect(!store.isDegraded)

        let columns = try sessionColumns(at: location)
        #expect(columns.contains("source_kind"))
        #expect(columns.contains("source_ext"))
        #expect(columns.contains("file_size_bytes"))

        guard let upgraded = store.requireSummary(id: oldID) else {
            Issue.record("the pre-provenance row should still load")
            return
        }
        #expect(upgraded.status == .complete)
        #expect(upgraded.durationS == 5)
        #expect(upgraded.sourceKind == nil, "NULL provenance reads as live")
        #expect(!upgraded.isFileImport)
        #expect(upgraded.sourceExt == nil)
        #expect(upgraded.fileSizeBytes == nil)

        guard let fileID = store.append(
            sentence: testSentence(0), sessionID: nil, metadata: fileMetadata()
        ) else {
            Issue.record("append into the upgraded database should succeed")
            return
        }
        let file = store.requireSummary(id: fileID)
        #expect(file?.sourceKind == .file)
        #expect(file?.name == "Lecture.mp3")
        #expect(file?.durationS == nil, "duration_ms stays NULL at insert")
    }
}

// MARK: - Batched append

/// The batch cases extend the file-import suite from their own extension
/// (the same suite, reusing its private fixtures), so both declarations
/// stay a readable size.
extension ArchiveStoreFileImportTests {

    /// Raw `sessions` row count — a rolled-back batch's orphan is invisible
    /// through the store's reads, so the table itself is where it shows.
    private func sessionRowCount(at location: URL) throws -> Int {
        let database = try SQLiteDatabase(path: location.path)
        let statement = try database.statement("SELECT COUNT(*) FROM sessions")
        _ = try statement.step()
        return statement.optionalInt(0) ?? -1
    }

    @Test("a batch with no session creates the row with provenance and persists every sentence")
    func batchCreatesRowAndPersistsAll() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }

        let batch = [
            testSentence(0, text: "一つ目"),
            testSentence(1, text: "二つ目", startS: 2, span: 1),
            testSentence(2, text: "三つ目", startS: 4, span: 1)
        ]
        guard let id = store.appendBatch(sentences: batch, sessionID: nil, metadata: fileMetadata()) else {
            Issue.record("batch append should succeed")
            return
        }

        guard let summary = store.requireSummary(id: id) else {
            Issue.record("batched session should load")
            return
        }
        #expect(summary.status == .recording)
        #expect(summary.sourceKind == .file)
        #expect(summary.sourceExt == "mp3")
        #expect(summary.fileSizeBytes == 12345)
        #expect(summary.name == "Lecture.mp3")
        #expect(summary.durationS == nil, "duration_ms stays NULL at insert")
        #expect(summary.sentenceCount == 3)

        let loaded = ((try? store.sessionResult(id: id).get()) ?? nil)
        #expect(loaded?.entries.map { entry in entry.sentence.index } == [0, 1, 2])
        #expect(loaded?.entries.map { entry in entry.sentence.text } == ["一つ目", "二つ目", "三つ目"])

        // A follow-up batch against the returned id appends in place.
        let followUp = store.appendBatch(
            sentences: [testSentence(3, text: "四つ目", startS: 6, span: 1)],
            sessionID: id, metadata: fileMetadata()
        )
        #expect(followUp == id)
        #expect(store.requireSummary(id: id)?.sentenceCount == 4)
        let reloaded = ((try? store.sessionResult(id: id).get()) ?? nil)
        #expect(reloaded?.entries.map { entry in entry.sentence.index } == [0, 1, 2, 3])
    }

    @Test("a batch whose index collides fails whole: no partial inserts, no orphan row")
    func batchFailureRollsBackWholeBatch() throws {
        let (location, cleanup) = makeLocation()
        defer { cleanup() }
        let store = ArchiveStore(location: location)

        let landed = [
            testSentence(0, text: "一つ目"),
            testSentence(1, text: "二つ目", startS: 2, span: 1),
            testSentence(2, text: "三つ目", startS: 4, span: 1)
        ]
        guard let id = store.appendBatch(sentences: landed, sessionID: nil, metadata: fileMetadata()) else {
            Issue.record("first batch should succeed")
            return
        }
        #expect(try sessionRowCount(at: location) == 1)

        // Index 1 already exists in this session: the conflicting second
        // sentence fails the batch, and the third-index sentence ahead of
        // it must not land either.
        let colliding = [
            testSentence(3, text: "四つ目", startS: 6, span: 1),
            testSentence(1, text: "衝突", startS: 2, span: 1)
        ]
        #expect(store.appendBatch(sentences: colliding, sessionID: id, metadata: fileMetadata()) == nil)
        #expect(store.requireSummary(id: id)?.sentenceCount == 3)
        let entries = ((try? store.sessionResult(id: id).get()) ?? nil)?.entries
        #expect(entries?.map { entry in entry.sentence.index } == [0, 1, 2])
        #expect(entries?.map { entry in entry.sentence.text } == ["一つ目", "二つ目", "三つ目"])

        // A self-colliding batch with no session leaves no orphan row.
        let selfColliding = [testSentence(0), testSentence(0)]
        #expect(store.appendBatch(sentences: selfColliding, sessionID: nil, metadata: fileMetadata()) == nil)
        #expect(try sessionRowCount(at: location) == 1)
    }

    @Test("an empty batch writes nothing: nil without a session, the id with one")
    func emptyBatchWritesNothing() throws {
        let (location, cleanup) = makeLocation()
        defer { cleanup() }
        let store = ArchiveStore(location: location)

        #expect(store.appendBatch(sentences: [], sessionID: nil, metadata: fileMetadata()) == nil)
        #expect(try sessionRowCount(at: location) == 0)
        #expect(store.requireSummaries().isEmpty)

        guard let id = store.appendBatch(
            sentences: [testSentence(0)], sessionID: nil, metadata: fileMetadata()
        ) else {
            Issue.record("seed batch should succeed")
            return
        }
        #expect(store.appendBatch(sentences: [], sessionID: id, metadata: fileMetadata()) == id)
        #expect(store.requireSummary(id: id)?.sentenceCount == 1)
        #expect(try sessionRowCount(at: location) == 1)
    }

    @Test("a batch against a degraded store fails")
    func batchOnDegradedStoreFails() {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore()
        defer { cleanup() }

        let batch = [testSentence(0), testSentence(1, startS: 2, span: 1)]
        #expect(store.appendBatch(sentences: batch, sessionID: nil, metadata: fileMetadata()) == nil)
    }
}
