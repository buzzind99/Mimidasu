// The bulk archive-translation surface of `AppModel`: the job, its engine
// resolver and landing sink, and the archiving toast card.
//
// **Seam rule:** a feature file that outgrows 600 **code** lines splits at the
// next feature boundary — never mid-feature, never because it grew more
// documentation.

// Bulk archive-translation surface of `AppModel`: owns the job, wires its
// engine resolver and landing sink, and turns the job's events into the
// archiving toast card (progress that morphs into the run's summary) and
// the cancel points. The per-row lane stays the single-sentence surface;
// the job owns the batch mode, and `archiveTranslationRunning` keeps the
// two from ever flying through one session-backed engine at once.

extension AppModel {
    /// Wires the bulk job's engine resolver, landing sink, and event
    /// reporter. Called once from `init`, after the coordinators exist.
    func wireArchiveTranslationJob() {
        archiveTranslationJob.resolveEngine = { [weak self] engine, target in
            guard let self else { return .cancelled }
            return await retranslate.resolveArchiveJobEngine(
                selection: engine, target: target
            )
        }
        archiveTranslationJob.land = { [weak self] sessionID, index, translation in
            guard let self else { return .lostWrite }
            return landArchiveTranslation(
                sessionID: sessionID, index: index, translation: translation
            )
        }
        archiveTranslationJob.onEvent = { [weak self] event in
            self?.handleArchiveTranslationEvent(event)
        }
        // Credential-equality revocation: the credential the engine was
        // built with is captured at resolution — this closure only
        // supplies the pre-resolution baseline for resolutions that carry
        // none — and the stored key is re-read before each send, so a
        // rotation or deletion stops the run instead of sending on a
        // credential the user already replaced.
        archiveTranslationJob.captureCredential = { [weak self] provider in
            self?.translationSettings.key(for: provider)
        }
        archiveTranslationJob.credentialStillValid = { [weak self] provider, captured in
            guard let self else { return true }
            return translationSettings.key(for: provider) == captured
        }
        // Live read, not a run-start snapshot: the job re-reads the bound
        // at each refill gate, so lowering the setting stops new launches
        // mid-run while airborne work still lands.
        archiveTranslationJob.concurrencyBound = { [weak self] in
            self?.translationSettings.archiveConcurrencyLevel.rawValue ?? 1
        }
    }

    // MARK: - Commands

    /// Starts a bulk run for one language through `engine` — the archive
    /// engine picker's action and the cloud disclosure's confirm callback.
    /// The scope derives from the same entries snapshot the walk uses:
    /// missing sentences fill, a fully-translated set re-sends the whole
    /// session as a fresh full pass. The claim refuses while a run is active;
    /// a session no longer in the archive reports that instead of claiming.
    func beginArchiveTranslation(engine: RetranslateEngine, lang: String, sessionID: Int64) {
        guard !importLockActive else {
            postImportStickyCard(key: ToastKey.fileImportManualKick, notice: FileImportCopy.manualKickLocked)
            return
        }
        let entries: [SessionEntry]
        if let opened = pane.openArchive, opened.id == sessionID {
            // The pane's rows carry every landing since the archive opened.
            entries = pane.entries
        } else {
            switch archive.sessionResult(id: sessionID) {
            case let .success(.some(stored)):
                entries = stored.entries
            case .success(nil):
                postArchiveTranslationUnavailable(
                    body: "This session is no longer in the archive."
                )
                return
            case let .failure(failure):
                postArchiveTranslationUnavailable(body: Self.retryableUnavailableBody(failure))
                return
            }
        }
        let translated = Self.translatedIndexes(in: entries, lang: lang)
        let scope: ArchiveTranslationJob.Scope =
            translated.count >= entries.count && !entries.isEmpty ? .all : .missing
        claimAndRunArchiveTranslation(
            ArchiveTranslationJob.Request(
                sessionID: sessionID,
                lang: lang,
                engine: engine,
                sentences: entries.map(\.sentence),
                translated: translated,
                scope: scope
            )
        )
    }

    /// The open archive's spelling, for the banner and existing callers.
    func beginArchiveTranslation(engine: RetranslateEngine, lang: String) {
        guard let sessionID = pane.openSessionID else { return }
        beginArchiveTranslation(engine: engine, lang: lang, sessionID: sessionID)
    }

