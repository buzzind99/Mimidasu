import Foundation

// The dictionary surface of `AppModel`: the tap-lookup façade over
// `TapLookupSession`, the artifact preparation that gates a session start, and
// the starred words behind every dictionary header.
//
// Taps, dismissal, fallback selection, and pager steps forward to `tapLookup`,
// the one owner of lookup state. `lookupPresentation` is the pinned content
// both hosts render; `lookupAnchor` is the popover's ownership, separate so a
// pager step or a promotion never invalidates a reader that only needs the
// anchor. No host keeps a second copy.
//
// **Seam rule:** a feature file that outgrows 600 **code** lines splits at the
// next feature boundary — never mid-feature, never because it grew more
// documentation.

extension AppModel {

    // MARK: - Presentation

    /// The pinned lookup both dictionary hosts read: content and paged entry
    /// index. The session owns it; this is a read-only view.
    var lookupPresentation: LookupPresentation? {
        tapLookup.presentation
    }

    /// The surface the dictionary popover is up from — a transcript word or
    /// the live strip; nil while it is dismissed. Paging and fallback
    /// promotion never write it.
    var lookupAnchor: LookupAnchor? {
        tapLookup.anchor
    }

    /// The popover item `anchor` presents, or nil when the popover is down or
    /// another anchor owns it.
    func lookupPopoverItem(for anchor: LookupAnchor) -> LookupPresentation? {
        tapLookup.popoverItem(for: anchor)
    }

    // MARK: - Tap entry point

    /// UI entry for a dictionary tap: forwards the tap-time request and the
    /// favorites snapshot to the session, which owns generation, resolution,
    /// and landing. The returned task lets callers await the landing.
    @discardableResult
    func handleLookupTap(
        _ request: TapLookupRequest, anchor: LookupAnchor
    ) -> Task<Void, Never> {
        tapLookup.tap(request, anchor: anchor, favorites: favorites.snapshot.identity)
    }

    // MARK: - Popover lifecycle

    /// The popover's set-nil path (dismiss, Escape): the session clears the
    /// anchor only when the dismissing surface owns it, so a stale binding
    /// from a virtualized-off-screen row cannot clobber a newer selection.
    /// Pinned state persists.
    func dismissLookupPopover(from anchor: LookupAnchor) {
        tapLookup.dismissPopover(from: anchor)
    }

    // MARK: - Fallback pills

    /// Selects a fallback pill — an "also:" hit on a found card, or a
    /// "related:" suggestion on a not-found one: the session switches the
    /// display to that result as found, recomputes the pill row from the
    /// retained results, re-promotes favorites, resets the pager, and keeps
    /// the current anchor. No new query runs.
    func selectAlsoPill(_ result: LookupResult) {
        tapLookup.selectFallback(result, favorites: favorites.snapshot.identity)
    }

    // MARK: - Entry pager

    /// Turns the `◀ i/N ▶` pager to `index` (clamped by the session):
    /// popover and pinned card page together. A not-found pin has no
    /// entries; the pager is inert.
    func stepLookupEntry(to index: Int) {
        tapLookup.stepEntry(to: index)
    }
}

/// The store operations behind the session-start dictionary gate, plus the
/// gloss-search verdict the gate reports after a successful preparation.
///
/// Bundled so a start-path test can exercise the gate with a degraded host or
/// a failed preparation instead of the real store, and so the launch kick can
/// be injected through `AppModel.init`; the defaults drive
/// `DictionaryStore.shared`. The verdict belongs to the seam because only the
/// store knows whether the database it adopted carries the derived index and
/// which host capability explains its absence; the gate records it on the
/// model's observable `dictionarySearchDegradedReason`.
struct DictionaryPreparation: Sendable {
    var prepare: @Sendable () async throws -> URL
    var prepareJMDict: @Sendable () async throws -> URL
    /// Why the installed JMDict database has no gloss index on this host, or
    /// nil when it has one. Read after `prepareJMDict` succeeds; the gate and
    /// the launch preparation record it on the model's observable verdict.
    var jmdictSearchDegradation: @Sendable () -> String?

    static let shared = DictionaryPreparation(
        prepare: { try await DictionaryStore.shared.prepare() },
        prepareJMDict: { try await DictionaryStore.shared.prepareJMDict() },
        jmdictSearchDegradation: { DictionaryStore.shared.jmdictIndexDegradationReason }
    )
}

