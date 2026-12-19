@testable import Mimidasu
import Testing

/// Whether this Mac can run the SQL the app emits at runtime, checked without
/// any runtime artifact: the resolved gloss index declaration and the archive
/// and favorites schemas all execute against throwaway in-memory databases.
/// Every assertion is a relation against what the host actually executed,
/// never a pinned version number — a floor Mac that rejects the pinned
/// tokenizer passes by choosing the fallback, not by skipping the check.
@Suite("Host compatibility", Tier2Trait())
struct HostCompatTests {

    private static let inMemoryDatabasePath = ":memory:"

    private static func openInMemoryDatabase() throws -> SQLiteDatabase {
        try SQLiteDatabase.writable(path: inMemoryDatabasePath)
    }

    // MARK: - Gloss index declaration

    @Test("the resolved gloss index declaration executes on this host")
    func resolvedGlossIndexExecutes() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        try database.execute(JMDictFTSIndex.createSQL)
    }

    @Test("the resolver maps each capability value to its own declaration", Tier0Trait())
    func resolverMapsCapabilityToDeclaration() {
        // The mapping is asserted on both branches, so the fallback is
        // exercised on every host — a resolver that hardcoded the pinned form
        // would fail here even where the pinned form executes.
        #expect(JMDictFTSIndex.createSQL(pinned: true) == JMDictFTSIndex.pinnedCreateSQL)
        #expect(JMDictFTSIndex.createSQL(pinned: false) == JMDictFTSIndex.fallbackCreateSQL)
        #expect(JMDictFTSIndex.pinnedCreateSQL != JMDictFTSIndex.fallbackCreateSQL)
    }

    @Test("the chosen declaration pins diacritic folding exactly when the host accepts the option")
    func chosenDeclarationMatchesCapability() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        let pinsDiacritics = JMDictFTSIndex.createSQL.contains("remove_diacritics")
        let executesPinned = (try? database.execute(JMDictFTSIndex.pinnedCreateSQL)) != nil

        #expect(pinsDiacritics == executesPinned)
        #expect(
            JMDictFTSIndex.createSQL
                == JMDictFTSIndex.createSQL(pinned: SQLiteDatabase.supportsTrigramDiacriticPin)
        )
    }

    @Test("the fallback declaration executes on this host")
    func fallbackDeclarationExecutes() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        try database.execute(JMDictFTSIndex.createSQL(pinned: false))
        #expect(SQLiteDatabase.accepts(JMDictFTSIndex.createSQL(pinned: false)))
    }

    @Test("the diacritic capability probe agrees with executing the pinned declaration")
    func diacriticProbeMatchesExecution() throws {
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        let executesPinned = (try? database.execute(JMDictFTSIndex.pinnedCreateSQL)) != nil

        #expect(SQLiteDatabase.supportsTrigramDiacriticPin == executesPinned)
    }

    @Test("index availability is the verdict on the declaration the build runs")
    func availabilityFollowsResolvedDeclaration() throws {
        // `isAvailable` probes `createSQL` by executing it; compare that
        // verdict against executing the resolved statement directly rather
        // than against the probe again.
        let database = try Self.openInMemoryDatabase()
        defer { database.close() }

        let executesResolved = (try? database.execute(JMDictFTSIndex.createSQL)) != nil

        #expect(JMDictFTSIndex.isAvailable == executesResolved)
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

    // MARK: - Linked library version

    @Test("the linked SQLite reports a non-empty library version")
    func libraryVersionIsNotEmpty() {
        #expect(!SQLiteDatabase.libraryVersion.isEmpty)
    }

    @Test("the linked SQLite reports a positive numeric library version")
    func libraryVersionNumberIsPositive() {
        #expect(SQLiteDatabase.libraryVersionNumber > 0)
    }

    @Test("the numeric library version matches the reported version string", Tier0Trait())
    func libraryVersionNumberMatchesVersionString() throws {
        let parts = SQLiteDatabase.libraryVersion
            .split(separator: ".")
            .compactMap { part in Int(part) }
        let major = try #require(parts.first)
        let minor = try #require(parts.dropFirst().first)
        let patch = parts.dropFirst(2).first ?? 0
        let encoded = major * 1_000_000 + minor * 1000 + patch

        #expect(SQLiteDatabase.libraryVersionNumber == encoded)
    }
}
