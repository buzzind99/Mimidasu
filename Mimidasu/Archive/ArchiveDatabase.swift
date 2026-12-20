import Foundation
import OSLog
import Synchronization

private let archiveLog = Logger(subsystem: "mimidasu.app", category: "archive")

/// One SQLite file holding the session archive: one row per session, its
/// finalized sentences, and its translations.
///
/// Sendable by construction, mirroring `FavoritesDatabase`: the only mutable
/// state is the eagerly opened handle, held in a `Mutex`-guarded `State`, and
/// every query runs inside its `withLock` scope. Failing to open or to create
/// the schema is terminal for the instance — `degraded` — so a corrupt or
/// unwritable file degrades the feature instead of taking the app down. A
/// later operation that fails is *not* terminal: the handle stays open, so a
/// transient fault costs one write rather than the list.
final class ArchiveDatabase: Sendable {
    enum Error: Swift.Error, Equatable {
        /// The database could not be opened or its schema created, or a
        /// later operation failed.
        case degraded
    }

    private enum State {
        case open(SQLiteDatabase)
        case degraded
    }

    private let state: Mutex<State>
    /// The statements `init` executes, in order, when it opens the file.
    /// Internal so the exact declarations can be exercised against a
    /// throwaway connection, without copying their text.
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS sessions (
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
            name         TEXT,
            source_kind  TEXT,
            source_ext   TEXT,
            file_size_bytes INTEGER
        )
        """,
        """
        CREATE INDEX IF NOT EXISTS sessions_list
            ON sessions(saved, status, started_at DESC)
        """,
        """
        CREATE TABLE IF NOT EXISTS sentences (
            session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            idx          INTEGER NOT NULL,
            start_s      REAL NOT NULL,
            end_s        REAL NOT NULL,
            lang         TEXT NOT NULL,
            transcript   TEXT NOT NULL,
            PRIMARY KEY (session_id, idx)
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS translations (
            session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            idx          INTEGER NOT NULL,
            lang         TEXT NOT NULL,
            text         TEXT NOT NULL,
            engine       TEXT,
            PRIMARY KEY (session_id, idx, lang)
        )
        """,
        // Membership, so an added language persists before any translation
        // lands.
        """
        CREATE TABLE IF NOT EXISTS session_languages (
            session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            lang         TEXT NOT NULL,
            PRIMARY KEY (session_id, lang)
        )
        """
    ]

    /// `SQLITE_OPEN_CREATE` makes the *file*, not its parent directories, so
    /// the Application Support tree is created first — on a machine that has
    /// never downloaded a model or prepared a dictionary it does not exist,
    /// and the archive would otherwise never work on exactly the fresh
    /// install most likely to try the feature.
    init(location: URL) {
        let directory = location.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let db = try SQLiteDatabase.writable(path: location.path)
            // Cascade deletes are opt-in per connection; without this a
            // session delete would strand its sentences and translations.
            try db.execute("PRAGMA foreign_keys = ON")
            for statement in Self.schema {
                try db.execute(statement)
            }
            try Self.addMissingProvenanceColumns(db)
            state = Mutex(.open(db))
        } catch {
            archiveLog.error(
                "archive: database unavailable at \(location.path, privacy: .public): \(error, privacy: .public)"
            )
            state = Mutex(.degraded)
        }
    }

    // MARK: - Session rows

    /// Whether the instance is terminal-degraded (open/schema failure):
    /// every write on it fails, which the store surfaces as "archive
    /// unavailable" rather than retrying per operation.
    var isDegraded: Bool {
        state.withLock { current in
            if case .degraded = current {
                return true
            }
            return false
        }
    }

    /// Appends one finalized sentence atomically. `sessionID` nil means this
    /// is the session's first sentence: the `recording` row is inserted in the
    /// same transaction as the sentence and its new id returned; non-nil
    /// reuses the id. A fault between the two inserts rolls both back, so an
    /// empty session never creates a row even then.
    func append(
        sentence: Sentence, sessionID: Int64?, metadata: SessionMetadata
    ) throws(Error) -> Int64 {
        try locked { db in
            try db.transaction {
                let id: Int64 = if let sessionID {
                    sessionID
                } else {
                    try Self.insertRecordingSession(db, metadata: metadata)
                }
                try Self.insertSentence(db, sessionID: id, sentence: sentence)
                return id
            }
        }
    }

    func upsertTranslation(
        sessionID: Int64, index: Int, translation: SentenceTranslation
    ) throws(Error) {
        // The statement binder is string-only, so an absent engine
        // stores "" — read back as nil (one representation in the model).
        try lockedExecute(
            "INSERT OR REPLACE INTO translations (session_id, idx, lang, text, engine) "
                + "VALUES (:session_id, :idx, :lang, :text, :engine)",
            binds: [
                .int(Int(sessionID)), .int(index), .text(translation.lang),
                .text(translation.text), .text(translation.engine?.rawValue ?? "")
            ]
        )
    }

    func updatePaused(sessionID: Int64, pausedMS: Int) throws(Error) {
        try lockedExecute(
            "UPDATE sessions SET paused_ms = :paused_ms WHERE id = :id",
            binds: [.int(pausedMS), .int(Int(sessionID))]
        )
    }

    func finalize(
        sessionID: Int64, endedAt: Date, durationMS: Int, saved: Bool
    ) throws(Error) {
        try lockedExecute(
            "UPDATE sessions SET status = 'complete', ended_at = :ended_at, "
                + "duration_ms = :duration_ms, saved = :saved WHERE id = :id",
            binds: [
                .int(Int(endedAt.timeIntervalSince1970)), .int(durationMS),
                .int(saved ? 1 : 0), .int(Int(sessionID))
            ]
        )
    }

    /// Flips an abandoned `recording` row to `interrupted`, dating the end at
    /// now. Its duration is the last sentence's engine-relative end when no
    /// finalized duration exists: an interrupted session has no stop
    /// timestamp, so the last sentence's span is the honest reading.
    func sweepInterrupted(endedAt: Date) throws(Error) {
        try lockedExecute(
            "UPDATE sessions SET status = 'interrupted', ended_at = :ended_at, "
                + "duration_ms = COALESCE(duration_ms, ("
                + "SELECT CAST(MAX(end_s) * 1000 AS INTEGER) FROM sentences "
                + "WHERE session_id = sessions.id)) "
                + "WHERE status = 'recording'",
            binds: [.int(Int(endedAt.timeIntervalSince1970))]
        )
    }

    /// Registers a language on the session. Idempotent: the language set is
    /// set-valued, and a re-add of an existing membership is a no-op.
    func insertLanguage(sessionID: Int64, lang: String) throws(Error) {
        try lockedExecute(
            "INSERT OR IGNORE INTO session_languages (session_id, lang) "
                + "VALUES (:session_id, :lang)",
            binds: [.int(Int(sessionID)), .text(lang)]
        )
    }

    // MARK: - Reads

    /// Every finalized and interrupted session, newest first.
    func summaries() throws(Error) -> [ArchivedSessionSummary] {
        try locked { db in
            let statement = try db.statement(Self.summarySQL + " WHERE s.status != 'recording' "
                + "ORDER BY s.started_at DESC, s.id DESC")
            return try Self.summariesWithLanguages(statement, db: db, sessionID: nil)
        }
    }

    func summary(id: Int64) throws(Error) -> ArchivedSessionSummary? {
        try locked { db in
            // No status filter: the list is what excludes `recording` rows,
            // while a direct load by id (tests, and the opened archive's
            // refresh) reads whatever is stored.
            let statement = try db.statement(Self.summarySQL + " WHERE s.id = :id")
            statement.bind(Int(id), at: 1)
            return try Self.summariesWithLanguages(statement, db: db, sessionID: id).first
        }
    }

    // MARK: - Mutations by id

    /// Stores the trimmed name; empty clears to nil (the auto-title).
    func rename(id: Int64, name: String?) throws(Error) {
        try lockedExecute(
            "UPDATE sessions SET name = :name WHERE id = :id",
            binds: [.text(name ?? ""), .int(Int(id))]
        )
    }

    func promote(id: Int64) throws(Error) {
        try lockedExecute(
            "UPDATE sessions SET saved = 1 WHERE id = :id",
            binds: [.int(Int(id))]
        )
    }

    func delete(id: Int64) throws(Error) {
        try lockedExecute(
            "DELETE FROM sessions WHERE id = :id",
            binds: [.int(Int(id))]
        )
    }

    // MARK: - Statement execution

    /// One typed statement bind, applied at a 1-based position in array
    /// order — the bind spellings the schema's writes use. Internal because
    /// `lockedExecute`'s extension-file callers bind through it.
    enum Bind {
        case int(Int)
        case text(String)
        case double(Double)

        func apply(to statement: SQLiteDatabase.Statement, at index: Int32) {
            switch self {
            case let .int(value):
                statement.bind(value, at: index)
            case let .text(value):
                statement.bind(value, at: index)
            case let .double(value):
                statement.bind(value, at: index)
            }
        }
    }

    /// Prepares `sql`, binds `binds` at positions 1…, and steps once — the
    /// statement→bind→step sequence every write repeats. Lock-free: the
    /// caller holds the mutex (through `lockedExecute`) or the enclosing
    /// transaction (the static inserts). Internal because the
    /// extension-file batch write calls it under the same lock.
    static func execute(
        _ db: SQLiteDatabase, _ sql: String, binds: [Bind]
    ) throws {
        let statement = try db.statement(sql)
        for (offset, bind) in binds.enumerated() {
            bind.apply(to: statement, at: Int32(offset + 1))
        }
        _ = try statement.step()
    }

    /// `execute` under the mutex, failures mapped onto the degradation case
    /// like every other locked operation. Internal because the
    /// extension-file writes call it from outside this file.
    func lockedExecute(_ sql: String, binds: [Bind]) throws(Error) {
        try locked { db in
            try Self.execute(db, sql, binds: binds)
        }
    }

    // MARK: - Core (mutex-held)

    /// The `recording` row insert, lock-free: the caller already holds the
    /// mutex and the enclosing transaction, so this must never acquire
    /// either again. Returns the id recorded on this connection. Internal
    /// because the extension-file batch write inserts through it.
    static func insertRecordingSession(
        _ db: SQLiteDatabase, metadata: SessionMetadata
    ) throws -> Int64 {
        // An absent name and absent file provenance bind the sentinel
        // `NULLIF` converts to a true NULL, so a live row stores
        // `source_kind = 'live'` with no file columns; legacy rows keep
        // NULL there and still read as live. `duration_ms` stays unbound
        // (NULL) like every recording row, whatever the origin.
        try execute(
            db,
            "INSERT INTO sessions (status, started_at, paused_ms, target_lang, model, chunk_ms, saved, "
                + "name, source_kind, source_ext, file_size_bytes) "
                + "VALUES ('recording', :started_at, 0, :target_lang, :model, :chunk_ms, 0, "
                + "NULLIF(:name, ''), NULLIF(:source_kind, ''), NULLIF(:source_ext, ''), "
                + "NULLIF(:file_size_bytes, -1))",
            binds: [
                .int(Int(metadata.startedAt.timeIntervalSince1970)),
                .text(metadata.targetLang ?? ""), .text(metadata.model ?? ""),
                .int(metadata.chunkMS),
                .text(metadata.name ?? ""),
                .text((metadata.sourceKind ?? .live).rawValue),
                .text(metadata.sourceExt ?? ""),
                .int(metadata.fileSizeBytes.map { size in Int(size) } ?? -1)
            ]
        )
        return db.lastInsertRowID()
    }

    /// The sentence upsert, lock-free on the same terms.
    private static func insertSentence(
        _ db: SQLiteDatabase, sessionID: Int64, sentence: Sentence
    ) throws {
        try execute(
            db,
            "INSERT OR REPLACE INTO sentences (session_id, idx, start_s, end_s, lang, transcript) "
                + "VALUES (:session_id, :idx, :start_s, :end_s, :lang, :transcript)",
            binds: [
                .int(Int(sessionID)), .int(sentence.index), .double(sentence.startS),
                .double(sentence.endS), .text(sentence.lang), .text(sentence.text)
            ]
        )
    }

    /// The shared summary projection: the session row's scalar columns plus
    /// its sentence count and first transcript (the auto-title snippet).
    private static let summarySQL = """
    SELECT s.id, s.status, s.saved, s.started_at, s.ended_at, s.duration_ms,
           s.target_lang, s.model, s.chunk_ms, s.name, s.paused_ms,
           (SELECT COUNT(*) FROM sentences WHERE session_id = s.id),
           (SELECT transcript FROM sentences WHERE session_id = s.id ORDER BY idx ASC LIMIT 1),
           s.source_kind, s.source_ext, s.file_size_bytes
    FROM sessions s
    """

    /// Drains a summary cursor. Duration comes from `duration_ms` alone:
    /// a finalized row carries the pause-excluded value; a swept row
    /// carries the last sentence's end stored there by the sweep, or NULL
    /// when it has no sentences.
    private static func summaries(
        _ statement: SQLiteDatabase.Statement
    ) throws -> [ArchivedSessionSummary] {
        var summaries: [ArchivedSessionSummary] = []
        while try statement.step() {
            let status = statement.optionalText(SummaryColumn.status)
                .flatMap(ArchiveStatus.init(rawValue:)) ?? .complete
            summaries.append(ArchivedSessionSummary(
                id: Int64(statement.requiredInt(SummaryColumn.id)),
                status: status,
                saved: statement.bool(SummaryColumn.saved),
                startedAt: Date(
                    timeIntervalSince1970: TimeInterval(
                        statement.requiredInt(SummaryColumn.startedAt)
                    )
                ),
                durationS: statement.optionalInt(SummaryColumn.durationMS)
                    .map { durationMS in durationMS / 1000 },
                pausedMS: statement.requiredInt(SummaryColumn.pausedMS),
                sentenceCount: statement.requiredInt(SummaryColumn.sentenceCount),
                targetLang: emptyToNil(statement.optionalText(SummaryColumn.targetLang)),
                model: emptyToNil(statement.optionalText(SummaryColumn.model)),
                chunkMS: statement.optionalInt(SummaryColumn.chunkMS),
                name: emptyToNil(statement.optionalText(SummaryColumn.name)),
                firstSentence: emptyToNil(statement.optionalText(SummaryColumn.firstSentence)),
                sourceKind: ArchiveSourceKind(
                    raw: emptyToNil(statement.optionalText(SummaryColumn.sourceKind))
                ),
                sourceExt: emptyToNil(statement.optionalText(SummaryColumn.sourceExt)),
                fileSizeBytes: statement.optionalInt(SummaryColumn.fileSizeBytes)
                    .map { size in Int64(size) }
            ))
        }
        return summaries
    }

    /// Loads one session's rows: sentences in index order, each translation
    /// folded in through `SessionEntry.replaceTranslation` so the joined
    /// display strings stay consistent with the live pipeline's.
    func entries(sessionID: Int64) throws(Error) -> [SessionEntry] {
        try locked { db in
            var entries: [SessionEntry] = []
            var positionByIndex: [Int: Int] = [:]
            let sentenceStatement = try db.statement(
                "SELECT idx, start_s, end_s, lang, transcript FROM sentences "
                    + "WHERE session_id = :session_id ORDER BY idx ASC"
            )
            sentenceStatement.bind(Int(sessionID), at: 1)
            while try sentenceStatement.step() {
                let sentence = Sentence(
                    index: sentenceStatement.requiredInt(0),
                    startS: sentenceStatement.requiredDouble(1),
                    endS: sentenceStatement.requiredDouble(2),
                    lang: sentenceStatement.optionalText(3) ?? TargetLanguage.japaneseCode,
                    text: sentenceStatement.optionalText(4) ?? ""
                )
                positionByIndex[sentence.index] = entries.count
                entries.append(SessionEntry(sentence: sentence))
            }
            let translationStatement = try db.statement(
                "SELECT idx, lang, text, engine FROM translations WHERE session_id = :session_id"
            )
            translationStatement.bind(Int(sessionID), at: 1)
            while try translationStatement.step() {
                guard let index = translationStatement.optionalInt(0),
                      let position = positionByIndex[index],
                      let lang = translationStatement.optionalText(1),
                      let text = translationStatement.optionalText(2)
                else { continue }
                let engine = Self.emptyToNil(translationStatement.optionalText(3))
                    .flatMap(TranslationEngineKind.init(rawValue:))
                entries[position].replaceTranslation(
                    SentenceTranslation(lang: lang, text: text, engine: engine)
                )
            }
            return entries
        }
    }

    /// Runs one operation under the mutex, mapping every failure onto the
    /// single degradation case: a caller only needs to know the store did
    /// nothing. `Result` rather than a bare `rethrows` because
    /// `Mutex.withLock` throws untyped, which cannot cross a `throws(Error)`
    /// boundary. Internal because the extension-file batch write runs its
    /// transaction through it.
    func locked<T>(_ body: (SQLiteDatabase) throws -> T) throws(Error) -> T {
        let result: Result<T, Error> = state.withLock { current in
            guard case let .open(db) = current else { return .failure(.degraded) }
            do {
                return try .success(body(db))
            } catch {
                archiveLog.error("archive: database error: \(error, privacy: .public)")
                return .failure(.degraded)
            }
        }
        switch result {
        case let .success(value):
            return value
        case let .failure(error):
            throw error
        }
    }

    /// The writer stores "" for absent text (the statement binder is
    /// string-only), so empty reads back as nil — one representation in the
    /// model, whichever column it came from.
    private static func emptyToNil(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}

// MARK: - Language set (summary payload)

extension ArchiveDatabase {
    /// Drains a summary cursor and attaches each row's language set. The
    /// set's order: the stored target first (the default viewing language),
    /// then membership rows in add order, then translation-only languages
    /// (a phase-1 archive has no membership rows, but still lists whatever
    /// it was translated to). `sessionID` scopes the language reads to the
    /// one session the cursor holds.
    private static func summariesWithLanguages(
        _ statement: SQLiteDatabase.Statement, db: SQLiteDatabase, sessionID: Int64?
    ) throws -> [ArchivedSessionSummary] {
        var summaries = try summaries(statement)
        var targets: [Int64: String?] = [:]
        for summary in summaries {
            targets[summary.id] = summary.targetLang
        }
        let counts = try languageCounts(db: db, targets: targets, sessionID: sessionID)
        for index in summaries.indices {
            summaries[index].langs = counts[summaries[index].id] ?? []
        }
        return summaries
    }

    /// Two batched passes (membership rows, per-language translation counts)
    /// Drains an `(id, lang)` cursor — the two batched language passes'
    /// shared loop: rows with a missing id or an empty lang are skipped.
    /// The statement stays positioned on the current row inside `onRow`, so
    /// a further column (the counts pass's `COUNT(*)`) reads there.
    private static func drainIDLang(
        _ statement: SQLiteDatabase.Statement, onRow: (Int64, String) -> Void
    ) throws {
        while try statement.step() {
            guard let id = statement.optionalInt(0),
                  let lang = statement.optionalText(1), !lang.isEmpty
            else { continue }
            onRow(Int64(id), lang)
        }
    }

    /// Two batched passes (membership rows, per-language translation counts)
    /// composed in Swift. The list path reads both tables once for the whole
    /// request; a single-session read (`sessionID` non-nil) filters each
    /// query by id, so a summary refresh — which runs once per landed
    /// translation — stays proportional to the one session it reports. A
    /// per-id variant for lists would instead grow the prepared-statement
    /// cache with every distinct id set.
    private static func languageCounts(
        db: SQLiteDatabase, targets: [Int64: String?], sessionID: Int64?
    ) throws -> [Int64: [ArchiveLanguageCount]] {
        let scope = sessionID == nil ? "" : " WHERE session_id = :session_id"
        var membership: [Int64: [String]] = [:]
        let membershipStatement = try db.statement(
            "SELECT session_id, lang FROM session_languages" + scope
                + " ORDER BY session_id, rowid"
        )
        if let sessionID {
            membershipStatement.bind(Int(sessionID), at: 1)
        }
        try drainIDLang(membershipStatement) { id, lang in
            membership[id, default: []].append(lang)
        }
        var translated: [Int64: [ArchiveLanguageCount]] = [:]
        let countStatement = try db.statement(
            "SELECT session_id, lang, COUNT(*) FROM translations" + scope
                + " GROUP BY session_id, lang ORDER BY session_id, MIN(rowid)"
        )
        if let sessionID {
            countStatement.bind(Int(sessionID), at: 1)
        }
        try drainIDLang(countStatement) { id, lang in
            translated[id, default: []].append(
                ArchiveLanguageCount(lang: lang, translated: countStatement.requiredInt(2))
            )
        }
        var result: [Int64: [ArchiveLanguageCount]] = [:]
        for (id, target) in targets {
            var order: [String] = []
            if let target, !target.isEmpty {
                order.append(target)
            }
            for lang in membership[id] ?? [] where !order.contains(lang) {
                order.append(lang)
            }
            let counts = translated[id] ?? []
            for entry in counts where !order.contains(entry.lang) {
                order.append(entry.lang)
            }
            let countByLang = Dictionary(
                uniqueKeysWithValues: counts.map { entry in (entry.lang, entry.translated) }
            )
            result[id] = order.map { lang in
                ArchiveLanguageCount(lang: lang, translated: countByLang[lang] ?? 0)
            }
        }
        return result
    }
}

/// Column positions of `ArchiveDatabase`'s summary projection, in SELECT
/// order — the one place the row mapping is spelled, so a reordered
/// SELECT cannot silently corrupt it.
private enum SummaryColumn {
    static let id: Int32 = 0
    static let status: Int32 = 1
    static let saved: Int32 = 2
    static let startedAt: Int32 = 3
    static let endedAt: Int32 = 4
    static let durationMS: Int32 = 5
    static let targetLang: Int32 = 6
    static let model: Int32 = 7
    static let chunkMS: Int32 = 8
    static let name: Int32 = 9
    static let pausedMS: Int32 = 10
    static let sentenceCount: Int32 = 11
    static let firstSentence: Int32 = 12
    static let sourceKind: Int32 = 13
    static let sourceExt: Int32 = 14
    static let fileSizeBytes: Int32 = 15
}