/// Which preparable dictionary artifact reported readiness. Readiness is
/// tracked per artifact because each gates a different render (tokenizer
/// segments vs the JMDict reading fallback and fragmentation gate) and they
/// can become usable at different times.
enum DictionaryArtifactKind: Hashable {
    case tokenizer
    case jmDict
}

/// One preparable dictionary artifact: its async builder and the log line a
/// failure of it is reported with.
private struct DictionaryArtifact {
    let kind: DictionaryArtifactKind
    let prepare: () async throws -> URL
    let log: String
}

/// Dictionary preparation surface of `AppModel`: the first-launch kick-off of
/// both artifacts and the session-start gate that confirms them — blocking on
/// the databases, and recording a host that cannot build the derived gloss
/// index as observable state plus a standing advisory rather than blocking.
extension AppModel {
    /// Kicks the dictionary preparations — the tokenizer dictionary (bundled
    /// `system.dic.zst` → decompressed dictionary, see `DictionaryStore`) and
    /// the JMDict lookup database (`jmdict-<tag>.<rev>.sqlite.zst` → versioned
    /// SQLite file) — in the background so ruby annotations and lookups come up
    /// soon after startup.
    ///
    /// **Both artifacts, unconditionally.** Deciding here whether a build is
    /// needed is what broke it: the natural gate is "does the file resolve",
    /// but `resolveJMDict()` answers "does the file exist", not "is the file
    /// usable". A database promoted before the gloss index existed resolves, so
    /// it short-circuited every prepare, so the adoption verdict was never
    /// reached, so the index-less database was adopted forever — and with the
    /// `LIKE` scan deleted, every Latin gloss query returned zero rows with no
    /// error to show for it.
    ///
    /// So the verdict lives in `PreparedJMDict.isAdoptable`, and
    /// `DictionaryStore.run` asks it unconditionally: a current database is
    /// adopted for the cost of a `fileExists` and two pragma reads, anything
    /// else re-stages. Calling it always is the cheap path.
    ///
    /// Purely opportunistic: until it succeeds (or if it never does) text
    /// renders unannotated and lookups fail soft, so failures are logged only
    /// and retried on the next launch. The builders are injectable for tests;
    /// the defaults drive the real store.
    ///
    /// A successful JMDict preparation also records the gloss-search verdict
    /// on the model (`dictionarySearchDegradedReason`, which the reference
    /// window's search state reads live) and publishes the advisory through
    /// `publishDictionarySearchAdvisory`: a host that cannot build the derived
    /// index is degraded the moment the app launches, long before a session
    /// exists, so the notice cannot wait for Start.
    ///
    /// The no-argument form drives the model's injected
    /// `dictionaryPreparation`; the parameterized form is the body over
    /// explicit store operations. `AppModel.init` calls the no-argument form,
    /// so a test can inject the launch preparation instead of the real store.
    func prepareDictionaries() {
        prepareDictionaries(
            prepare: dictionaryPreparation.prepare,
            prepareJMDict: dictionaryPreparation.prepareJMDict,
            jmdictSearchDegradation: dictionaryPreparation.jmdictSearchDegradation
        )
    }

