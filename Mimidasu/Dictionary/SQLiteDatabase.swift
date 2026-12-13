import SQLite3

/// `SQLITE_TRANSIENT` — SQLite's destructor constant is not exposed to Swift
/// directly; -1 instructs SQLite to copy the bound string immediately.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A SQLite connection owning a prepared-statement cache — the only type in
/// the app that imports SQLite3. Engines drive it through `statement(_:)`
/// and the row accessors on `Statement`, so the raw C handle never escapes.
///
/// Thread-safety is the caller's concern: `JMDictLookup`, `FavoritesDatabase`,
/// `DictionarySearchEngine`, and `ArchiveDatabase` each serialize access under
/// their own mutex, matching the single-handle lifetime they manage. The
/// `@unchecked Sendable` records exactly that contract — the handle and the
/// statement cache may only be touched from the caller's locked scope.
final class SQLiteDatabase: @unchecked Sendable {
    enum Error: Swift.Error, Equatable {
        /// No handle could be created (an unopenable path).
        case unavailable
        /// SQLite reported an error code and message.
        case sqlite(code: Int32, message: String)
    }

    /// A prepared statement in a database's cache. Borrowed for one statement
    /// at a time; a repeat request resets the prior step and bindings.
    final class Statement {
        private let handle: OpaquePointer
        private let database: OpaquePointer

        fileprivate init(_ handle: OpaquePointer, database: OpaquePointer) {
            self.handle = handle
            self.database = database
        }

        /// Binds a string at the 1-based parameter `index`.
        func bind(_ value: String, at index: Int32) {
            sqlite3_bind_text(handle, index, value, -1, sqliteTransient)
        }

        /// Binds an integer at the 1-based parameter `index`.
        func bind(_ value: Int, at index: Int32) {
            sqlite3_bind_int64(handle, index, Int64(value))
        }

        /// Binds a double at the 1-based parameter `index` (REAL columns).
        func bind(_ value: Double, at index: Int32) {
            sqlite3_bind_double(handle, index, value)
        }

        /// Advances the statement: true on a row, false once done.
        func step() throws(Error) -> Bool {
            switch sqlite3_step(handle) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw SQLiteDatabase.error(database)
            }
        }

        /// The 0-based column as text, or nil when NULL.
        func optionalText(_ index: Int32) -> String? {
            guard let cString = sqlite3_column_text(handle, index) else { return nil }
            return String(cString: cString)
        }

        /// The 0-based column as an integer, or nil when NULL.
        func optionalInt(_ index: Int32) -> Int? {
            guard sqlite3_column_type(handle, index) != SQLITE_NULL else { return nil }
            return Int(sqlite3_column_int64(handle, index))
        }

        /// The 0-based column as a non-optional integer (a NOT NULL column).
        func requiredInt(_ index: Int32) -> Int {
            Int(sqlite3_column_int64(handle, index))
        }

        /// The 0-based column as a non-optional double (a NOT NULL REAL column).
        func requiredDouble(_ index: Int32) -> Double {
            sqlite3_column_double(handle, index)
        }

