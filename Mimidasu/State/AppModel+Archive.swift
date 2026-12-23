import Foundation

// The archive surface of `AppModel`: the live session's continuous persistence,
// the launch sweep, archive mode (open/close in the transcript pane), the
// promote/rename/delete commands, and the write-back seam archive mode and
// bulk runs funnel through.
//
// **Seam rule:** a feature file that outgrows 600 **code** lines splits at the
// next feature boundary — never mid-feature, never because it grew more
// documentation.

/// Archive surface of `AppModel`: the live session's continuous persistence,
/// the launch sweep, archive mode (open/close in the transcript pane), and
/// the promote/rename/delete commands behind the archive window and the
/// opened banner.
extension AppModel {

    // MARK: - Continuous persistence (live session)

    /// Persists one finalized sentence of the live session. The first
    /// success creates the `recording` row (empty sessions never create
    /// one); the first failure latches the recording's write verdict for the
    /// rest of the session, posts one warning toast, and keeps transcribing.
    /// The module gates on the session's write window like every other live
    /// producer: a sentence that outlives the finalize must not create a row
    /// nothing will close.
    func persistSentence(_ sentence: Sentence) {
        // The metadata is assigned by `SessionController.begin` before any
        // chunk can flow, so it is always present when a sentence lands.
        guard let metadata = sessionController.sessionMetadata else { return }
        // Queued, not written: the module owns the row id and the FIFO order
        // that keeps this append ahead of the pause sync and translation
        // upserts that may follow it.
        liveRecording.append(sentence: sentence, metadata: metadata)
    }

    /// Finalizes the live recording as a Recent. Returns whether a row was
    /// finalized — the post-stop toast's gate. The module owns the
    /// close → drain → forget ordering; this composition supplies the one
    /// finalize step (the projection refresh) and the warning for a lost
    /// finalize, and persists nothing once the session's writes failed (or
    /// the store is terminally degraded).
    @discardableResult
    func finalizeLiveSession(durationMS: Int) async -> Bool {
        let outcome = await liveRecording.finish { row in
            !archive.isDegraded
                && archiveProjection.finalize(
                    session: row, durationMS: durationMS, saved: false
                )
        }
        switch outcome {
        case .finalized:
            return true
        case .noRow, .abandoned:
            // Nothing to finalize, or a pre-finalize write was already lost
            // and warned about. Either way there is no new card to post.
            return false
        case .finalizeLost:
            latchArchiveWriteFailure(
                body: "The session store couldn't be written to. "
                    + "This session wasn't added to the archive."
            )
            return false
        }
    }

    /// Launch sweep: a `recording` row left by an unclean exit becomes an
    /// Interrupted recent before anything can list the archive.
    func sweepArchivesOnLaunch() {
        guard archiveProjection.sweepInterrupted() else { return }
    }

    /// Whether session persistence can be trusted this session: the terminal
    /// open failure and the per-session write verdict both make it false.
    /// While unavailable the stop prompt is skipped and stop persists nothing.
    var archiveAvailable: Bool {
        !archive.isDegraded && !liveRecording.isFailed
    }

    /// The one body for a live session whose archive writes failed: a
    /// sentence append and a translation write-back share the consequence.
    static let liveArchiveWriteFailureWarning =
        "The session store couldn't be written to. "
            + "Sessions can't be saved or listed; transcription continues."

    /// Latches the live session's write failure — the one-shot warning for a
    /// session whose persistence can no longer be trusted — and posts it.
    /// The latch itself lives in the recording module; this is the
    /// composition's one reporting path for it (the writer's failure callback
    /// and the lost finalize both route here).
    func latchArchiveWriteFailure(body: String) {
        liveRecording.status.latch()
        postArchiveWriteWarning(body: body)
    }

    /// Posts the archive-unavailable warning without latching: a per-operation
    /// archive-mode write can fail without disabling the live session's
    /// persistence. `isClosable` is opt-in because the live session's warning
    /// is a condition to fix, not a transient card to wave away.
    func postArchiveWriteWarning(body: String, isClosable: Bool = false) {
        toasts.post(
            key: ToastKey.archiveUnavailable, style: .yellowPersistent,
            title: "Archive unavailable", body: body, isClosable: isClosable
        )
    }

