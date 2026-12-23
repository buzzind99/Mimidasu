import Observation

/// One row's landed translations, owned by that row alone.
///
/// A translation landing mutates this cell instead of the pane's rows, so
/// only the body that reads it re-runs: the transcript row for its own
/// sentence, never the list, the HUD filter, or the overlay. `TranscriptPane`
/// keeps the cell in step with the row's value, so the rows stay the
/// authoritative snapshot every non-observing reader (export, write-back
/// scope, archive re-open) works from.
@Observable
@MainActor
final class TranscriptTranslationCell {
    /// This sentence's translations, at most one per language; the same
    /// value the row carries.
    var translations: [SentenceTranslation]

    init(translations: [SentenceTranslation] = []) {
        self.translations = translations
    }
}

/// The transcript pane's one state module: the rows the pane shows, their
/// sentence-to-position map, the character total, the viewed archive
/// language, and which record fills the pane. It owns the live/archive swap
/// choreography for those facts.
///
/// Effects on other surfaces — lookup anchors, the HUD/overlay visibility,
/// the session clock, and the re-translate lane's epoch — stay with the host
/// that composes the pane. The archive projection keeps the one stored copy
/// of the open summary; `openArchive` joins that copy with these rows.
///
/// Three signals, because the kinds of change cost differently:
///
/// - `entriesRevision` is structural: a row was appended, or the pane's whole
///   contents were replaced (session begin, record open, clear). Reading
///   `entries` observes it, so every list that renders rows refreshes then.
/// - `landingRevision` is in-place: one row's translation changed. Reading
///   `entries` does *not* observe it; a row observes its own
///   `TranscriptTranslationCell` instead, and the few surfaces whose output
///   depends on landed text read `entriesIncludingLandings`.
/// - `liveFeedRevision` is a replacement event: a fresh live session started.
///   Only `beginLiveSession()` bumps it, because a new live transcript leaves
///   `openSessionID` nil just as the old one did; a scroll owner needs the
///   event to tell a fresh live feed from more rows of the same feed.
@Observable
@MainActor
final class TranscriptPane {
    private let projection: ArchiveProjection

    /// The rows in display order: the live session's append-only feed, or
    /// the opened record's rows. Held untracked so an in-place landing writes
    /// no observed property; structure changes bump `entriesRevision`, which
    /// the row accessors below read.
    @ObservationIgnored private var rows: [SessionEntry] = []

    /// Sentence index → that row's landing cell. Untracked: resolving a cell
    /// is not a read of pane state, reading the cell itself is.
    @ObservationIgnored private var cells: [Int: TranscriptTranslationCell] = [:]

    /// O(1) structural signal: every append/replace/clear bumps it.
    private(set) var entriesRevision = 0

    /// O(1) landing signal: an in-place translation swap bumps it and leaves
    /// `entriesRevision` alone.
    private(set) var landingRevision = 0

    /// O(1) replacement signal: bumped once per fresh live transcript and by
    /// no other operation. Appends, landings, record opens and closes stay on
    /// the same feed and never touch it.
    private(set) var liveFeedRevision = 0

    /// Σ sentence text lengths (translations excluded), maintained
    /// incrementally instead of re-summing the transcript per render.
    private(set) var characterCount = 0

    /// The opened record's viewing-language override (BCP-47 code), or nil
    /// to show its stored target. Live mode has no override.
    private(set) var viewingLanguage: String?

    /// Sentence index → position in `entries`. Entries are append-only within
    /// a session (positions never shift), so a landing resolves in O(1)
    /// instead of scanning the transcript.
    private var positionBySentence: [Int: Int] = [:]

    init(projection: ArchiveProjection) {
        self.projection = projection
    }

    /// The rows for a surface that renders structure: appends, a record
    /// opening, a clear. A landed translation never refreshes it — the row
    /// that changed observes its own cell.
    var entries: [SessionEntry] {
        _ = entriesRevision
        return rows
    }

    /// The rows for a surface whose output depends on landed text — the HUD's
    /// completed section and the translation overlay. A landing refreshes it;
    /// so does every structural change.
    var entriesIncludingLandings: [SessionEntry] {
        _ = entriesRevision
        _ = landingRevision
        return rows
    }

    /// The stored session opened read-only in the pane, or nil. Held as the
    /// record's own identity rather than derived from the projection's
    /// summary: every archived landing rewrites that summary's counts, and
    /// the transcript body reads this identity on every pass, so deriving it
    /// would re-invalidate the whole list once per landed sentence.
    private(set) var openSessionID: Int64?

    /// The opened record's stored target language — the fallback for the
    /// viewing code while no override is selected. Held for the same reason
    /// as the identity: the summary it lives in is rewritten per landing.
    private(set) var openSessionTargetLang: String?

