import Translation

// The translation surface of `AppModel`: the port conformance below, the
// landing seam, and the archive-disclosure count. The coordinators
// (`translationSession`, `retranslate`) are exposed directly — callers use
// them, not a forwarding layer here. The app model keeps phase, toasts,
// and the composed transcript pane; the coordinator reaches them through
// `TranslationSessionPort`.
//
// **Seam rule:** a feature file that outgrows 600 **code** lines splits at the
// next feature boundary — never mid-feature, never because it grew more
// documentation.

extension AppModel: TranslationSessionPort {
    // `phase` and `toasts` are stored on `AppModel`; the landing below is
    // the port's third member, and the archive checkpoints sit with it.

    /// The archived session open in the transcript pane, or nil.
    var archiveSessionID: Int64? {
        pane.openSessionID
    }

    /// The language the opened archive's pane shows: the viewing-language
    /// override when one is selected, else the stored target. Read at route
    /// time, so a row retried after the viewing language switched (or after
    /// the archive closed) re-resolves against whatever is current then.
    var archiveViewingCode: String? {
        guard let storedTarget = pane.openSessionTargetLang else { return nil }
        return pane.viewingLanguage ?? storedTarget
    }

    /// True from the bulk job's synchronous claim (engine resolution
    /// included) until the run ends — the per-row retry guard.
    var archiveTranslationRunning: Bool {
        archiveTranslationJob.isBusy
    }

    /// Lands a delivered translation on its transcript row, writing the
    /// store through the one write-back seam. Internal (not private) so
    /// tests can exercise known/unknown indexes, and named exactly like the
    /// port requirement it satisfies. Routing is the entry's decision, not
    /// the caller's: it swaps the row's same-language translation in place
    /// and appends only a genuinely new language. So a repeat, an
    /// engine-swap replay, and a manual retry all land as the fresh text —
    /// none of them can grow an `" / "` pileup.
    /// Returns whether the row took the translation: false when the
    /// transcript no longer contains the index, or when an archive-mode
    /// write failed. A failed archive write leaves the row on its previous
    /// text, so the display never shows a translation the store lacks (the
    /// callers that must not act on a vanished row — the lane's cache
    /// seeding — check the return).
    @discardableResult
    func applyTranslation(index: Int, translation: SentenceTranslation) -> Bool {
        // Cleared before the row lookup: a result whose row is gone (the
        // transcript cleared underneath it) must still retire its marker,
        // or the row stays dimmed with its retry button dead.
        retranslate.clearMarkers(at: index)
        // Archive mode: the store is the durable home of the result — the
        // row update below renders it, and a reopen must find it again.
        // A live session's recording row is durable home too, but only
        // while its writes are trusted: once the per-session latch trips,
        // sentence appends stop, so a write-back would leave an orphan row.
        // Archive mode persists synchronously, so a lost write can keep its
        // row on the previous text; the live path queues the upsert through
        // `LiveRecording` (which owns the row id) and lets a loss latch one
        // hop later without withholding the row swap. Both branches precede
        // the row lookup so a result landing while the archive is closing
        // still persists (its marker is retired either way).
        if let archiveID = archiveSessionID {
            guard writeBackTranslation(translation, index: index, session: archiveID) else {
                // The row keeps its previous text: a displayed translation
                // the store lacks would make the next run's scope disagree
                // with the summary-derived counts.
                postArchiveWriteWarning(
                    body: Self.lostTranslationWriteWarning,
                    isClosable: true
                )
                return false
            }
        } else {
            // The recording module owns the row id and the FIFO that puts
            // this upsert behind the append that creates the row, so the live
            // path only queues: the module refuses a landing outside the
            // session's write window or after a lost write.
            liveRecording.land(translation: translation, index: index)
        }
        return pane.land(translation, index: index, expecting: .live)
    }
}

// MARK: - Shared reads

extension AppModel {
    /// Translated entries only; finalized-but-untranslated sentences never
    /// enter the overlay surfaces (each row's text lands with its
    /// translation). Reads the landing-inclusive rows: a landing changes
    /// these surfaces' output without changing the transcript's structure.
    var translatedEntries: [SessionEntry] {
        pane.entriesIncludingLandings.filter { entry in entry.joinedTranslations != nil }
    }

    /// The sentences a pending archive bulk run would send — the cloud
    /// disclosure body's count line, read from the intent's own source:
    /// the opened archive for a main-window intent, the pending session's
    /// summary for an archive-window intent. Nil for the settings intents
    /// (their copy carries no count) and when the source is gone.
    func cloudDisclosureSentenceCount(_ disclosure: PendingCloudDisclosure) -> Int? {
        switch disclosure {
        case let .archiveTranslation(_, lang, _, .mainWindow):
            return openArchiveLanguageSet?.sendCount(lang)
        case let .archiveTranslation(_, lang, session, .archiveWindow):
            guard let summary = archiveProjection.summaries.first(where: { summary in
                summary.id == session
            }) else { return nil }
            return archiveLanguageSet(for: summary).sendCount(lang)
        case .providerSwitch, .retranslateEngine:
            return nil
        }
    }
}
