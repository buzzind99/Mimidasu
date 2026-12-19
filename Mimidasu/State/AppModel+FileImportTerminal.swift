import Foundation

// The import terminal stretch: one synchronous main-actor sequence from
// lock release through auto-open and the phase-2 kick, with no await
// between them — a suspension in that gap would let a queued Start or a
// deferred refresh observe a half-released state. The deferred model
// drain spawns only after the stretch returns.

extension AppModel {
    /// Routes one producer terminal. A restage keeps the lock (staging
    /// is already republished staged); every other outcome releases it.
    func handleImportTerminal(_ outcome: FileImportTerminal) {
        switch outcome {
        case .restaged:
            fileImportJob = nil
        case .discarded:
            finishImportDiscarded()
        case .finalizeLost:
            finishImportFinalizeLost()
        case let .completed(sessionID):
            completeImportTerminal(sessionID: sessionID, kickEnabled: true)
        case let .interruptedKeep(sessionID):
            let failure = fileImportJob?.pendingFailureNotice
            completeImportTerminal(sessionID: sessionID, kickEnabled: false)
            if let failure {
                toasts.post(
                    key: ToastKey.fileImportFailure, style: .yellowAuto,
                    title: failure.title, body: failure.body
                )
            }
        case let .failedWithLanded(sessionID):
            let failure = fileImportJob?.pendingFailureNotice
            completeImportTerminal(sessionID: sessionID, kickEnabled: false)
            postFailedWithLandedToast(sessionID: sessionID, failure: failure)
        }
    }

    /// The keep-outcomes stretch: releases the lock, auto-opens the
    /// finalized record, optionally kicks phase 2, then spawns the
    /// deferred model drain. The kick still runs when the open fails —
    /// it claims by session id — but never on finalize-lost.
    private func completeImportTerminal(sessionID: Int64, kickEnabled: Bool) {
        let kick = kickEnabled ? fileImportJob?.importKick : nil
        importStaging = nil
        releaseImportAccess()
        fileImportJob = nil
        let listed = archiveProjection.summaries.contains { summary in
            summary.id == sessionID && summary.status != .recording
        }
        let opened = listed && openArchiveSession(id: sessionID)
        if !opened {
            postImportStickyCard(key: ToastKey.fileImportOpenUnavailable, notice: FileImportCopy.openUnavailable)
        }
        if let kick {
            autoKickArchiveTranslation(
                sessionID: sessionID, target: kick.target, provider: kick.provider
            )
        }
        spawnDeferredModelDrain()
    }

    /// Direct discard and prompt-discard: the pane returns to empty, the
    /// access releases, and a racing producer failure surfaces as its
    /// own transient card after the resolution.
    private func finishImportDiscarded() {
        let failure = fileImportJob?.pendingFailureNotice
        importStaging = nil
        releaseImportAccess()
        fileImportJob = nil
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
    private func finishImportFinalizeLost() {
        importStaging = nil
        releaseImportAccess()
        fileImportJob = nil
        postImportStickyCard(key: ToastKey.fileImportFinalizeLost, notice: FileImportCopy.finalizeLost)
        spawnDeferredModelDrain()
    }

    private func releaseImportAccess() {
        importAccess?.stop()
        importAccess = nil
        importStagedURL = nil
    }

    private func spawnDeferredModelDrain() {
        Task { @MainActor [weak self] in
            await self?.drainDeferredModelRefresh()
        }
    }

    private func postFailedWithLandedToast(
        sessionID: Int64, failure: FileImportCopy.Notice?
    ) {
        let savedCount = archiveProjection.summaries
            .first { summary in summary.id == sessionID }?.sentenceCount ?? 0
        let notice = failure ?? FileImportCopy.interrupted(savedCount: savedCount)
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
        sessionID: Int64, target: String, provider: RetranslateEngine
    ) {
        let targetName = TargetLanguage(code: target).nativeName
        if let external = provider.provider {
            guard translationSettings.hasKey(for: external) else {
                postImportStickyCard(
                    key: ToastKey.fileImportKick,
                    notice: FileImportCopy.kickKeyRemoved(
                        providerName: external.displayName, targetName: targetName
                    )
                )
                return
            }
            guard translationSettings.isConfigured(for: external) else {
                postImportStickyCard(
                    key: ToastKey.fileImportKick,
                    notice: FileImportCopy.kickProviderUnavailable(
                        providerName: external.displayName, targetName: targetName
                    )
                )
                return
            }
        }
        guard claimImportKick(sessionID: sessionID, target: target, provider: provider) else {
            postImportStickyCard(
                key: ToastKey.fileImportKick,
                notice: FileImportCopy.kickBusy(targetName: targetName)
            )
            return
        }
    }

    private func claimImportKick(
        sessionID: Int64, target: String, provider: RetranslateEngine
    ) -> Bool {
        guard case let .success(.some(stored)) = archive.sessionResult(id: sessionID) else {
            return false
        }
        let translated = Set(stored.entries.filter { entry in
            entry.translation(for: target) != nil
        }.map { entry in
            entry.sentence.index
        })
        return claimAndRunArchiveTranslation(ArchiveTranslationJob.Request(
            sessionID: sessionID,
            lang: target,
            engine: provider,
            sentences: stored.entries.map(\.sentence),
            translated: translated,
            scope: .missing
        ))
    }
}