    /// The opened record: the projection's one summary copy joined with the
    /// pane's rows. Views that render the record's stored stats (the banner)
    /// read this; identity-only readers take `openSessionID` instead.
    var openArchive: ArchivedSession? {
        guard let summary = projection.openSummary else { return nil }
        return ArchivedSession(summary: summary, entries: entries)
    }

    // MARK: - Live feed

    /// Clears the pane for a fresh live session: rows, their landing cells,
    /// the position map, the character total, and any archive viewing
    /// override reset; the projection's open summary closes with it.
    func beginLiveSession() {
        projection.closeOpen()
        openSessionID = nil
        openSessionTargetLang = nil
        viewingLanguage = nil
        replaceRows(with: [])
        characterCount = 0
        liveFeedRevision &+= 1
    }

    /// Appends one finalized sentence to the live feed.
    func append(_ sentence: Sentence) {
        positionBySentence[sentence.index] = rows.count
        rows.append(SessionEntry(sentence: sentence))
        cells[sentence.index] = TranscriptTranslationCell()
        characterCount += sentence.text.count
        entriesRevision &+= 1
    }

    /// What a landing expects the pane to be showing: the live feed, or one
    /// opened archive record. `.live` is convention-guarded (the caller
    /// knows its session is the feed); `.archived` is checked against the
    /// open record, so a bulk result for a session the pane no longer shows
    /// never swaps another record's row.
    enum LandingExpectation: Equatable {
        case live
        case archived(Int64)
    }

    /// Lands one translation on its row, in place. Returns false when the
    /// expectation is an archive this pane does not show, or when the pane no
    /// longer holds that sentence — cleared or swapped underneath the result.
    ///
    /// The swap mutates the row (the snapshot every non-observing reader
    /// uses) and the row's cell (the value its body observes), then bumps the
    /// landing signal. `entriesRevision` deliberately stays put. A delivery
    /// that leaves the row's translations unchanged writes neither the cell
    /// nor the signal: re-sending identical text (a retranslate with the same
    /// engine) must not re-run the landing-inclusive readers.
    @discardableResult
    func land(
        _ translation: SentenceTranslation, index: Int,
        expecting: LandingExpectation = .live
    ) -> Bool {
        if case let .archived(sessionID) = expecting {
            guard openSessionID == sessionID else { return false }
        }
        return swapTranslation(translation, index: index)
    }

    /// The one swap core behind `land`: resolves the row by sentence index
    /// and writes row, cell, and signal only on an actual change.
    @discardableResult
    private func swapTranslation(_ translation: SentenceTranslation, index: Int) -> Bool {
        guard let at = positionBySentence[index] else { return false }
        let previous = rows[at].translations
        rows[at].replaceTranslation(translation)
        guard rows[at].translations != previous else { return true }
        cells[index]?.translations = rows[at].translations
        landingRevision &+= 1
        return true
    }

    /// The row's landing cell, so its own body can observe exactly that
    /// sentence's translations. Nil for an index the pane no longer holds.
    func translationCell(for sentenceIndex: Int) -> TranscriptTranslationCell? {
        cells[sentenceIndex]
    }

    // MARK: - Archive record

    /// Opens one stored session into the pane: its rows seed the feed, the
    /// position map, the landing cells, and the character total; the viewing
    /// override resets to the record's stored target. Returns false when the
    /// store cannot load it — the pane and its record stay untouched.
    @discardableResult
    func openSession(id: Int64) -> Bool {
        guard let loaded = projection.open(id: id) else { return false }
        viewingLanguage = nil
        openSessionID = loaded.summary.id
        openSessionTargetLang = loaded.summary.targetLang
        replaceRows(with: loaded.entries)
        characterCount = loaded.characterCount
        return true
    }

    /// Closes the opened record: the pane empties (no restore) and the
    /// projection drops its open summary. The same call also clears a
    /// stopped live transcript back to the empty pane — the open-summary
    /// close is a no-op there.
    func closeSession() {
        projection.closeOpen()
        openSessionID = nil
        openSessionTargetLang = nil
        viewingLanguage = nil
        replaceRows(with: [])
        characterCount = 0
    }

    /// Selects the opened record's viewing language — view-only: switching
    /// never mutates stored translations.
    func selectViewingLanguage(_ lang: String) {
        viewingLanguage = lang
    }

    // MARK: - Rows

    /// Replaces the pane's whole contents (a record opening or a clear): the
    /// rows, their landing cells seeded from the rows they replace, and the
    /// position map. One structural bump, whatever the row count.
    private func replaceRows(with newRows: [SessionEntry]) {
        rows = newRows
        cells = Dictionary(
            newRows.map { entry in
                (entry.sentence.index, TranscriptTranslationCell(translations: entry.translations))
            },
            uniquingKeysWith: { first, _ in first }
        )
        positionBySentence.removeAll()
        for (position, entry) in newRows.enumerated() {
            positionBySentence[entry.sentence.index] = position
        }
        entriesRevision &+= 1
    }
}