    /// The post-stop toast carrying the archive window's View action.
    func postArchivedRecentToast() {
        toasts.post(
            key: ToastKey.archiveRecent, style: .yellowAuto,
            title: "Saved to Recent",
            body: "Kept with the last 10 recent sessions — "
                + "open the archive to save it permanently.",
            action: ToastCenter.Action(label: "View") {
                NotificationCenter.default.post(name: .mimidasuOpenArchiveWindow, object: nil)
            }
        )
    }

    // MARK: - Archive mode

    /// Whether a stored session can be opened right now: browsing and
    /// managing always work, but opening a transcript is blocked while any
    /// session is live-ish (the archive window shows an inline hint then).
    var canOpenArchivedSession: Bool {
        !SessionPhaseMachine.isLiveOrStopping(phase) && !importLockActive
    }

    /// Opens a stored session read-only into the transcript pane: rows and
    /// metadata swap, dictionary anchors reset, HUD/overlay force-hide, the
    /// session-clock anchors and lag clear, and the re-translate lane
    /// generation turns over. Re-opening the session already in the pane is a no-op —
    /// its bulk run (and card) stays untouched. A bulk run over a different
    /// archive keeps running (its airborne result still persists under its
    /// own id), and a pending main-window pick for the previous archive
    /// clears with the swap.
    @discardableResult
    func openArchiveSession(id: Int64) -> Bool {
        guard canOpenArchivedSession else { return false }
        // The window's "back to pane" move: nothing swaps, so the running
        // bulk job and its card must survive.
        if pane.openSessionID == id {
            return true
        }
        guard pane.openSession(id: id) else { return false }
        // The main window's sheet is leaving the pane with the previous
        // archive; the archive window's own intents and other kinds stay.
        if case .archiveTranslation(_, _, _, .mainWindow) = translationSession.providerAwaitingDisclosure {
            translationSession.providerAwaitingDisclosure = nil
        }
        // The transcript swapped under the pane: the dictionary anchors and
        // any in-flight lookup belong to the previous rows.
        tapLookup.clear()
        hudPinnedIndex = nil
        hideOverlays()
        // The SESSION card is hidden in archive mode; closing restores the
        // idle card state, so the live-session clock anchors go now.
        sessionStartedAt = nil
        sessionEndedAt = nil
        captureLostAt = nil
        latency.reset()
        retranslate.archiveWillOpen()
        return true
    }

    /// Closes the opened archive: the pane empties (no restore) and the
    /// lane generation turns over again so no straggler lands on the next
    /// archive's rows. A bulk run in flight keeps running (its landed rows
    /// stay stored); the viewing language and a pending main-window
    /// archive-translation pick clear with the archive.
    func closeArchive() {
        guard pane.openSessionID != nil else { return }
        if case .archiveTranslation(_, _, _, .mainWindow) = translationSession.providerAwaitingDisclosure {
            translationSession.providerAwaitingDisclosure = nil
        }
        pane.closeSession()
        // The pane emptied: anchors and in-flight lookups belong to the
        // closed archive's rows.
        tapLookup.clear()
        retranslate.archiveWillClose()
    }

    /// Whether the pane holds a stopped live transcript that can be cleared back
    /// to the empty pane: rows present, no archive open, no live-ish session,
    /// and no import holding the pane.
    var canClearTranscript: Bool {
        // Entries read last so the rendering leaf subscribes to the transcript only once the session has stopped (short-circuit).
        !SessionPhaseMachine.isLiveOrStopping(phase) && pane.openSessionID == nil
            && !importLockActive && !pane.entries.isEmpty
    }

    /// Whether clearing must ask first: only when the stopped session's
    /// archive writes can't be trusted (degraded store or a latched lost
    /// write). A fully saved transcript clears in one click, like closing
    /// an archive; an untrusted one asks because clearing may lose
    /// sentences that never landed (already-written ones reappear next
    /// launch as Interrupted).
    var shouldConfirmClearTranscript: Bool {
        canClearTranscript && !archiveAvailable
    }

    /// Clears the stopped live transcript from the pane back to the empty pane
    /// (no restore; a saved session stays in the archive). Anchors, the HUD pin,
    /// overlays, and the session clock (anchors and lag) reset with the rows,
    /// and the re-translate lane retires so nothing lands on the emptied pane.
    func clearTranscript() {
        guard canClearTranscript else { return }
        pane.closeSession()
        tapLookup.clear()
        hudPinnedIndex = nil
        hideOverlays()
        sessionStartedAt = nil
        sessionEndedAt = nil
        captureLostAt = nil
        latency.reset()
        retranslate.transcriptWillClear()
    }

