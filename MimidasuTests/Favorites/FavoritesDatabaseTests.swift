import Foundation
@testable import Mimidasu
import Testing

/// The SQL boundary itself: the two guarantees the store's API cannot reach.
/// Through `FavoritesStore` an already-present headword never reaches the
/// insert, so the idempotent insert — the primary key doing the work — is only
/// observable here. Each test owns a private temp directory and removes it with
/// `defer`; the database creates its parent directories on open.
@Suite("FavoritesDatabase", Tier2Trait())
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
        let (location, cleanup) = makeStoreLocation(
            prefix: "mimidasu-favorites-db", filename: "favorites.sqlite"
        )
        return Fixture(
            location: location,
            database: FavoritesDatabase(location: location),
            cleanup: cleanup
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

    @Test("opening heals romaji by written form, including the matcha exception")
    func openHealsRomajiByWrittenForm() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }
        try fixture.database.insert(
            FavoriteWord(headword: "抹茶", reading: "まっちゃ", addedAt: 2000)
        )
        try fixture.database.insert(
            FavoriteWord(headword: "待っちゃ", reading: "まっちゃ", addedAt: 2001)
        )
        try stampStaleRomaji(location: fixture.location, headword: "抹茶", romaji: "maccha")
        try stampStaleRomaji(location: fixture.location, headword: "待っちゃ", romaji: "matcha")

        let reopened = FavoritesDatabase(location: fixture.location)

        #expect(try reopened.search("matcha").map(\.headword) == ["抹茶"])
        #expect(try reopened.search("maccha").map(\.headword) == ["待っちゃ"])
        #expect(
            try reopened.all().first { word in word.headword == "抹茶" }?.romaji == "matcha"
        )
        #expect(
            try reopened.all().first { word in word.headword == "待っちゃ" }?.romaji == "maccha"
        )
    }

    @Test("insert writes writing-qualified romaji into the search column")
    func insertPersistsRomajiByWrittenForm() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }

        try fixture.database.insert(
            FavoriteWord(headword: "抹茶", reading: "まっちゃ", addedAt: 2000)
        )
        try fixture.database.insert(
            FavoriteWord(headword: "待っちゃ", reading: "まっちゃ", addedAt: 2001)
        )

        #expect(try fixture.database.search("matcha").map(\.headword) == ["抹茶"])
        #expect(try fixture.database.search("maccha").map(\.headword) == ["待っちゃ"])
    }

    @Test("a heal the file refuses rolls back and still opens for use")
    func refusedHealStillOpens() throws {
        let fixture = makeDatabase()
        defer { fixture.cleanup() }
        try fixture.database.insert(Self.ko)
        try fixture.database.insert(FavoriteWord(headword: "聞く", reading: "きく", addedAt: 1001))
        try stampStaleRomaji(location: fixture.location, headword: "見る", romaji: "aaaa")
        try stampStaleRomaji(location: fixture.location, headword: "聞く", romaji: "bbbb")
        // A counting trigger that refuses whichever row's update comes
        // second — the heal's scan order is unspecified — faults the
        // heal mid-transaction the way a busy/full disk would: the
        // first row's healed UPDATE must roll back with it, which a
        // single-row fixture cannot prove.
        let raw = try SQLiteDatabase.writable(path: fixture.location.path)
        try raw.execute("CREATE TABLE heal_fault_counter (n INTEGER NOT NULL)")
        try raw.execute("INSERT INTO heal_fault_counter VALUES (0)")
        try raw.execute(
            "CREATE TRIGGER block_second_update BEFORE UPDATE OF romaji ON favorites "
                + "BEGIN UPDATE heal_fault_counter SET n = n + 1; "
                + "SELECT RAISE(ABORT, 'update refused') WHERE (SELECT n FROM heal_fault_counter) >= 2; END;"
        )

        let reopened = FavoritesDatabase(location: fixture.location)

        // Both rows still carry their stale spellings and neither healed
        // spelling answers search, and the feature opened anyway —
        // reads and writes work.
        #expect(try reopened.search("aaaa").map(\.headword) == ["見る"])
        #expect(try reopened.search("bbbb").map(\.headword) == ["聞く"])
        #expect(try reopened.search("miru").isEmpty)
        #expect(try reopened.search("kiku").isEmpty)
        #expect(try reopened.all().count == 2)
        try reopened.insert(FavoriteWord(headword: "読む", reading: "よむ", addedAt: 1002))
        #expect(try reopened.all().count == 3)

        // Positive control: with the refusal gone the same rows heal on
        // the next open, proving the heal above was attempted and refused
        // rather than skipped.
        try raw.execute("DROP TRIGGER block_second_update")
        let healed = FavoritesDatabase(location: fixture.location)
        #expect(try healed.search("miru").map(\.headword) == ["見る"])
        #expect(try healed.search("kiku").map(\.headword) == ["聞く"])
        #expect(try healed.search("aaaa").isEmpty)
        #expect(try healed.search("bbbb").isEmpty)
    }
}
