import Foundation
@testable import Mimidasu
import Testing

/// The atomic append: one transaction spans the `recording` session row and
/// the first sentence, so a fault between the two inserts leaves neither. The
/// transaction primitive is exercised on its own first, then the archive's
/// append through a trigger that aborts the sentence insert. Every test that
/// owns its own fixture directory removes it with `defer`; the store success
/// case uses the shared isolated-archive fixture.
@Suite("ArchiveAtomicAppend")
struct ArchiveAtomicAppendTests {

    /// A fault the test body raises itself — no SQLite error involved, so the
    /// rethrow is the only source of this value.
    private enum InjectFault: Error, Equatable {
        case injected
    }

    /// One private temp root and the database path inside it. The directory is
    /// created here because `SQLiteDatabase.writable` does not create parents.
    private struct Fixture {
        let location: URL
        let cleanup: () -> Void
    }

    private func makeFixture() -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-atomic-append-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Fixture(
            location: root.appendingPathComponent("probe.sqlite"),
            cleanup: { try? FileManager.default.removeItem(at: root) }
        )
    }

    private func sentence(_ index: Int, text: String = "こんにちは") -> Sentence {
        Sentence(index: index, startS: 0, endS: 1.5, lang: "ja", text: text)
    }

    private func metadata() -> SessionMetadata {
        SessionMetadata(
            startedAt: Date(timeIntervalSince1970: 1_000_000),
            sourceLang: "ja",
            targetLang: "en",
            model: "test-model",
            chunkMS: 160
        )
    }

    /// Reads one integer column through a fresh connection, so the assertion
    /// sees only what the file committed rather than the writer's cursor state.
    private func column(at location: URL, sql: String) throws -> [Int] {
        let database = try SQLiteDatabase(path: location.path)
        defer { database.close() }
        let statement = try database.statement(sql)
        var values: [Int] = []
        while try statement.step() {
            values.append(statement.requiredInt(0))
        }
        return values
    }

    private func countRows(at location: URL, table: String) throws -> Int {
        let counts = try column(at: location, sql: "SELECT COUNT(*) FROM \(table)")
        return counts.first ?? -1
    }

    /// Aborts the sentence insert from inside SQLite, leaving the session
    /// insert that precedes it in the same transaction already written. The
    /// trigger only fires once the session row exists, so the test cannot
    /// pass on a shallower path where the first statement never ran.
    private func injectSentenceFault(at location: URL) throws {
        let connection = try SQLiteDatabase.writable(path: location.path)
        defer { connection.close() }
        try connection.execute(
            "CREATE TRIGGER inject_fault BEFORE INSERT ON sentences "
                + "WHEN (SELECT COUNT(*) FROM sessions) = 1 "
                + "BEGIN SELECT RAISE(ABORT, 'injected'); END"
        )
    }

    private func removeSentenceFault(at location: URL) throws {
        let connection = try SQLiteDatabase.writable(path: location.path)
        defer { connection.close() }
        try connection.execute("DROP TRIGGER inject_fault")
    }

    // MARK: - The transaction primitive

    @Test("a transaction commits when its body returns")
    func transactionCommits() throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let database = try SQLiteDatabase.writable(path: fixture.location.path)
        defer { database.close() }
        try database.execute("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, value TEXT NOT NULL)")

        try database.transaction {
            try database.execute("INSERT INTO t (value) VALUES ('kept')")
        }

        #expect(try countRows(at: fixture.location, table: "t") == 1, "a fresh connection sees the commit")
    }

    @Test("a transaction that throws rolls the body back and rethrows the body's error")
    func transactionRollsBackOnThrow() throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let database = try SQLiteDatabase.writable(path: fixture.location.path)
        defer { database.close() }
        try database.execute("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, value TEXT NOT NULL)")

        let thrown = #expect(throws: InjectFault.injected) {
            try database.transaction {
                try database.execute("INSERT INTO t (value) VALUES ('dropped')")
                throw InjectFault.injected
            }
        }

        #expect(thrown == .injected, "the body's error survives, not the rollback's")
        #expect(try countRows(at: fixture.location, table: "t") == 0, "the body's insert never reached the file")
    }

    @Test("a transaction after a rolled-back one commits, so the connection is not left mid-transaction")
    func connectionStartsCleanAfterRollback() throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let database = try SQLiteDatabase.writable(path: fixture.location.path)
        defer { database.close() }
        try database.execute("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, value TEXT NOT NULL)")

        _ = try? database.transaction {
            try database.execute("INSERT INTO t (value) VALUES ('dropped')")
            throw InjectFault.injected
        }
        try database.transaction {
            try database.execute("INSERT INTO t (value) VALUES ('kept')")
        }

        #expect(try countRows(at: fixture.location, table: "t") == 1, "only the second transaction's row landed")
    }

    // MARK: - Store success path

    @Test("the first store append returns an id and lands the recording row with its sentence")
    func storeAppendLandsSessionWithSentence() throws {
        let store = isolatedArchive()

        let id = try #require(
            store.append(sentence: sentence(0, text: "こんにちは"), sessionID: nil, metadata: metadata())
        )

        let summary = try #require((try? store.summaryResult(id: id).get()) ?? nil)
        #expect(summary.status == .recording)
        #expect(summary.sentenceCount == 1)
        #expect(((try? store.sessionResult(id: id).get()) ?? nil)?.entries.map { entry in entry.sentence.text } == ["こんにちは"])
    }

    // MARK: - Atomicity across the two statements

    @Test("a fault between the session insert and the sentence insert leaves neither row")
    func injectedSentenceFaultLeavesNoSession() throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let database = ArchiveDatabase(location: fixture.location)
        try injectSentenceFault(at: fixture.location)

        let thrown = #expect(throws: ArchiveDatabase.Error.degraded) {
            _ = try database.append(sentence: sentence(0), sessionID: nil, metadata: metadata())
        }

        #expect(thrown == .degraded)
        #expect(try countRows(at: fixture.location, table: "sessions") == 0, "the recording row rolled back with the fault")
        #expect(try countRows(at: fixture.location, table: "sentences") == 0)
    }

    @Test("without the injected fault the same append creates exactly one session and one sentence")
    func appendWithoutFaultLandsBothRows() throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let database = ArchiveDatabase(location: fixture.location)

        let id = try database.append(sentence: sentence(0), sessionID: nil, metadata: metadata())

        #expect(id > 0)
        #expect(try countRows(at: fixture.location, table: "sessions") == 1)
        #expect(try countRows(at: fixture.location, table: "sentences") == 1)
    }

    @Test("a failed append leaves the connection outside a transaction, so the next append lands")
    func appendRecoversAfterInjectedFault() throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let database = ArchiveDatabase(location: fixture.location)
        try injectSentenceFault(at: fixture.location)
        #expect(throws: ArchiveDatabase.Error.degraded) {
            _ = try database.append(sentence: sentence(0), sessionID: nil, metadata: metadata())
        }
        try removeSentenceFault(at: fixture.location)

        let id = try database.append(sentence: sentence(0), sessionID: nil, metadata: metadata())

        #expect(id > 0)
        #expect(try countRows(at: fixture.location, table: "sessions") == 1, "only the later append's row exists")
        #expect(try countRows(at: fixture.location, table: "sentences") == 1)
        #expect(database.isDegraded == false, "a transient fault is not terminal")
    }
}