        /// The 0-based column as a Bool (nonzero = true).
        func bool(_ index: Int32) -> Bool {
            sqlite3_column_int(handle, index) != 0
        }
    }

    private let handle: OpaquePointer
    private var preparedStatements: [String: OpaquePointer] = [:]
    private var isClosed = false

    /// The only initializer that can carry write capability. Private so no
    /// caller can pass flags — a defaulted `init(path:access:)` would put
    /// `READWRITE` one keystroke away from the dictionary's call site.
    private init(opening path: String, flags: Int32) throws(Error) {
        var opened: OpaquePointer?
        guard sqlite3_open_v2(path, &opened, flags, nil) == SQLITE_OK,
              let opened
        else {
            let failure: Error = opened.map(Self.error) ?? .unavailable
            sqlite3_close_v2(opened)
            throw failure
        }
        handle = opened
    }

    /// Read-only. The dictionary's entry point — and every existing call
    /// site's. `query_only` is a second, independent lock: SQLite defines it
    /// as blocking all changes to database files regardless of the open
    /// flags, so a write against a prepared dictionary fails at the engine
    /// even if the flags were ever wrong.
    convenience init(path: String) throws(Error) {
        try self.init(opening: path, flags: SQLITE_OPEN_READONLY)
        do {
            try execute("PRAGMA query_only = 1")
        } catch {
            close()
            throw error
        }
    }

    /// The only route to a writable handle.
    ///
    /// Favorites own their database and write to it freely. The prepared
    /// dictionary is different: **never** open the promoted copy this way. The
    /// sanctioned writer is `JMDictFTSIndex.build`, and only against the
    /// staged file inside `DictionaryStore.prepareArtifact`'s temp directory —
    /// a throwaway copy that is discarded on any failure and promoted only
    /// after it passes its smoke check. Writing to the promoted path instead
    /// would mutate the artifact the app reads concurrently, and would do it
    /// with no staging window to fail safely in. (The ingestion script writes
    /// the case-headword index outside the app entirely; test fixtures write
    /// throwaway copies only.)
    static func writable(path: String) throws(Error) -> SQLiteDatabase {
        try SQLiteDatabase(opening: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
    }

    deinit {
        close()
    }

    /// Opens the database at `path` read-only for one probe, hands it to
    /// `body`, and closes it — false when the path cannot be opened at all.
    /// The one open–defer-close skeleton behind the per-path capability
    /// probes (`JMDictFTSIndex`, `PreparedJMDict` adoption): a probe that
    /// cannot open is a negative answer, never a throw.
    static func probe(path: String, _ body: (SQLiteDatabase) -> Bool) -> Bool {
        guard let database = try? SQLiteDatabase(path: path) else { return false }
        defer { database.close() }
        return body(database)
    }

    /// Returns the cached statement for `sql`, resetting any prior step and
    /// bindings; compiles it on first use (`sqlite3_prepare_v2` dominates a
    /// repeat query's cost). Callers fully consume each statement before
    /// returning, so reuse is safe. Use after `close()` throws rather than
    /// preparing against the freed connection.
    func statement(_ sql: String) throws(Error) -> Statement {
        guard !isClosed else {
            throw .sqlite(code: SQLITE_MISUSE, message: "statement after close")
        }
        if let cached = preparedStatements[sql] {
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
            return Statement(cached, database: handle)
        }
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK,
              let prepared
        else {
            throw Self.error(handle)
        }
        preparedStatements[sql] = prepared
        return Statement(prepared, database: handle)
    }

    /// Runs one statement that binds nothing (DDL, or a constant `PRAGMA`):
    /// prepare, step once, discard the row cursor. A step that reports no
    /// row is `SQLITE_DONE`, which for a write is success.
    func execute(_ sql: String) throws(Error) {
        let prepared = try statement(sql)
        _ = try prepared.step()
    }

    /// Runs `body` inside one SQLite transaction: `BEGIN IMMEDIATE`, the
    /// body, then `COMMIT`. A body that throws is rolled back instead and its
    /// original error rethrown, so a caller sees the cause of the failed
    /// operation rather than a rollback's own error.
    ///
    /// The handle starts clean after the normal and body-throw paths. The one
    /// exception is a rollback that itself fails (an I/O-class fault) after a
    /// failed commit: that failure is swallowed so the body's own error
    /// survives, and the handle can be left inside the transaction — later
    /// operations then fail on `BEGIN IMMEDIATE` instead of starting clean.
    ///
    /// `IMMEDIATE` takes the write lock at `BEGIN`, so contention fails before
    /// any statement in the body lands instead of midway through it. Nested
    /// calls are unsupported: the inner `BEGIN IMMEDIATE` throws and this
    /// method's catch then rolls back the connection's current transaction, so
    /// a nested call would abort its caller's transaction too. Keep the same
    /// one-operation-at-a-time contract as every other method here.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            // Covers both a failed body (nothing may land) and a failed
            // COMMIT, which can leave the transaction open: roll back whatever
            // state remains, swallowing a rollback failure (the caller's error
            // is the one that explains the failed operation), then rethrow.
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// The rowid of the most recently successful INSERT on this connection.
    /// Callers run under the database's own lock, so no other writer on this
    /// handle can interleave between the insert and this read.
    func lastInsertRowID() -> Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    /// Finalizes every cached statement and closes the handle. Idempotent, so
    /// an explicit close followed by deinit is safe.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        for statement in preparedStatements.values {
            sqlite3_finalize(statement)
        }
        preparedStatements.removeAll()
        sqlite3_close_v2(handle)
    }

    private static func error(_ db: OpaquePointer) -> Error {
        .sqlite(
            code: sqlite3_errcode(db),
            message: String(cString: sqlite3_errmsg(db))
        )
    }
}

extension SQLiteDatabase {
    /// The SQLite library string the app is linked against, e.g. `3.54.0`.
    ///
    /// Read from SQLite itself, not from the host's `Info.plist` or a build
    /// constant: the library that parses a statement is the only authority on
    /// what that statement may contain.
    static let libraryVersion = String(cString: sqlite3_libversion())

    /// `libraryVersion` in SQLite's numeric form (`3_054_000` for `3.54.0`),
    /// for comparisons that need an ordering rather than a display string.
    static let libraryVersionNumber = sqlite3_libversion_number()

    /// The trigram tokenizer clause the gloss index runs with when the linked
    /// SQLite accepts its second option.
    static let trigramTokenizerPinned = "trigram case_sensitive 0 remove_diacritics 0"

    /// The same clause without `remove_diacritics`.
    ///
    /// The trigram tokenizer gained that option in SQLite 3.45.0
    /// (2024-01-15); older releases reject the whole `CREATE VIRTUAL TABLE`
    /// with SQLite's generic `error in tokenizer constructor`. Omitting the
    /// option preserves the fold exactly: `remove_diacritics 0` is the
    /// tokenizer's default on every release that has the option, and releases
    /// before it had no equivalent knob.
    static let trigramTokenizerFallback = "trigram case_sensitive 0"

    /// Whether the linked SQLite's trigram tokenizer accepts the
    /// `remove_diacritics` option.
    ///
    /// Probed by attempting the option in an in-memory table, never by
    /// comparing `libraryVersionNumber` against `3_450_000`: the version a
    /// library reports is not proof of how its tokenizer was compiled, and a
    /// vendored or partially patched SQLite can disagree with the number.
    /// Execution is the only honest answer.
    static let supportsTrigramDiacriticPin: Bool = accepts(
        "CREATE VIRTUAL TABLE trigram_probe USING fts5(probe, tokenize='\(trigramTokenizerPinned)')"
    )

    /// Whether the linked SQLite executes `ddl` against an empty in-memory
    /// database — the capability test for schema the app emits at runtime.
    ///
    /// The probe connection is created and closed per call, so it never
    /// touches the filesystem and cannot disturb a database the app has open.
    static func accepts(_ ddl: String) -> Bool {
        guard let probe = try? SQLiteDatabase(inMemory: true) else { return false }
        defer { probe.close() }
        return (try? probe.execute(ddl)) != nil
    }

    /// A private, empty database that lives only as long as the handle. Used
    /// for the capability probes, so they never touch the filesystem.
    private convenience init(inMemory: Bool) throws(Error) {
        try self.init(opening: ":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
    }
}