    /// The failure summary's Retry action: re-runs the same language and
    /// engine over exactly the failed sentences, in index order, without
    /// re-raising the cloud disclosure. Rebuilt from the previous run's
    /// captured request, so it works whether or not that session is still
    /// open.
    func retryFailedArchiveTranslation() {
        guard !importLockActive else {
            postImportStickyCard(key: ToastKey.fileImportManualKick, notice: FileImportCopy.manualKickLocked)
            return
        }
        guard !archiveTranslationJob.isBusy,
              let run = archiveTranslationJob.lastRun,
              !archiveTranslationJob.failureIndexes.isEmpty
        else { return }
        // The preflight reads the whole session, not just its summary: a
        // faulted entries read must refuse here, before the run claims and
        // spends engine calls on a session whose stored sentences cannot
        // currently be read back. The run itself still walks the captured
        // request sentences.
        switch archive.sessionResult(id: run.request.sessionID) {
        case .success(.some):
            break
        case .success(nil):
            postArchiveTranslationUnavailable(
                body: "This session is no longer in the archive."
            )
            return
        case let .failure(failure):
            postArchiveTranslationUnavailable(body: Self.retryableUnavailableBody(failure))
            return
        }
        claimAndRunArchiveTranslation(
            ArchiveTranslationJob.Request(
                sessionID: run.request.sessionID,
                lang: run.request.lang,
                engine: run.request.engine,
                sentences: run.request.sentences,
                translated: run.request.translated,
                scope: .failedOnly(Set(archiveTranslationJob.failureIndexes))
            )
        )
    }

    /// The archive picker's start request: refused while a run is claimed or
    /// another cloud-disclosure intent is held (the raise would clobber it
    /// and swap the presented sheet's content mid-flight). An Apple-tier
    /// engine pick starts its run directly, and an external engine pick
    /// stages the run for the disclosure whose confirm callback starts it.
    func requestArchiveTranslation(
        engine: RetranslateEngine, lang: String, sessionID: Int64,
        presenter: ArchiveDisclosurePresenter
    ) {
        // Under the import lock a staged disclosure would silently die
        // with the run it can never start; refuse with the sticky card.
        guard !importLockActive else {
            postImportStickyCard(key: ToastKey.fileImportManualKick, notice: FileImportCopy.manualKickLocked)
            return
        }
        guard !archiveTranslationJob.isBusy, translationSession.providerAwaitingDisclosure == nil else {
            return
        }
        if let provider = engine.provider {
            translationSession.providerAwaitingDisclosure = .archiveTranslation(
                provider, lang: lang, session: sessionID, presenter: presenter
            )
        } else {
            beginArchiveTranslation(engine: engine, lang: lang, sessionID: sessionID)
        }
    }

    /// The open archive's spelling at the main window, for the banner.
    func requestArchiveTranslation(engine: RetranslateEngine, lang: String) {
        guard let sessionID = pane.openSessionID else { return }
        requestArchiveTranslation(
            engine: engine, lang: lang, sessionID: sessionID, presenter: .mainWindow
        )
    }

    /// Stops the run in flight — no new sentence starts, whatever is
    /// airborne still lands (partial results stay stored) — and dismisses
    /// the run's card: a canceled run posts no summary. The dismissal is
    /// unconditional, because the failure summary card outlives the finished
    /// run.
    func cancelArchiveTranslation() {
        if archiveTranslationJob.isBusy {
            archiveTranslationJob.cancel()
        }
        toasts.dismiss(key: ToastKey.archiveTranslation)
    }

    // MARK: - Internals

    /// The one start path: begin (the derived scope) and retry-failed (the
    /// explicit failure set) both land here. A live capture refuses: the
    /// run's writes belong to stored rows, and the archive surfaces are
    /// blocked anyway. The request is built first, then claimed
    /// synchronously — the run reads as claimed from this instant — and
    /// finally the async walk starts.
    @discardableResult
    func claimAndRunArchiveTranslation(_ request: ArchiveTranslationJob.Request) -> Bool {
        guard canOpenArchivedSession, archiveTranslationJob.claim(request) else { return false }
        // A claimed run supersedes this session's stale revocation card and
        // the import kick card, even when resolution ends it before a start
        // (unavailable or cancelled).
        dismissTranslationRevokedCard(sessionID: request.sessionID)
        toasts.dismiss(key: ToastKey.fileImportKick)
        Task { [archiveTranslationJob] in
            await archiveTranslationJob.run()
        }
        return true
    }

    /// The unavailable card for a bulk start that never claimed: a genuinely
    /// missing session reads as deleted; a faulted store reads as retryable
    /// (see `retryableUnavailableBody`).
    private func postArchiveTranslationUnavailable(body: String) {
        toasts.post(
            key: ToastKey.archiveTranslation, style: .yellowAuto,
            title: "Archive translation unavailable", body: body
        )
    }