    /// Selects the opened archive's viewing language — view-only: the
    /// stored translations are untouched.
    func selectArchiveViewingLanguage(_ lang: String) {
        guard pane.openSessionID != nil else { return }
        pane.selectViewingLanguage(lang)
    }

    /// Adds a language to a stored session: membership persists from this
    /// moment, before any translation lands (a 0/N chip). When the session
    /// is the opened one, the added language also becomes the viewing
    /// language. Returns whether the membership write landed.
    @discardableResult
    func addArchiveLanguage(id: Int64, lang: String) -> Bool {
        guard archiveProjection.addLanguage(id: id, lang: lang) else { return false }
        if pane.openSessionID == id {
            pane.selectViewingLanguage(lang)
        }
        return true
    }

    /// The one language-set value for a stored summary. Reads the runtime
    /// target catalog so the addability rule observes the probe.
    func archiveLanguageSet(for summary: ArchivedSessionSummary) -> ArchiveLanguageSet {
        ArchiveLanguageSet(
            summary: summary,
            targets: appleTranslationAvailability.targets,
            targetsLoaded: appleTranslationAvailability.isLoaded
        )
    }

    /// The opened archive's language set, or nil with no archive open.
    var openArchiveLanguageSet: ArchiveLanguageSet? {
        guard let summary = archiveProjection.openSummary else { return nil }
        return archiveLanguageSet(for: summary)
    }

    // MARK: - Archive window commands

    /// Promotes a recent to the permanent Saved tier. One click, no
    /// confirmation; when the session is also open, the projection's refresh
    /// updates the banner from the same summary read.
    func promoteArchive(id: Int64) {
        guard archiveProjection.promote(id: id) else {
            postArchiveWriteWarning(
                body: "The session store couldn't be written to. This session wasn't saved.",
                isClosable: true
            )
            return
        }
    }

    /// The opened banner's save icon: promotes whatever it displays, when it
    /// is still a Recent.
    func saveOpenArchive() {
        guard let summary = pane.openArchive?.summary, !summary.saved else { return }
        promoteArchive(id: summary.id)
    }

    /// Renames a stored session (Recent or Saved alike); an empty name
    /// clears back to the auto-title. Tier, eviction, ordering, and
    /// timestamps are unaffected. When the session is also open, the
    /// projection's refresh updates the banner from the same summary read.
    func renameArchive(id: Int64, name: String?) {
        guard archiveProjection.rename(id: id, name: name) else {
            postArchiveWriteWarning(
                body: "The session store couldn't be written to. This rename wasn't applied.",
                isClosable: true
            )
            return
        }
    }

    /// Deletes a stored session, closing it first when it is the one open.
    /// Refused while that session is the run's target: the walk would lose
    /// its rows mid-flight.
    func deleteArchive(id: Int64) {
        guard !archiveTranslationJob.isBusy(sessionID: id, lang: nil) else { return }
        if pane.openSessionID == id {
            closeArchive()
        }
        guard archiveProjection.delete(id: id) else {
            postArchiveWriteWarning(
                body: "The session store couldn't be written to. This session wasn't deleted.",
                isClosable: true
            )
            return
        }
        dismissTranslationRevokedCard(sessionID: id)
    }
}

// The write-back seam archive mode and bulk runs funnel through — one upsert
// through the archive projection, whose landed write refreshes the listed row
// and/or the open summary from one read, plus one landed report. The live
// recording writes its landings through `LiveRecording` instead (a
// `recording` row is never listed), and its callers keep their row swaps and
// their own warning policies (archive-mode cards closable; the live latch
// persistent).

extension AppModel {
    /// The one shared body for a translation whose store write was lost —
    /// the archive-mode card's copy. The live latch names its own, wider
    /// consequence instead.
    static let lostTranslationWriteWarning =
        "The session store couldn't be written to. "
            + "This translation wasn't added to the archive."

    /// Writes one landed translation through to `session` via the archive
    /// projection: its upsert first, whose landed write refreshes the listed
    /// row and/or the open summary from one read. Reports whether the write
    /// landed — a lost write changes nothing (no refresh), and the caller's
    /// policy decides the warning and whether its row keeps its previous
    /// text.
    @discardableResult
    func writeBackTranslation(
        _ translation: SentenceTranslation, index: Int, session: Int64
    ) -> Bool {
        guard archiveProjection.upsert(translation: translation, index: index, session: session) else {
            return false
        }
        return true
    }
}
