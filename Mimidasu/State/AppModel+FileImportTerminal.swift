import Foundation

/// What the finish-time kick claim came to: started, refused because the
/// bulk slot is busy, or refused because the stored transcript could not be
/// read for the claim.
private enum ImportKickClaim {
    case claimed
    case busy
    case recordUnavailable
}

// The import terminal stretch: one synchronous main-actor sequence from
// lock release through auto-open and the phase-2 kick, with no await
// between them — a suspension in that gap would let a queued Start or a
// deferred refresh observe a half-released state. The deferred model
// drain spawns only after the stretch returns.

extension AppModel {
    /// Routes one producer terminal. A restage keeps the lock (the job's
    /// restage fact already returned the panel to staged and detached the
    /// run); every other outcome ends the staged session and releases it.
    func handleImportTerminal(_ outcome: FileImportTerminal) {
        guard let job = stagedImport.activeJob else { return }
        switch outcome {
        case .restaged:
            stagedImport.detachRun(job)
        case .discarded:
            finishImportDiscarded(job)
        case .finalizeLost:
            finishImportFinalizeLost(job)
        case let .completed(sessionID):
            completeImportTerminal(job, sessionID: sessionID, kickEnabled: true)
        case let .interruptedKeep(sessionID):
            let failure = job.pendingFailureNotice
            completeImportTerminal(job, sessionID: sessionID, kickEnabled: false)
            if let failure {
                toasts.post(
                    key: ToastKey.fileImportFailure, style: .yellowAuto,
                    title: failure.title, body: failure.body
                )
            }
        case let .failedWithLanded(sessionID):
            let failure = job.pendingFailureNotice
            let opened = completeImportTerminal(job, sessionID: sessionID, kickEnabled: false)
            postFailedWithLandedToast(sessionID: sessionID, failure: failure, opened: opened)
        }
    }

    /// The keep-outcomes stretch: ends the staged session (releasing the
    /// lock and file access), auto-opens the finalized record, optionally
    /// kicks phase 2, then spawns the deferred model drain. The kick still
    /// runs when the open fails — it claims by session id — but never on
    /// finalize-lost. Returns whether the record was auto-opened so the
    /// copy can name the right place to translate from.
    @discardableResult
    private func completeImportTerminal(
        _ job: FileImportJob, sessionID: Int64, kickEnabled: Bool
    ) -> Bool {
        let kick = kickEnabled ? job.importKick : nil
        stagedImport.endSession(job)
        dismissImportLockCards()
        let listed = archiveProjection.summaries.contains { summary in
            summary.id == sessionID && summary.status != .recording
        }
        let opened = listed && openArchiveSession(id: sessionID)
        if !opened {
            postImportStickyCard(key: ToastKey.fileImportOpenUnavailable, notice: FileImportCopy.openUnavailable)
        }
        if let kick {
            autoKickArchiveTranslation(
                sessionID: sessionID, target: kick.target, provider: kick.provider,
                opened: opened
            )
        }
        spawnDeferredModelDrain()
        return opened
    }

    /// Direct discard and prompt-discard: the pane returns to empty, the
    /// access releases, and a racing producer failure surfaces as its
    /// own transient card after the resolution.
    private func finishImportDiscarded(_ job: FileImportJob) {
        let failure = job.pendingFailureNotice
        stagedImport.endSession(job)
        dismissImportLockCards()
        if let failure {
            toasts.post(
                key: ToastKey.fileImportFailure, style: .yellowAuto,
                title: failure.title, body: failure.body
            )
        }
        spawnDeferredModelDrain()
    }

    /// Finalize-lost: never auto-opens a recording row and never kicks;
    /// the pane empties and the sticky card names the next-launch sweep.
    private func finishImportFinalizeLost(_ job: FileImportJob) {
        stagedImport.endSession(job)
        dismissImportLockCards()
        postImportStickyCard(key: ToastKey.fileImportFinalizeLost, notice: FileImportCopy.finalizeLost)
        spawnDeferredModelDrain()
    }

    /// The lock-release card cleanup: the manual-kick card's "during
    /// import" condition no longer holds once the surface is gone.
    func dismissImportLockCards() {
        toasts.dismiss(key: ToastKey.fileImportManualKick)
    }

    func spawnDeferredModelDrain() {
        Task { @MainActor [weak self] in
            await self?.drainDeferredModelRefresh()
        }
    }

    private func postFailedWithLandedToast(
        sessionID: Int64, failure: FileImportCopy.Notice?, opened: Bool
    ) {
        let savedCount = archiveProjection.summaries
            .first { summary in summary.id == sessionID }?.sentenceCount ?? 0
        let notice = failure
            ?? FileImportCopy.interrupted(savedCount: savedCount, opened: opened)
        toasts.post(
            key: ToastKey.fileImportInterrupted, style: .info,
            title: notice.title, body: notice.body
        )
    }

    func postImportStickyCard(key: String, notice: FileImportCopy.Notice) {
        toasts.post(
            key: key, style: .yellowPersistent,
            title: notice.title, body: notice.body, isClosable: true
        )
    }

    // MARK: - Phase-2 kick

    /// The toggle-on kick under staging consent: revalidates the external
    /// provider before claiming (a removed key and a probe-cleared key
    /// each post their own sticky card and send nothing), then claims the
    /// bulk run over the stored sentences. A refused claim — the slot
    /// filled after the press — posts the busy sticky card instead of
    /// silently doing nothing.
    private func autoKickArchiveTranslation(
        sessionID: Int64, target: String, provider: RetranslateEngine, opened: Bool
    ) {
        let targetName = TargetLanguage(code: target).nativeName
        if let external = provider.provider {
            guard translationSettings.hasKey(for: external) else {
                postImportStickyCard(
                    key: ToastKey.fileImportKick,
                    notice: FileImportCopy.kickKeyRemoved(
                        providerName: external.displayName, targetName: targetName,
                        opened: opened
                    )
                )
                return
            }
            guard translationSettings.isConfigured(for: external) else {
                postImportStickyCard(
                    key: ToastKey.fileImportKick,
                    notice: FileImportCopy.kickProviderUnavailable(
                        providerName: external.displayName, targetName: targetName,
                        opened: opened
                    )
                )
                return
            }
        }
        switch claimImportKick(sessionID: sessionID, target: target, provider: provider) {
        case .claimed:
            break
        case .busy:
            postImportStickyCard(
                key: ToastKey.fileImportKick,
                notice: FileImportCopy.kickBusy(targetName: targetName, opened: opened)
            )
        case .recordUnavailable:
            postImportStickyCard(
                key: ToastKey.fileImportKick,
                notice: FileImportCopy.kickRecordUnavailable(targetName: targetName)
            )
        }
    }

    private func claimImportKick(
        sessionID: Int64, target: String, provider: RetranslateEngine
    ) -> ImportKickClaim {
        guard case let .success(.some(stored)) = archive.sessionResult(id: sessionID) else {
            return .recordUnavailable
        }
        let translated = Set(stored.entries.filter { entry in
            entry.translation(for: target) != nil
        }.map { entry in
            entry.sentence.index
        })
        let claimed = claimAndRunArchiveTranslation(ArchiveTranslationJob.Request(
            sessionID: sessionID,
            lang: target,
            engine: provider,
            sentences: stored.entries.map(\.sentence),
            translated: translated,
            scope: .missing
        ))
        if claimed {
            return .claimed
        }
        return archiveTranslationJob.isBusy ? .busy : .recordUnavailable
    }
}