    /// Copy for a faulted preflight read: the session may still be there
    /// once the read works again, so nothing here claims it is gone.
    private static func retryableUnavailableBody(_ failure: ArchiveStore.ReadFailure) -> String {
        switch failure {
        case .openFailed:
            "The session store couldn't be opened. Try again in a moment."
        case .readFailed:
            "This session couldn't be read. Try again in a moment."
        }
    }

    /// The archive window's close declines only the intents its own rows
    /// staged; a main-window intent stays for its sheet.
    func declineArchiveWindowDisclosure() {
        if case .archiveTranslation(_, _, _, .archiveWindow) = translationSession.providerAwaitingDisclosure {
            translationSession.declineDisclosure()
        }
    }

    private static func translatedIndexes(
        in entries: [SessionEntry], lang: String
    ) -> Set<Int> {
        Set(entries.filter { entry in
            entry.translation(for: lang) != nil
        }.map { entry in
            entry.sentence.index
        })
    }

    /// Lands one bulk result through the one write-back seam, keyed by the
    /// session id the job passes from its captured request (so an airborne
    /// result at close time still persists): the row swap happens only when
    /// the write landed and the pane still shows that archive. A lost write
    /// posts the run's archive warning and reports `.lostWrite`, making the
    /// sentence a retryable failure in the job's accounting — the row keeps
    /// its previous text, so the display never claims a translation the store
    /// lacks. A stored write reports whether the pane displayed it.
    private func landArchiveTranslation(
        sessionID: Int64, index: Int, translation: SentenceTranslation
    ) -> ArchiveTranslationJob.ArchivedLanding {
        guard writeBackTranslation(translation, index: index, session: sessionID) else {
            // The run's row vanishing mid-flight is expected when the run was
            // cancelled; only a genuine fault reports.
            if !archiveTranslationJob.isCancelled {
                reportArchiveWriteFailure()
            }
            return .lostWrite
        }
        let displayed = pane.land(
            translation, index: index, expecting: .archived(sessionID)
        )
        return .stored(displayed: displayed)
    }

    /// Posts the archive warning once per run: repeats are skipped while the
    /// card is up, and nothing latches — the per-session write latch belongs
    /// to the live recording, so a later run reports its own failures.
    private func reportArchiveWriteFailure() {
        let warningVisible = toasts.toasts.contains { toast in
            toast.key == ToastKey.archiveUnavailable
        }
        guard !warningVisible else { return }
        postArchiveWriteWarning(
            body: Self.lostTranslationWriteWarning,
            isClosable: true
        )
    }

    // MARK: - Event reporting

    private func handleArchiveTranslationEvent(_ event: ArchiveTranslationJob.Event) {
        switch event {
        case let .started(total):
            dismissTranslationRevokedCard()
            postArchiveTranslationProgress(processed: 0, total: total)
        case let .progress(processed, total):
            postArchiveTranslationProgress(processed: processed, total: total)
        case let .finished(sessionID, lang, translated, failedIndexes):
            dismissTranslationRevokedCard(sessionID: sessionID)
            postArchiveTranslationSummary(
                sessionID: sessionID, lang: lang,
                translated: translated, failedIndexes: failedIndexes
            )
        case .cancelled:
            toasts.dismiss(key: ToastKey.archiveTranslation)
        case let .unavailable(reason):
            // The run's own card, not the lane's retry key: a first-time
            // Translate must not read as a re-translation.
            toasts.post(
                key: ToastKey.archiveTranslation, style: .yellowAuto,
                title: "Archive translation unavailable", body: reason
            )
        case let .revoked(provider, translated):
            postTranslationRevokedCard(provider: provider, translated: translated)
        }
    }

    /// The sticky revocation card: the run's progress card dismisses, and
    /// a closable standing card names the provider, the landed count, and
    /// the resume step. Keyed per session so a later run's card replaces
    /// only its own.
    private func postTranslationRevokedCard(provider: TranslationProvider?, translated: Int) {
        toasts.dismiss(key: ToastKey.archiveTranslation)
        guard let run = archiveTranslationJob.lastRun else { return }
        let notice = FileImportCopy.translationRevoked(
            providerName: provider?.displayName ?? "Provider",
            translated: translated,
            total: run.total
        )
        toasts.post(
            key: translationRevokedKey(sessionID: run.request.sessionID),
            style: .yellowPersistent,
            title: notice.title,
            body: notice.body,
            isClosable: true,
            isStanding: true
        )
    }

    /// The revocation card's key, scoped to the session its run served.
    func translationRevokedKey(sessionID: Int64) -> String {
        "translationRevoked-\(sessionID)"
    }

    /// The started-run spelling: `beginRun` sets `lastRun` before posting
    /// `.started`, so the starting run's session is the latest run's. A
    /// re-run's start supersedes the stale card a revoked run left standing.
    private func dismissTranslationRevokedCard() {
        guard let run = archiveTranslationJob.lastRun else { return }
        dismissTranslationRevokedCard(sessionID: run.request.sessionID)
    }

