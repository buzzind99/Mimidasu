@testable import Mimidasu
import Testing

/// Whether this Mac can run the SQL the app emits at runtime, checked without
/// any runtime artifact: the archive and favorites schemas execute against
/// throwaway in-memory databases.
/// Every assertion is a relation against what the host actually executed,
/// never a pinned version number — a floor Mac that rejects the pinned
/// tokenizer passes by choosing the fallback, not by skipping the check.
@Suite("Host compatibility", Tier2Trait())
struct HostCompatTests {

    private static let inMemoryDatabasePath = ":memory:"

    private static func openInMemoryDatabase() throws -> SQLiteDatabase {
        try SQLiteDatabase.writable(path: inMemoryDatabasePath)
    }

    // MARK: - Application schemas

    @Test("the archive schema executes on an empty in-memory database", Tier0Trait())
    func archiveSchemaExecutes() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        try database.execute("PRAGMA foreign_keys = ON")
        for statement in ArchiveDatabase.schema {
            try database.execute(statement)
        }
    }

    @Test("the favorites schema executes on an empty in-memory database")
    func favoritesSchemaExecutes() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        for statement in FavoritesDatabase.schema {
            try database.execute(statement)
        }
    }

    // MARK: - Archive provenance columns

    /// The `sessions` shape created before provenance columns existed,
    /// hand-copied so the upgrade runs against the exact frozen table.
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

    private static let sentencesCreate = """
    CREATE TABLE sentences (
        session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        idx          INTEGER NOT NULL,
        start_s      REAL NOT NULL,
        end_s        REAL NOT NULL,
        lang         TEXT NOT NULL,
        transcript   TEXT NOT NULL,
        PRIMARY KEY (session_id, idx)
    )
    """

    private static func columnNames(of table: String, in database: SQLiteDatabase) throws -> [String] {
        let statement = try database.statement("PRAGMA table_info(\(table))")
        var names: [String] = []
        while try statement.step() {
            if let name = statement.optionalText(1) {
                names.append(name)
            }
        }
        return names
    }

    @Test("a fresh archive schema carries the provenance columns")
    func freshArchiveSchemaCarriesProvenanceColumns() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        try database.execute("PRAGMA foreign_keys = ON")
        for statement in ArchiveDatabase.schema {
            try database.execute(statement)
        }

        let columns = try Self.columnNames(of: "sessions", in: database)
        #expect(columns.contains("source_kind"))
        #expect(columns.contains("source_ext"))
        #expect(columns.contains("file_size_bytes"))
    }

    @Test("the provenance migration upgrades an old-shape table, idempotently", Tier0Trait())
    func provenanceMigrationUpgradesOldShape() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        try database.execute(Self.oldSessionsCreate)
        try database.execute(Self.sentencesCreate)
        try database.execute(
            "INSERT INTO sessions (status, started_at, paused_ms, target_lang, model, chunk_ms, saved) "
                + "VALUES ('complete', 1000, 0, 'en', 'test-model', 160, 0)"
        )
        let oldRowID = database.lastInsertRowID()

        try ArchiveDatabase.addMissingProvenanceColumns(database)
        // A second open's pass finds every column present and adds none.
        try ArchiveDatabase.addMissingProvenanceColumns(database)

        let columns = try Self.columnNames(of: "sessions", in: database)
        #expect(columns.contains("source_kind"))
        #expect(columns.contains("source_ext"))
        #expect(columns.contains("file_size_bytes"))

        // The pre-existing row carries NULL provenance.
        let probe = try database.statement("SELECT source_kind FROM sessions WHERE id = :id")
        probe.bind(Int(oldRowID), at: 1)
        #expect(try probe.step())
        #expect(probe.optionalText(0) == nil)

        // A provenance-carrying insert now executes and reads back.
        try database.execute(
            "INSERT INTO sessions (status, started_at, paused_ms, target_lang, model, chunk_ms, saved, "
                + "name, source_kind, source_ext, file_size_bytes) "
                + "VALUES ('complete', 2000, 0, 'en', 'test-model', 160, 0, "
                + "'Lecture.mp3', 'file', 'mp3', 12345)"
        )
        let fileRow = try database.statement(
            "SELECT source_kind, source_ext, file_size_bytes FROM sessions WHERE id = :id"
        )
        fileRow.bind(Int(database.lastInsertRowID()), at: 1)
        #expect(try fileRow.step())
        #expect(fileRow.optionalText(0) == "file")
        #expect(fileRow.optionalText(1) == "mp3")
        #expect(fileRow.optionalInt(2) == 12345)
    }

    @Test("pre-provenance SQL still executes against a migrated database")
    func oldBinarySQLRunsAgainstMigratedDatabase() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        try database.execute(Self.oldSessionsCreate)
        try database.execute(Self.sentencesCreate)
        try ArchiveDatabase.addMissingProvenanceColumns(database)

        // Rows a provenance-aware build wrote: three file imports.
        for startedAt in [1000, 2000, 3000] {
            try database.execute(
                "INSERT INTO sessions (status, started_at, paused_ms, saved, source_kind) "
                    + "VALUES ('complete', \(startedAt), 0, 0, 'file')"
            )
        }
        // One live row written with the old explicit column list.
        try database.execute(
            "INSERT INTO sessions (status, started_at, paused_ms, target_lang, model, chunk_ms, saved) "
                + "VALUES ('complete', 4000, 0, 'en', 'test-model', 160, 0)"
        )
        let liveRowID = database.lastInsertRowID()

        // The old read projection (no provenance columns) prepares and runs.
        let oldRead = try database.statement("""
        SELECT s.id, s.status, s.saved, s.started_at, s.ended_at, s.duration_ms,
               s.target_lang, s.model, s.chunk_ms, s.name, s.paused_ms,
               (SELECT COUNT(*) FROM sentences WHERE session_id = s.id),
               (SELECT transcript FROM sentences WHERE session_id = s.id ORDER BY idx ASC LIMIT 1)
        FROM sessions s WHERE s.status != 'recording' ORDER BY s.started_at DESC, s.id DESC
        """)
        var readCount = 0
        while try oldRead.step() {
            readCount += 1
        }
        #expect(readCount == 4)

        // The old recents cap knows no kinds: keeping one evicts the file
        // rows too. That downgrade loss is the documented behavior — this
        // pins the SQL executing, and exactly what it does.
        try database.execute("""
        DELETE FROM sessions WHERE saved = 0 AND status != 'recording'
        AND id NOT IN (
            SELECT id FROM sessions WHERE saved = 0 AND status != 'recording'
            ORDER BY started_at DESC, id DESC LIMIT 1)
        """)
        let survivor = try database.statement("SELECT id FROM sessions")
        #expect(try survivor.step())
        #expect(survivor.optionalInt(0) == Int(liveRowID))
        #expect(try survivor.step() == false, "only the newest live row survives the old cap")
    }
}
