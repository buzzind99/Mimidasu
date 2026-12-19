import Foundation

/// The provenance-aware writes: the open-time column upgrade, the batched
/// append, the scoped interrupted finalize, and the recents cap that never
/// counts file rows.
extension ArchiveDatabase {

    /// Adds each provenance column a `sessions` table predating it lacks —
    /// the upgrade path for databases created before those columns existed,
    /// whose `CREATE TABLE IF NOT EXISTS` above leaves the old shape frozen.
    /// Internal so the upgrade can be exercised against a throwaway
    /// connection, without copying its text.
    static func addMissingProvenanceColumns(_ db: SQLiteDatabase) throws {
        let missing = [
            ("source_kind", "TEXT"),
            ("source_ext", "TEXT"),
            ("file_size_bytes", "INTEGER")
        ]
        let probe = try db.statement("PRAGMA table_info(sessions)")
        var present: Set<String> = []
        while try probe.step() {
            if let name = probe.optionalText(1) {
                present.insert(name)
            }
        }
        for (column, declaration) in missing where !present.contains(column) {
            try db.execute("ALTER TABLE sessions ADD COLUMN \(column) \(declaration)")
        }
    }

    /// Appends a batch of sentences in one transaction: `sessionID` nil
    /// inserts the `recording` row (with provenance, duration NULL) in the
    /// same transaction and returns its id; non-nil reuses the id. The whole
    /// batch lands or none of it does — a fault between inserts rolls the
    /// row and every sentence back. An empty batch writes nothing and
    /// returns `sessionID` (nil when no session exists yet); a degraded
    /// database fails like every other locked operation.
    func appendBatch(
        sentences: [Sentence], sessionID: Int64?, metadata: SessionMetadata
    ) throws(Error) -> Int64? {
        try locked { db -> Int64? in
            guard !sentences.isEmpty else { return sessionID }
            return try db.transaction {
                let id: Int64 = if let sessionID {
                    sessionID
                } else {
                    try Self.insertRecordingSession(db, metadata: metadata)
                }
                for sentence in sentences {
                    try Self.insertBatchSentence(db, sessionID: id, sentence: sentence)
                }
                return id
            }
        }
    }

    /// The batch sentence insert, lock-free on the same terms as the live
    /// sentence insert and with the same columns and binds, but a plain
    /// INSERT: a duplicate index conflicts and fails the enclosing
    /// transaction, so a batch lands whole or not at all.
    private static func insertBatchSentence(
        _ db: SQLiteDatabase, sessionID: Int64, sentence: Sentence
    ) throws {
        try execute(
            db,
            "INSERT INTO sentences (session_id, idx, start_s, end_s, lang, transcript) "
                + "VALUES (:session_id, :idx, :start_s, :end_s, :lang, :transcript)",
            binds: [
                .int(Int(sessionID)), .int(sentence.index), .double(sentence.startS),
                .double(sentence.endS), .text(sentence.lang), .text(sentence.text)
            ]
        )
    }

    /// Ends one still-`recording` row as interrupted, dating the end at
    /// `endedAt` and taking the duration from its last sentence's end —
    /// unclamped, and NULL when the row holds no sentences. The row stays
    /// unsaved; the caller decides whether any cap applies.
    func finalizeInterrupted(sessionID: Int64, endedAt: Date) throws(Error) {
        try lockedExecute(
            "UPDATE sessions SET status = 'interrupted', ended_at = :ended_at, "
                + "duration_ms = (SELECT CAST(MAX(end_s) * 1000 AS INTEGER) FROM sentences "
                + "WHERE session_id = sessions.id), saved = 0 "
                + "WHERE id = :id AND status = 'recording'",
            binds: [
                .int(Int(endedAt.timeIntervalSince1970)), .int(Int(sessionID))
            ]
        )
    }

    /// Deletes the oldest finalized recents beyond `keeping`. Recents only:
    /// Saved rows, file-import rows, and an in-flight `recording` row never
    /// count and are never evicted.
    func enforceRecentCap(keeping: Int) throws(Error) {
        try lockedExecute(
            "DELETE FROM sessions WHERE saved = 0 AND status != 'recording' "
                + "AND (source_kind IS NULL OR source_kind != 'file') "
                + "AND id NOT IN ("
                + "SELECT id FROM sessions WHERE saved = 0 AND status != 'recording' "
                + "AND (source_kind IS NULL OR source_kind != 'file') "
                + "ORDER BY started_at DESC, id DESC LIMIT :keeping)",
            binds: [.int(keeping)]
        )
    }
}