    /// Dismisses the revocation card for `sessionID`: the finishing run's
    /// own session rides the `.finished` event, because an empty-scope
    /// finish never begins a run and `lastRun` still names its predecessor.
    func dismissTranslationRevokedCard(sessionID: Int64) {
        toasts.dismiss(key: translationRevokedKey(sessionID: sessionID))
    }

    /// The keyed progress card: per-key dedup replaces it in place, so the
    /// bar animates instead of flashing. Cancel keeps partial results.
    private func postArchiveTranslationProgress(processed: Int, total: Int) {
        guard case let .running(status) = archiveTranslationJob.activity,
              let progress = archiveTranslationJob.runProgress
        else { return }
        let language = TargetLanguage(code: status.lang)
        // The job mutates `runProgress` before publishing the event, so
        // this synchronous read sees the paused state that triggered the
        // post; only the copy swaps — key, Cancel action, and progress
        // bar stay identical in both branches.
        let title: String
        let body: String
        if progress.isPausedForRateLimit {
            title = "Paused — rate limited"
            body = "Archive translation resumes automatically"
        } else {
            title = "Translating to \(language.nativeName)…"
            body = "\(progress.kind.markerName) · "
                + "\(processed)/\(ArchivedSessionSummary.sentenceCountText(total))"
        }
        toasts.post(
            key: ToastKey.archiveTranslation, style: .info,
            title: title,
            body: body,
            action: ToastCenter.Action(label: "Cancel") { [weak self] in
                self?.cancelArchiveTranslation()
            },
            progress: ToastCenter.ToastProgress(done: processed, total: total)
        )
    }

    /// The same card, morphed into the run's summary: the all-success
    /// variant auto-dismisses; a failure summary carries the retry action
    /// over exactly the failed sentences. The finishing run's session and
    /// language ride the event's `.finished`, because an empty-scope finish
    /// never begins a run and `lastRun` may still name a predecessor; the
    /// total comes from `lastRun` only when it belongs to this session.
    private func postArchiveTranslationSummary(
        sessionID: Int64, lang: String, translated: Int, failedIndexes: [Int]
    ) {
        let language = TargetLanguage(code: lang)
        let lastRun = archiveTranslationJob.lastRun
        let total = if let lastRun, lastRun.request.sessionID == sessionID {
            lastRun.total
        } else {
            translated + failedIndexes.count
        }
        // A run stopped mid-session finishes with sentences it never
        // attempted; naming them keeps a partial run from reading as a
        // full success. An empty-scope finish attempted nothing, so it
        // has no remainder to name.
        let attempted = translated + failedIndexes.count
        let remaining = total - attempted
        if failedIndexes.isEmpty {
            if remaining > 0, attempted > 0 {
                toasts.post(
                    key: ToastKey.archiveTranslation, style: .info,
                    title: "Archive translation finished",
                    body: "\(translated)/\(total) translated to \(language.nativeName)"
                        + " · \(remaining) not attempted — re-run to continue",
                    action: continueAction(sessionID: sessionID, lang: lang, lastRun: lastRun)
                )
            } else {
                toasts.post(
                    key: ToastKey.archiveTranslation, style: .info,
                    title: "Archive translation finished",
                    body: "Translated \(ArchivedSessionSummary.sentenceCountText(translated)) "
                        + "to \(language.nativeName)"
                )
            }
        } else {
            let remainderText = remaining > 0
                ? " · \(remaining) not attempted — re-run to continue" : ""
            toasts.post(
                key: ToastKey.archiveTranslation, style: .info,
                title: "Archive translation finished",
                body: "\(translated)/\(total) translated to "
                    + "\(language.nativeName) · \(failedIndexes.count) failed\(remainderText)",
                action: ToastCenter.Action(label: "Retry failed sentences") { [weak self] in
                    self?.retryFailedArchiveTranslation()
                }
            )
        }
    }

    /// The partial-success summary's resume action: re-enters through the
    /// missing-scope begin so only the unattempted sentences send. No
    /// matching run means no captured engine to resume through, so the
    /// card stays copy-only.
    private func continueAction(
        sessionID: Int64, lang: String, lastRun: ArchiveTranslationJob.LastRun?
    ) -> ToastCenter.Action? {
        guard let lastRun, lastRun.request.sessionID == sessionID else { return nil }
        let engine = lastRun.request.engine
        return ToastCenter.Action(label: "Continue") { [weak self] in
            self?.beginArchiveTranslation(engine: engine, lang: lang, sessionID: sessionID)
        }
    }
}
