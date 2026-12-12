import Foundation
@testable import Mimidasu
import Testing

/// The SQL boundary itself: the two guarantees the store's API cannot reach.
/// Through `FavoritesStore` an already-present headword never reaches the
/// insert, so the idempotent insert — the primary key doing the work — is only
/// observable here. Each test owns a private temp directory and removes it with
/// `defer`; the database creates its parent directories on open.
@Suite("FavoritesDatabase")
struct FavoritesDatabaseTests {

    private static let ko = FavoriteWord(
        headword: "見る", reading: "みる", addedAt: 1000
    )

    private struct Fixture {
        let location: URL
        let database: FavoritesDatabase
        let cleanup: () -> Void
    }

    /// Writes a romaji spelling straight into the column through a raw
    /// handle, the way a file written at star time by an older build
    /// would carry it — bypassing `insert`, which binds the derived value.
    private func stampStaleRomaji(location: URL, headword: String, romaji: String) throws {
        let raw = try SQLiteDatabase.writable(path: location.path)
        let statement = try raw.statement(
            "UPDATE favorites SET romaji = :romaji WHERE headword = :headword"
        )
        statement.bind(romaji, at: 1)
        statement.bind(headword, at: 2)
        _ = try statement.step()
    }

    private func makeDatabase() -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-favorites-db-\(UUID().uuidString)", isDirectory: true)
        let location = root.appendingPathComponent("favorites.sqlite")
        return Fixture(
            location: location,
            database: FavoritesDatabase(location: location),
            cleanup: { try? FileManager.default.removeItem(at: root) }
        )
    }

    @Test("inserting a starred headword again leaves one row")
    func insertIsIdempotent() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }

        try fixture.database.insert(Self.ko)
        try fixture.database.insert(Self.ko)

        #expect(try fixture.database.all().count == 1)
    }

    @Test("a delete of a spelling the row does not carry removes nothing")
    func deleteMatchesStoredSpelling() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }
        try fixture.database.insert(Self.ko)

        try fixture.database.delete(headword: "みる")

        #expect(try fixture.database.all().count == 1)
    }

    @Test("a database that cannot be opened degrades every operation")
    func unopenableLocationDegrades() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-favorites-blocked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appendingPathComponent("blocked.sqlite")
        try Data().write(to: blocked)

        let database = FavoritesDatabase(location: blocked.appendingPathComponent("nested.sqlite"))

        let error = #expect(throws: FavoritesDatabase.Error.degraded) {
            try database.all()
        }
        #expect(error == .degraded)
    }

    @Test("an explicitly degraded database fails every operation")
    func explicitDegradeIsTerminal() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }
        try fixture.database.insert(Self.ko)

        fixture.database.degrade()

        let read = #expect(throws: FavoritesDatabase.Error.degraded) {
            try fixture.database.all()
        }
        #expect(read == .degraded)
        let write = #expect(throws: FavoritesDatabase.Error.degraded) {
            try fixture.database.insert(Self.ko)
        }
        #expect(write == .degraded)
    }

    @Test("an operation the file refuses degrades once, and the next one works")
    func refusedOperationDegradesOnce() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }
        try fixture.database.insert(Self.ko)
        // A second connection holding an exclusive transaction faults the
        // database's next operation immediately — the shape a busy disk or a
        // competing writer produces, and the one a fixture can produce.
        let blocker = try SQLiteDatabase.writable(path: fixture.location.path)
        try blocker.execute("BEGIN EXCLUSIVE")

        let refused = #expect(throws: FavoritesDatabase.Error.degraded) {
            try fixture.database.all()
        }
        #expect(refused == .degraded)

        try blocker.execute("ROLLBACK")
        #expect(try fixture.database.all().count == 1)
    }

    @Test("opening rewrites stored romaji from the reading, greetings included")
    func openHealsStoredRomaji() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }
        try fixture.database.insert(
            FavoriteWord(headword: "あっ", reading: "あっ", addedAt: 2000)
        )
        try fixture.database.insert(
            FavoriteWord(headword: "今日は", reading: "こんにちは", addedAt: 2001)
        )
        try fixture.database.insert(
            FavoriteWord(headword: "50%", reading: nil, addedAt: 2002)
        )
        // Stamp the spellings an older converter captured at star time,
        // straight into the column.
        try stampStaleRomaji(location: fixture.location, headword: "あっ", romaji: "atsu")
        try stampStaleRomaji(location: fixture.location, headword: "今日は", romaji: "konnichiha")
        try stampStaleRomaji(location: fixture.location, headword: "50%", romaji: "stale")

        let reopened = FavoritesDatabase(location: fixture.location)

        // Search reads the column, so finding the healed spelling — and
        // no longer finding the stale one — is the heal observed where
        // it matters; the row's computed romaji agrees.
        #expect(try reopened.search("a'").map(\.headword) == ["あっ"])
        #expect(try reopened.search("a'").first?.romaji == "a'")
        #expect(try reopened.search("atsu").isEmpty)
        #expect(try reopened.search("konnichiwa").map(\.headword) == ["今日は"])
        #expect(try reopened.search("konnichiha").isEmpty)
        // A row with no reading derives nothing: its stale spelling
        // heals away rather than answering a search.
        #expect(try reopened.search("stale").isEmpty)
        #expect(try reopened.all().first { word in word.headword == "50%" }?.romaji == nil)
    }
}
