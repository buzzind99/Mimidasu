import Foundation
@testable import Mimidasu
import Testing

/// Whether this Mac can run the SQL the app emits at runtime, checked without
/// any runtime artifact: the resolved gloss index declaration and the archive
/// and favorites schemas all execute against throwaway in-memory databases.
/// Every assertion is a relation against what the host actually executed,
/// never a pinned version number — a floor Mac that rejects the pinned
/// tokenizer passes by choosing the fallback, not by skipping the check.
@Suite("Host compatibility")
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

    @Test("the resolver maps each capability value to its own declaration")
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

    @Test("the archive schema executes on an empty in-memory database")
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

    // MARK: - Linked library version

    @Test("the linked SQLite reports a non-empty library version")
    func libraryVersionIsNotEmpty() {
        #expect(!SQLiteDatabase.libraryVersion.isEmpty)
    }

    @Test("the linked SQLite reports a positive numeric library version")
    func libraryVersionNumberIsPositive() {
        #expect(SQLiteDatabase.libraryVersionNumber > 0)
    }

    @Test("the numeric library version matches the reported version string")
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
