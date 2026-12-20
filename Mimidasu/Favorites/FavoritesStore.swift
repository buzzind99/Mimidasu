import Foundation
import Observation
import OSLog

private let favoritesLog = Logger(subsystem: "mimidasu.app", category: "favorites")

/// The user's starred words, and the render-path answer to "is this segment a
/// favorite?".
///
/// One publication: every mutation builds the next rows and identity and hands
/// them to `publish`, which assigns one immutable `snapshot`. Store readers
/// observe that snapshot; there is no parallel state to keep in step.
///
/// `snapshot.rows` and `search` are durable — the file is the record and the
/// SQL owns ordering and filtering. `snapshot.identity` is the in-memory
/// Favorite identity probed by the transcript twice per segment per re-diff; it
/// must never touch SQLite. Load and removal rebuild it from the rows while
/// each add folds one row in, which is otherwise invisible: a stale identity
/// means a word simply never lights up.
@Observable
@MainActor
final class FavoritesStore {
    /// Hard cap on the list. The next star past it is refused with a visible
    /// warning — nothing is ever silently evicted, because an evicted word is
    /// worse than a refused one.
    static let limit = 8192

    /// The one publication: rows, their derived identity, and whether the file
    /// could be read. Every mutation assigns this exactly once through
    /// `publish`; `@Observable` tracks this property as the store's sole
    /// observation surface.
    private(set) var snapshot = FavoritesSnapshot.empty

