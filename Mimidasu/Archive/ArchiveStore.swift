import Foundation

/// The session archive's domain façade over `ArchiveDatabase`: the store the
/// app writes through while a session runs and the archive window reads.
///
/// Writes report success so the caller can latch a session-scoped
/// "not persisted" state on the first failure instead of retrying per
/// sentence; reads are typed (`ReadFailure`) so a faulted read is never
/// mistaken for an empty archive or a missing session, and `isDegraded`
/// exposes the terminal open failure for the window's unavailable state. Every call
/// is synchronous under the database's mutex; the live session's writes reach
/// it from `LiveRecording`'s writer task, while archive-mode and bulk-run
/// writes still call it from the main actor.
final class ArchiveStore: Sendable {
    /// The recents cap: the newest 10 unsaved sessions are kept, older ones
    /// are evicted silently at finalize/sweep. Saved sessions never count.
    static let recentCap = 10

    /// Authored user data that must survive a clean, so the archive lives in
    /// Application Support in **both** configurations — like favorites, and
    /// unlike the prepared dictionary artifacts.
    static var defaultLocation: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Mimidasu/archives.sqlite")
    }

    private let database: ArchiveDatabase

    /// The stored form of a user-entered session name: trimmed; empty (or
    /// whitespace-only) clears back to the auto-title.
    static func normalizedName(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == true ? nil : trimmed
    }

    /// `location` is the whole test-isolation seam — the default is the real
    /// production file, so a test that forgets to inject one writes to the
    /// developer's own archive.
    init(location: URL = ArchiveStore.defaultLocation) {
        database = ArchiveDatabase(location: location)
    }

    /// True when the underlying database is terminally degraded.
    var isDegraded: Bool {
        database.isDegraded
    }

    // MARK: - Write path (live session)

    /// Appends a finalized sentence. `sessionID` nil means this is the
    /// session's first sentence: the `recording` row is inserted with it and
    /// the new id returned for the caller to cache. Row and sentence land in
    /// one transaction — a fault leaves neither, so an empty session never
    /// creates a row. Nil result = the write failed (degraded or a transient
    /// fault).
    @discardableResult
    func append(sentence: Sentence, sessionID: Int64?, metadata: SessionMetadata) -> Int64? {
        do {
            return try database.append(sentence: sentence, sessionID: sessionID, metadata: metadata)
        } catch {
            return nil
        }
    }

    /// Appends a batch of sentences in one transaction, so a multi-sentence
    /// write pays one commit. `sessionID` nil inserts the session row with
    /// the batch and returns its id for the caller to cache. Nil result =
    /// the batch failed whole (degraded or a transient fault), or the batch
    /// was empty with no session to return; an empty batch against an
    /// existing session returns its id unchanged.
    @discardableResult
    func appendBatch(sentences: [Sentence], sessionID: Int64?, metadata: SessionMetadata) -> Int64? {
        do {
            return try database.appendBatch(sentences: sentences, sessionID: sessionID, metadata: metadata)
        } catch {
            return nil
        }
    }

    /// Stores a landed translation under `(session, index, lang)`.
    @discardableResult
    func upsert(
        translation: SentenceTranslation, index: Int, session: Int64
    ) -> Bool {
        boolOrFalse {
            try database.upsertTranslation(
                sessionID: session, index: index, translation: translation
            )
        }
    }

    /// Pause/resume transition: the session's accumulated paused time.
    @discardableResult
    func syncPaused(session: Int64, pausedMS: Int) -> Bool {
        boolOrFalse {
            try database.updatePaused(sessionID: session, pausedMS: pausedMS)
        }
    }

    /// Finalizes a stopped session, then enforces the recents cap.
    @discardableResult
    func finalize(session: Int64, durationMS: Int, saved: Bool) -> Bool {
        boolOrFalse {
            try database.finalize(
                sessionID: session, endedAt: Date(), durationMS: durationMS, saved: saved
            )
            // A transient cap failure must not mark the landed write as failed.
            try? database.enforceRecentCap(keeping: Self.recentCap)
        }
    }

    /// Ends one still-recording session as interrupted (its duration is its
    /// last sentence's end, taken in the database). No recents cap runs:
    /// the kept row is not a live recent.
    @discardableResult
    func finalizeInterrupted(session: Int64) -> Bool {
        boolOrFalse {
            try database.finalizeInterrupted(sessionID: session, endedAt: Date())
        }
    }

    /// Launch sweep: `recording` rows left by an unclean exit become
    /// `interrupted`, then the recents cap is enforced.
    @discardableResult
    func sweepInterrupted() -> Bool {
        boolOrFalse {
            try database.sweepInterrupted(endedAt: Date())
            // A transient cap failure must not mark the landed sweep as failed.
            try? database.enforceRecentCap(keeping: Self.recentCap)
        }
    }

    // MARK: - Archive window

    /// Registers a language on the session (idempotent). Membership persists
    /// from the moment the language is added, before any translation lands;
    /// it is never removed in v1.
    @discardableResult
    func addLanguage(id: Int64, lang: String) -> Bool {
        boolOrFalse {
            try database.insertLanguage(sessionID: id, lang: lang)
        }
    }

    /// Stores the trimmed name; empty clears back to the auto-title.
    @discardableResult
    func rename(id: Int64, name: String?) -> Bool {
        boolOrFalse {
            try database.rename(id: id, name: Self.normalizedName(name))
        }
    }

    /// Promotes a recent to the permanent Saved tier.
    @discardableResult
    func promote(id: Int64) -> Bool {
        boolOrFalse {
            try database.promote(id: id)
        }
    }

    /// Deletes a session and, by cascade, its sentences and translations.
    @discardableResult
    func delete(id: Int64) -> Bool {
        boolOrFalse {
            try database.delete(id: id)
        }
    }

    /// The write-path result rule: a landed write reports true; any fault
    /// reports false so the caller can latch its session-scoped
    /// not-persisted state instead of retrying per operation.
    private func boolOrFalse(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Typed reads

extension ArchiveStore {
    /// Why a read produced no rows: the file never opened (terminal) versus a
    /// read that failed after the handle was healthy (transient).
    enum ReadFailure: Error, Equatable {
        case openFailed
        case readFailed
    }

    /// Every stored session, newest first; typed so a failed read is not
    /// mistaken for an empty archive.
    func loadSummaries() -> Result<[ArchivedSessionSummary], ReadFailure> {
        Self.mapReadFailure({ try database.summaries() }, isDegraded: database.isDegraded)
    }

    /// One session's list-row summary, typed on the same terms.
    func summaryResult(id: Int64) -> Result<ArchivedSessionSummary?, ReadFailure> {
        Self.mapReadFailure({ try database.summary(id: id) }, isDegraded: database.isDegraded)
    }

    /// One session with its reconstructed rows, typed on the same terms;
    /// `.success(nil)` is a genuinely absent id, never a fault.
    func sessionResult(id: Int64) -> Result<ArchivedSession?, ReadFailure> {
        Self.mapReadFailure({ () -> ArchivedSession? in
            guard let summary = try database.summary(id: id) else { return nil }
            let entries = try database.entries(sessionID: id)
            return ArchivedSession(summary: summary, entries: entries)
        }, isDegraded: database.isDegraded)
    }

    /// The one mapping: a terminal open is `openFailed`; any throw on a
    /// healthy handle is the transient `readFailed`.
    static func mapReadFailure<T>(
        _ body: () throws -> T, isDegraded: Bool
    ) -> Result<T, ReadFailure> {
        if isDegraded {
            return .failure(.openFailed)
        }
        do { return try .success(body()) } catch { return .failure(.readFailed) }
    }
}