    /// The parameterized body behind the no-argument launch kick, over
    /// explicit store operations.
    func prepareDictionaries(
        prepare: @escaping () async throws -> URL,
        prepareJMDict: @escaping () async throws -> URL,
        jmdictSearchDegradation: @escaping () -> String? = {
            DictionaryStore.shared.jmdictIndexDegradationReason
        }
    ) {
        let artifacts = [
            DictionaryArtifact(
                kind: .tokenizer,
                prepare: prepare,
                log: "[dictionary] first-launch build failed; text stays unannotated"
            ),
            DictionaryArtifact(
                kind: .jmDict,
                prepare: prepareJMDict,
                log: "[jmdict] first-launch build failed; lookups stay unavailable"
            )
        ]
        for artifact in artifacts {
            Task { [weak self] in
                do {
                    _ = try await artifact.prepare()
                    self?.dictionaryArtifactDidBecomeReady(artifact.kind)
                    if artifact.kind == .jmDict, let reason = jmdictSearchDegradation() {
                        // The launch preparation can only discover a
                        // degradation; it never retires one, because nothing
                        // in a fresh process has posted the advisory yet.
                        // Record the verdict the reference window's search
                        // state reads live, then post the standing advisory.
                        self?.dictionarySearchDegradedReason = reason
                        self?.publishDictionarySearchAdvisory(reason: reason)
                    }
                } catch {
                    print("\(artifact.log): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Session-start gate: a session must never run while furigana or
    /// dictionary lookups are silently missing, so both databases are confirmed
    /// usable before capture begins — adopted if current, built if not. The
    /// launch-time kick (`prepareDictionaries`, above) usually gets there
    /// first; this coalesces behind in-flight builds on the store's queue.
    ///
    /// The derived gloss index is deliberately not part of the gate: a host
    /// whose SQLite cannot create it promotes an index-less database instead of
    /// failing the install, and this gate turns that into the standing search
    /// advisory rather than blocking capture. A database or tokenizer the store
    /// genuinely cannot prepare still throws, so the start fails visibly in the
    /// status bar and pressing Start again retries.
    ///
    /// The no-argument form drives the model's injected `dictionaryPreparation`;
    /// the parameterized form is the test seam over the same body.
    func ensureDictionaryReady() async throws {
        try await ensureDictionaryReady(
            prepare: dictionaryPreparation.prepare,
            prepareJMDict: dictionaryPreparation.prepareJMDict,
            jmdictSearchDegradation: dictionaryPreparation.jmdictSearchDegradation
        )
    }

    func ensureDictionaryReady(
        prepare: @escaping () async throws -> URL,
        prepareJMDict: @escaping () async throws -> URL,
        jmdictSearchDegradation: @escaping () -> String? = {
            DictionaryStore.shared.jmdictIndexDegradationReason
        }
    ) async throws {
        isPreparingDictionary = true
        defer { isPreparingDictionary = false }
        _ = try await prepare()
        dictionaryArtifactDidBecomeReady(.tokenizer)
        _ = try await prepareJMDict()
        dictionaryArtifactDidBecomeReady(.jmDict)
        adoptDictionarySearchVerdict(reason: jmdictSearchDegradation())
    }

    /// Adopts the gate's gloss-search verdict after a successful preparation:
    /// records it as the model's observable state (the reference window's
    /// search state reads it live, so an open window gains or drops the note
    /// without being recreated), posts the standing advisory on a host that
    /// cannot build the index, and retires a stale advisory when a later
    /// preparation found a searchable database.
    ///
    /// The card is keyed, so repeated preparations refresh it in place instead
    /// of stacking duplicates. It is standing: session teardown clears the
    /// session-scoped stack, but this condition outlives the session, so
    /// sweeping it would make a degraded host look healthy until the next
    /// Start. Dismissing it by hand is allowed and lasts until the next
    /// preparation re-posts it.
    private func adoptDictionarySearchVerdict(reason: String?) {
        // Recorded before the branch: a healthy later gate must clear the
        // observable verdict, not only retire the card.
        dictionarySearchDegradedReason = reason
        guard let reason else {
            toasts.dismiss(key: ToastKey.dictionarySearchDegraded)
            return
        }
        publishDictionarySearchAdvisory(reason: reason)
    }

    /// Posts the standing gloss-search advisory. A host that cannot build the
    /// derived index is degraded from the moment the app prepares the
    /// dictionary, not from the first Start, so both the launch-time
    /// preparation and the session-start gate publish it. Scoped to
    /// English-meaning (gloss) search: headword, reading, and romaji search
    /// still work without the index, and the reference window's note says the
    /// same thing.
    private func publishDictionarySearchAdvisory(reason: String) {
        toasts.post(
            key: ToastKey.dictionarySearchDegraded, style: .yellowPersistent,
            title: "English search unavailable",
            body: "Search by English meaning is unavailable on this macOS — headword "
                + "and reading search, lookups, and furigana still work.\n\(reason)",
            isClosable: true, isStanding: true
        )
    }

    /// A dictionary artifact became usable: on its first readiness this
    /// process, drop any segment renders computed without it and bump the
    /// observable revision so mounted transcript rows rebuild (their
    /// equatable view includes the revision). A later preparation of the same
    /// artifact — every Start adopts the already-ready store — is a no-op:
    /// clearing the cache then would discard the scroll-back renders for no
    /// state change. Degraded renders are never cached, so this is a refresh
    /// signal, not a correctness fix for the store.
    func dictionaryArtifactDidBecomeReady(_ kind: DictionaryArtifactKind) {
        guard readyDictionaryArtifacts.insert(kind).inserted else { return }
        ReadingAnnotator.invalidateSharedSegmentCache()
        dictionaryRevision &+= 1
    }
}

/// Favorites as the UI sees them: the star behind every dictionary header,
/// and the matcher the transcript hands to each rendered segment. A thin
/// forwarder over `FavoritesStore` — the data, the cap, and the matching
/// rules live there; this file only owns the *outcomes* (which notice or
/// toast each result deserves, and whether a press needs asking about).
extension AppModel {
    /// Removes `headword` once its confirmation has been answered. A removal
    /// that succeeds is silent — the alert already said what happened, and a
    /// pill would only cover the transcript. A removal the store could not
    /// perform is the opposite case: nothing changed on screen, so it reports
    /// itself the same way the add path does.
    func confirmFavoriteRemoval(headword: String) {
        if case .failed = favorites.remove(headword: headword) {
            postUnavailable()
        }
    }

    /// The one surface a broken store has. Persistent and red, because it is a
    /// fault rather than an outcome, and keyed so it replaces itself in place
    /// instead of stacking on every failed star press.
    private func postUnavailable() {
        toasts.post(
            key: ToastKey.favorites, style: .redPersistent,
            title: "Favorites unavailable",
            body: "The favorites list could not be updated. Remove "
                + "favorites.sqlite from Application Support to start over."
        )
    }

    /// Stars the displayed entry's headword — the entry every dictionary host
    /// has in hand. A thin forwarder to the headword form below, which is the
    /// one that owns the outcomes.
    @discardableResult
    func toggleFavorite(_ entry: JMDictEntry) -> FavoriteToggle {
        toggleFavorite(headword: FavoriteIdentity.headword(of: entry), reading: entry.reb)
    }

    /// Stars `headword`, read in `reading`. The one star press, and the only
    /// place its outcome is decided — a notice for an add or a refusal, a toast
    /// for a broken store — so the popover, the sidebar card, and a dictionary
    /// search row cannot disagree about what a press reports.
    ///
    /// An entry that is already a favorite does not un-star on this press: it
    /// reports `.pendingRemoval(headword)`, changes nothing, and the window
    /// raises the confirmation from its single slot — hosts only forward the
    /// headword, so the popover and the card, mounted together for one lookup,
    /// cannot both present.
    ///
    /// Identity is the headword alone, and every caller derives it the same
    /// way (kanji writing when present, else the reading — an empty spelling
    /// counts as absent), so homographs sharing a `keb` share one row and one
    /// star state: they are the same word.
    @discardableResult
    func toggleFavorite(headword: String?, reading: String?) -> FavoriteToggle {
        // Every JMDict row carries at least one `reb`, so a nil or empty
        // headword only arrives from a hand-built entry; it stays silent
        // rather than blaming a store that is fine, and names nothing the
        // user could act on.
        guard let headword, !headword.isEmpty else { return .failed }
        if favorites.snapshot.identity.isFavorite(headword: headword) {
            return .pendingRemoval(headword: headword)
        }
        let outcome = favorites.add(FavoriteWord.starred(
            headword: headword, reading: reading
        ))
        switch outcome {
        case .added:
            notices.post(message: "Added to favorites", tone: .confirm)
        case .limitReached:
            notices.post(
                message: "Favorites are full (\(FavoritesStore.limit)) — "
                    + "remove one to add another",
                tone: .warning
            )
        case .failed:
            postUnavailable()
        default:
            // `.unchanged`, `.removed`, and `.pendingRemoval` cannot arrive:
            // the guard above returns for an already-starred word, `add`
            // answers that same membership check, and nothing here deletes.
            // All would be silent anyway.
            break
        }
        return outcome
    }

    /// Membership of the displayed entry — derived from the entry on every
    /// render, never carried over from a previous selection. A related-pill
    /// promotion repins both hosts, and a cached value would show the
    /// pre-promotion entry's membership for as long as it survived.
    func isFavorite(_ entry: JMDictEntry) -> Bool {
        favorites.snapshot.identity.isFavorite(entry)
    }

    /// Whether a fallback pill leads with a favorited entry — the pill
    /// star's probe. Promotion already moved an eligible favorite to the
    /// front, so a favorited lead is the pill's starred word; a favorite
    /// matched through another spelling stays behind the lead.
    func isFavoriteLead(_ result: LookupResult) -> Bool {
        favorites.snapshot.identity.leads(result)
    }

    /// The per-segment probe the transcript, live strip, and HUD pass down.
    /// A fresh closure per access: the closure itself carries no observable
    /// state, which is why membership changes travel as `favorites.snapshot`
    /// instead.
    var favoriteSegmentMatcher: (ReadingSegment) -> Bool {
        let store = favorites
        return { segment in store.matches(segment: segment) }
    }
}