    /// Favorites are authored user data that must survive a clean, so they
    /// live in Application Support in **both** configurations — unlike the
    /// prepared dictionary artifacts, which are derived and belong in the
    /// gitignored `build/` in debug. Debug and release still resolve to
    /// different files: only release is sandboxed.
    static var defaultLocation: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Mimidasu/favorites.sqlite")
    }

    private let database: FavoritesDatabase

    /// Opens the database, deletes the legacy empty-headword rows out of the
    /// file, and loads the word rows synchronously, building the identity from
    /// them: ~`limit` short rows parse well under a millisecond.
    /// The load still drops empty headwords from memory — belt-and-braces for
    /// a row an older or parallel process writes underneath the store after
    /// the sweep.
    /// `location` is the whole test-isolation seam — the default is the real
    /// production file, so a test that forgets to inject one writes to the
    /// developer's own vocabulary.
    ///
    /// A failed load degrades the database terminally. The store's contract is
    /// that memory mirrors the file, and a transient fault on the very first
    /// read would break exactly that: membership would be answered from empty
    /// memory while the handle went on serving a file the store can no longer
    /// see. Degraded, every mutation that reaches the file fails into the
    /// `.failed` paths instead; `remove` answers `.removed` at its membership
    /// guard first, because a degraded store holds no favorites to remove.
    /// The sweep is best-effort by contrast: a failed sweep only logs,
    /// because the load filter and the search filter still drop empty
    /// headwords from memory.
    init(location: URL = FavoritesStore.defaultLocation) {
        let database = FavoritesDatabase(location: location)
        self.database = database
        do {
            try database.deleteEmptyHeadwords()
        } catch {
            favoritesLog.error("favorites: ghost-row sweep skipped: \(error, privacy: .public)")
        }
        do {
            let loaded = try database.all().filter { word in !word.headword.isEmpty }
            snapshot = FavoritesSnapshot(
                rows: loaded,
                identity: FavoriteIdentity(words: loaded),
                availability: .available
            )
        } catch {
            favoritesLog.error("favorites: load failed, degrading: \(error, privacy: .public)")
            database.degrade()
            snapshot = .unavailable
        }
    }

    /// The one mutation point: builds the next snapshot from the rows, their
    /// identity, and the availability that holds for both, so a caller cannot
    /// publish one without the other.
    private func publish(
        rows: [FavoriteWord],
        identity: FavoriteIdentity,
        availability: FavoritesAvailability
    ) {
        snapshot = FavoritesSnapshot(rows: rows, identity: identity, availability: availability)
    }

    var isFull: Bool {
        snapshot.count >= Self.limit
    }

    func isFavorite(headword: String?) -> Bool {
        snapshot.identity.isFavorite(headword: headword)
    }

    /// The render-path probe over the current identity.
    func matches(segment: ReadingSegment) -> Bool {
        snapshot.identity.matches(segment)
    }

    /// Stars the word. The one add path: a word that is already a favorite
    /// reports `.unchanged` without touching the file, and a store that cannot
    /// read its file fails before writing. The cap is checked against the
    /// published count on the main actor, so it is race-free without a
    /// transaction.
    @discardableResult
    func add(_ word: FavoriteWord) -> FavoriteToggle {
        guard !word.headword.isEmpty, snapshot.isAvailable else { return .failed }
        guard !snapshot.identity.isFavorite(headword: word.headword) else { return .unchanged }
        guard !isFull else { return .limitReached }
        do {
            try database.insert(word)
        } catch {
            return .failed
        }
        // The position the file would give the row — `added_at DESC,
        // headword ASC` under BINARY collation. The window renders
        // `snapshot.rows` directly, so an off-order insert would reshuffle
        // under the user on the next launch's reload. The tiebreak compares
        // UTF-8 bytes, which is what BINARY means; Swift's canonical ordering
        // can disagree.
        let index = snapshot.rows.firstIndex { element in
            element.addedAt < word.addedAt
                || (element.addedAt == word.addedAt
                    && word.headword.utf8.lexicographicallyPrecedes(element.headword.utf8))
        } ?? snapshot.rows.count
        var rows = snapshot.rows
        rows.insert(word, at: index)
        var updated = snapshot.identity
        updated.insert(word)
        publish(rows: rows, identity: updated, availability: .available)
        return .added
    }

    /// Removes by the spellings the rows were *stored* under, while membership
    /// is probed by the normalized form — the two are different questions, and
    /// the file has to answer the delete in its own terms. A row stored as
    /// `ｺｰﾋｰ` and removed as `コーヒー` is the same word, but `DELETE` matches
    /// the stored text exactly: deleting by the requested spelling would match
    /// no row, clear the memory, and let the favorite reappear on the next
    /// launch.
    @discardableResult
    func remove(headword: String) -> FavoriteToggle {
        let key = ReadingAlignment.compatibilityComposed(headword)
        guard snapshot.identity.keys.contains(key) else { return .removed }
        // Non-empty: the identity holds a key only because a loaded row
        // normalizes to it.
        let doomed = snapshot.rows.filter { word in ReadingAlignment.compatibilityComposed(word.headword) == key }
        do {
            // One delete per row rather than one statement: the spellings are
            // only known from memory. If a later delete fails the file has lost
            // the rows committed before it while memory still lists them — which
            // heals on the next press, because membership is answered from
            // memory and deleting an already-deleted row is a no-op. Wrapping
            // the loop in a transaction would close the window;
            // `SQLiteDatabase.transaction` exists on the shared SQLite type
            // and is used by this database's own healing path, but the
            // favorites database exposes no transaction passthrough, so this
            // loop runs without one.
            for word in doomed {
                try database.delete(headword: word.headword)
            }
        } catch {
            return .failed
        }
        // Rebuilt rather than key-by-key: two favorites can share a reading
        // (有難う and ありがとう both read the same), and dropping the removed
        // row's key alone would strand the survivor's highlight.
        let remaining = snapshot.rows.filter { word in ReadingAlignment.compatibilityComposed(word.headword) != key }
        publish(
            rows: remaining,
            identity: FavoriteIdentity(words: remaining),
            availability: snapshot.availability
        )
        return .removed
    }

    /// Filtering and ordering stay the database's job, so they stay testable
    /// against a real file. A transient fault reads as no match. Empty-headword
    /// rows are dropped from the answer: the load deletes them from the file,
    /// but a row an older or parallel process writes underneath the store
    /// afterwards must not surface as an empty card.
    func search(_ query: String) -> [FavoriteWord] {
        let matches = (try? database.search(query)) ?? []
        return matches.filter { word in !word.headword.isEmpty }
    }
}
