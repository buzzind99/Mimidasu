import Foundation

// The session surface of `AppModel`: starting a session and bringing it up to
// `.running`, pausing and resuming it, stopping it, the quit-time teardown, and
// the ASR model selection behind the start gate.
//
// **Seam rule:** a feature file that outgrows 600 **code** lines splits at the
// next feature boundary — never mid-feature, never because it grew more
// documentation.

/// Session-start surface of `AppModel`: starting a session and bringing it
/// up to `.running`.
extension AppModel {

    // MARK: - Session control

    func start() {
        // An open archive owns the pane: a session starting underneath it
        // would upsert live results into the opened archive's id, and closing
        // the archive would wipe the live transcript. The stop-confirmation's
        // confirm path closes the archive first.
        guard pane.openArchive == nil, !isCheckingModel, !importLockActive else { return }
        // A failed session restarts like an idle one (the sidebar offers
        // Start from `.failed`, and the failure card clears on the
        // next Start); every other active phase refuses. The quit-time latch
        // is the machine's business too.
        guard reducePhase(.startRequested).isLegal else { return }
        // "Cleared on next Start": a previous attempt's failure card must not
        // outlive the user pressing Start again — neither the generic session
        // card nor the dictionary-install one.
        toasts.dismiss(key: ToastKey.sessionFailed)
        toasts.dismiss(key: ToastKey.dictionaryFailed)
        // A bulk translation never outlives a session start: the open-archive
        // confirmation cancels a running one first, and a completed run's
        // card clears here so no stale retry survives into live capture.
        cancelArchiveTranslation()

        // This attempt's identity: a stop, a quit, or a newer start bumps the
        // generation, and the task below refuses to go on once superseded.
        startGeneration &+= 1
        let generation = startGeneration
        Task { @MainActor in
            // A stop that already flipped the phase back to idle may still be
            // finalizing the previous recording row; the next session must
            // not begin (and take its own row id) underneath that finalize.
            await self.stopTask?.value
            // A stop or quit that landed inside that wait has superseded this
            // start: beginning now would clear the transcript and bring up a
            // capture the machine has already refused. The generation catches
            // a superseded attempt that would otherwise find a newer start's
            // `.starting` phase and mistake it for its own.
            guard self.isCurrentStart(generation) else { return }
            do {
                try await self.ensureDictionaryReady()
            } catch {
                // A newer start or stop may own the phase by now: the attempt
                // that replaced this one must not be failed by this attempt's
                // gate fault.
                guard self.isCurrentStart(generation) else { return }
                // The gate does only dictionary work, so every error here is a
                // dictionary-install fault — including the file-system failures
                // the store rethrows unwrapped. The session never began, so its
                // card must not point at capture or ASR.
                self.reportBeginFailure(error, isDictionary: true)
                return
            }
            // The dictionary wait can be seconds long on a fresh build: a stop
            // or quit that lands inside it supersedes this start exactly like
            // one that landed during the teardown wait.
            guard self.isCurrentStart(generation) else { return }
            do {
                try await self.beginSession()
            } catch {
                self.reportBeginFailure(error, isDictionary: false)
            }
        }
    }

    /// Reports a failed bring-up on the phase machine and posts its card.
    /// `isDictionary` picks the subsystem the card names: the dictionary gate
    /// only installs dictionaries, while a failed `beginSession()` comes from
    /// capture or the engine.
    private func reportBeginFailure(_ error: any Error, isDictionary: Bool) {
        // Nothing the session queued will be finalized on this path, so the
        // live write window closes with the failed bring-up.
        liveRecording.status.closeWindow()
        // A raced teardown (quit-time shutdown, or a stop during start) already
        // moved the phase off `.starting` and cleared the toasts: a failure
        // landing after it must not resurrect a failed phase or repost over
        // the cleared stack.
        guard reducePhase(.beginFailed(error.localizedDescription)).isLegal else {
            return
        }
        // A failed begin ends `.starting` without a teardown: the release
        // drain that stopped at the live phase would otherwise never run
        // again. Run the deferred refresh tail and the warm-up re-arm here.
        spawnDeferredModelDrain()
        // Freeze the SESSION duration at the failure: a capture that died
        // mid-start would otherwise leave the endedAt anchor nil and the frozen
        // path reading now − startedAt per render.
        sessionEndedAt = .now
        toasts.dismiss(key: ToastKey.noAudio)
        if isDictionary {
            toasts.post(
                key: ToastKey.dictionaryFailed, style: .redPersistent,
                title: "Dictionary unavailable", body: error.localizedDescription
            )
        } else {
            toasts.post(
                key: ToastKey.sessionFailed, style: .redPersistent,
                title: "Session failed", body: error.localizedDescription
            )
        }
    }

    /// Whether the start task created for `generation` still owns the
    /// bring-up. A newer start or stop request, or a phase that already moved
    /// off `.starting`, supersedes it.
    private func isCurrentStart(_ generation: Int) -> Bool {
        startGeneration == generation && phase == .starting
    }

    private func beginSession() async throws {
        let started = try await sessionController.begin(
            modelURL: modelURL,
            modelID: asrModelSettings.selected.modelID,
            targetLang: translationSettings.targetLanguage.code
        )
        // The session may have been cancelled (or its capture lost) while
        // `begin()` was in flight. Tear down whatever begin() brought up so
        // a stopped session cannot come up anyway. The machine owns the
        // decision: a refused transition means the phase is still `.starting`
        // and the session may come up.
        let interruption = reducePhase(.beginInterruptedByTeardown)
        if interruption.requiresTeardown {
            // The session the capture belonged to is over: close the write
            // window *before* the teardown flush. The concurrent stop's
            // finalize may already have drained and forgotten the writer's
            // row, so an append queued by the flush would create a fresh
            // `recording` row nothing finalizes; a cancelled bring-up's last
            // flushed sentence is dropped rather than risk that orphan row.
            liveRecording.status.closeWindow()
            await sessionController.stop()
            // The wind-back lands **after** the teardown: a session left in
            // `.stopping` would keep the stop confirmation, the sidebar title,
            // the archive gate and the target-language card reading
            // "stopping" forever.
            reducePhase(.teardownCompleted)
            return
        }
        guard started else {
            reducePhase(.beginReturnedNoModel)
            return
        }

        reducePhase(.beginSucceeded)
        // A source-lost card cannot survive into the session it restarted
        // (the restart path also clears it; this covers a fresh start).
        toasts.dismiss(key: ToastKey.captureLost)

        // Activate translation: an external provider's worker is spawned
        // directly; Apple goes through the hidden `.translationTask` host
        // (prompting for the language pack the first time). Invalidate the
        // config first (mirroring the retry) so SwiftUI reliably re-fires
        // the task even if a config survived.
        translationQueue.resetForRetry()
        translationSession.activate()

        sessionController.startTimers()
        // The silence watchdog starts counting now, not at capture start: a
        // first-launch TCC prompt keeps the session `.starting` until access
        // is granted. TCC blocks the aggregate's first IO until the prompt
        // resolves (verified on device), so no callbacks — and no staged
        // silence — occur during the wait; the `.running` flip is the first
        // moment a genuinely silent capture can be observed.
        sessionController.armNoAudioWatchdog()
    }
}

/// Pause/resume surface of `AppModel`: suspending capture while keeping the
/// session live, pause-time accounting for the displayed and stored
/// duration, and the resume path — including the deferred capture-lost
/// recovery.
extension AppModel {
    /// Suspends the running session: capture stops at the IOProc, the
    /// in-flight utterance flushes into a sentence, and the timeline and
    /// duration freeze (the duration math excludes paused spans, so the
    /// display freezes without any timer sleight of hand). Only `.running`
    /// may pause; the session controller's transition queue runs the pause
    /// and a later resume in request order, so a resume can never restart
    /// the IOProc before the pause's HAL stop landed.
    func pause() {
        guard reducePhase(.pauseRequested).isLegal else { return }
        pauseStartedAt = .now
        Task { @MainActor [weak self] in
            // The capture stop is the pause's deferred half: it runs after
            // the phase already flipped, and a stop that landed in between
            // wins the race (the machine owns the phase, this guard owns the
            // side effect).
            guard let self, phase == .paused else { return }
            await sessionController.pause()
            syncPausedToArchive()
        }
    }

    /// Resumes a paused session. A capture that died while paused is rebuilt
    /// through the capture-lost flow instead of resumed; only a failed
    /// resume/rebuild surfaces the capture-lost card. The phase stays
    /// `.paused` until the IOProc is actually back, with the machine's
    /// resume latch as the double-click guard.
    func resume() {
        guard reducePhase(.resumeRequested).isLegal else { return }
        if deferredCaptureError != nil {
            deferredCaptureError = nil
            Task { @MainActor [weak self] in
                // The rebuild waits for the controller's pause transition to
                // land: an airborne pause flush must not cut or clear the
                // freshly restarted stream's first sentence.
                await self?.sessionController.awaitPauseCompletion()
                guard let self else { return }
                guard phase == .paused else {
                    // A stop won the race: the resume is abandoned and the
                    // latch released without a phase write.
                    reducePhase(.resumeAbandoned)
                    return
                }
                finishPauseSpan()
                // The rebuild takes the session over: it moves the phase to
                // `.starting`, and the resume latch goes with it.
                performCaptureRestart()
                reducePhase(.resumeAbandoned)
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await sessionController.resume()
                    guard reducePhase(.resumeSucceeded).isLegal else { return }
                    finishPauseSpan()
                    deferredCaptureError = nil
                    syncPausedToArchive()
                } catch {
                    let message = "Resume failed: \(error.localizedDescription)"
                    guard reducePhase(.resumeFailed(message)).isLegal else { return }
                    finishPauseSpan()
                    deferredCaptureError = nil
                    captureLostAt = .now
                    postCaptureLost(body: message)
                }
            }
        }
    }

    /// Closes the open pause span into `sessionPausedTotal` and syncs the
    /// stored paused time. Idempotent: a nil `pauseStartedAt` (already
    /// closed) only re-syncs.
    func finishPauseSpan() {
        if let pauseStartedAt {
            sessionPausedTotal += pauseStartedAt.duration(to: .now)
            self.pauseStartedAt = nil
        }
        syncPausedToArchive()
    }

    /// Persists the accumulated paused time on the live recording row. The
    /// module queues it behind the session's sentence appends, so it lands
    /// against the row the first sentence created (a no-op when none did, and
    /// when the session no longer accepts writes).
    func syncPausedToArchive() {
        liveRecording.pause(pausedMS: Self.milliseconds(of: sessionPausedTotal))
    }

    /// The effective session start with paused spans excluded: advancing the
    /// session start by the paused time makes `durationText(from:to:)` read
    /// the active duration directly. Nil before the first session.
    func activeSessionStart(at end: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard let sessionStartedAt else { return nil }
        var paused = sessionPausedTotal
        if let pauseStartedAt {
            paused += pauseStartedAt.duration(to: end)
        }
        return sessionStartedAt.advanced(by: paused)
    }

    /// The active (pause-excluded) session duration in milliseconds at
    /// `end`; nil before the first session. The stored `duration_ms`.
    func activeSessionDurationMS(to end: ContinuousClock.Instant) -> Int? {
        guard let start = activeSessionStart(at: end) else { return nil }
        return Self.milliseconds(of: end - start)
    }

    static func milliseconds(of duration: Duration) -> Int {
        let components = duration.components
        let fromSeconds = components.seconds * 1000
        let fromAttoseconds = components.attoseconds / 1_000_000_000_000_000
        return Int(fromSeconds + fromAttoseconds)
    }
}

/// Session-stop and quit-time teardown surface of `AppModel`: stopping a live
/// session and releasing the warm ASR engine.
extension AppModel {
    func stop() {
        // Captured before the phase moves: a stop requested during a bring-up
        // that never reached `begin` names a session that does not exist.
        let wasStarting = phase == .starting
        // `.starting` is stoppable too: begin() is a multi-await operation
        // (TCC prompt, capture, engine), and a session the user cancels
        // mid-start must never come up afterwards. `.paused` is live: stop
        // from paused finalizes normally. The machine owns the legal-from
        // set; a refused request is a no-op, not a second teardown.
        guard reducePhase(.stopRequested).isLegal else { return }

        // Supersede a start task still waiting out the teardown below: its
        // generation no longer matches, so it cannot begin after this stop.
        startGeneration &+= 1
        stopGeneration &+= 1
        let generation = stopGeneration
        // A stop requested while an earlier teardown is still finalizing (an
        // accepted start makes `.starting` stoppable) waits that teardown out
        // instead of running a second `performStop` beside it; a start that
        // reads `stopTask` therefore waits for every pending teardown. The
        // generation keeps a finishing task from clearing a newer handle.
        let previous = stopTask
        if wasStarting, let previous {
            // The start this stop names is still parked on the previous
            // teardown, so it never reached `begin` and there is no session to
            // end. Running the host end sequence again would clear the
            // finished session's post-stop toast and restamp its end anchor:
            // just wait that teardown out and wind this attempt's phase back.
            stopTask = Task { @MainActor in
                await previous.value
                if self.phase == .stopping {
                    self.reducePhase(.teardownCompleted)
                }
                if self.stopGeneration == generation {
                    self.stopTask = nil
                }
            }
            return
        }
        stopTask = Task { @MainActor in
            await previous?.value
            await performStop()
            if stopGeneration == generation {
                stopTask = nil
            }
        }
    }

    /// Whether pressing Stop must ask first: a non-empty transcript in a
    /// live-ish phase with a store that can actually persist the result.
    /// Empty sessions, cancel-during-start, and an unavailable store stop
    /// directly; the quit path never prompts at all. The window presents the
    /// alert — this is the policy it branches on.
    var shouldConfirmStop: Bool {
        guard !pane.entries.isEmpty, archiveAvailable else { return false }
        return SessionPhaseMachine.isLive(phase)
    }

    /// Teardown via `SessionController` (capture, ASR, sentence emission,
    /// poll timer), after which the translation queue has drained and the
    /// session winds down. That keeps the tail of the session exportable with
    /// translations intact.
    ///
    /// The translation config is deliberately left alive: once drained, the
    /// worker is suspended harmlessly, and keeping the config non-nil lets
    /// `beginSession` restart via the reliable invalidate + reassign path
    /// (same as the coordinator's retry). Nil-ing here and reassigning an
    /// identical config on start is a path SwiftUI's `.translationTask`
    /// does not reliably re-fire on. Internal: driven by `stop()` and from
    /// the quit-time teardown below.
    func performStop() async {
        await sessionLifecycle.end(host: self)
    }

    /// Quit-time teardown, invoked via `.mimidasuAppWillTerminate` (posted by
    /// `AppDelegate.applicationShouldTerminate`, which returns
    /// `.terminateLater` and waits for `.mimidasuTerminationTeardownComplete`).
    ///
    /// Winds a live session down exactly like a manual stop — flush decode +
    /// translation tail stay exportable — then permanently releases the
    /// process-warm ASR engine, awaiting its off-main close so the C library
    /// frees its session (and its Metal contexts) before the process exits
    /// instead of leaving them alive at device teardown. Completes with the
    /// teardown-complete notification in all paths, including an idle model
    /// (the warm engine can exist with no session ever started), latching
    /// `isTerminating` first.
    func shutdownForTermination() async {
        // Re-entrancy latch: a second notification while the first teardown
        // is suspended must not run a concurrent second `performStop` (it is
        // not config-idempotent). The first call's completion notification is
        // a broadcast, so any second waiter is served by it; the machine's
        // terminating latch also keeps `start()` refused for good.
        let transition = reducePhase(.terminationStarted)
        guard transition.isLegal else { return }
        if let stopTask {
            await stopTask.value
        } else if transition.phase == .stopping {
            // The machine wound a live session down to `.stopping` (or found
            // one already winding down): the teardown runs here.
            await performStop()
        }
        // A press still in preflight or the confirmation dwell has no run
        // job yet: drop its attempt so a late preflight result cannot start
        // a run after termination began.
        stagedImport.abortPressForQuit()
        // A file import winds down before the warm engine retires: its
        // producer finalizes landed sentences (or abandons to the launch
        // sweep) within the budget, and only an expired budget latches
        // retirement without closing under the in-flight call.
        if let fileImportJob {
            stagedImport.clearPromptRequest()
            let finished = await fileImportJob.finishForQuit()
            guard finished else {
                sessionController.latchRetiredWithoutClose()
                NotificationCenter.default.post(
                    name: .mimidasuTerminationTeardownComplete, object: nil
                )
                return
            }
        }
        if let retireWarmEngine {
            await retireWarmEngine()
        } else {
            await sessionController.resident.retireWarmEngine()
        }
        NotificationCenter.default.post(name: .mimidasuTerminationTeardownComplete, object: nil)
    }
}

/// ASR model-selection surface of `AppModel`: availability refresh, switching
/// the active choice, and adopting a freshly downloaded model.
extension AppModel {

    // MARK: - Availability

    /// Re-checks every model choice and moves `idle`↔`needsModel` by the
    /// active choice's result. The resolve (existence + SHA-256 verify,
    /// hashing up to ~1.2 GB) runs off-main and the result is hopped back
    /// here; `isCheckingModel` gates Start while the check is in flight.
    /// `resolve` overrides the stored resolver for tests; by default the
    /// resolver injected at init drives the lookup. The active choice's URL
    /// also lands in `modelURL` and every choice's result in
    /// `modelAvailability` (Settings rows).
    ///
    /// Passes do not serialize: launch, Settings re-checks, a selection, and a
    /// delete can overlap. Each pass carries the generation it started with
    /// and only the newest one publishes, so a snapshot computed against an
    /// older disk cannot replace a fresher map. The selection is read after
    /// the wait, so a selection change that lands mid-pass is not published
    /// under the old choice.
    func refreshModelAvailability(
        resolve: (@Sendable (ASRModelChoice) -> URL?)? = nil
    ) async {
        let resolve = resolve ?? modelResolve
        modelAvailabilityGeneration &+= 1
        let generation = modelAvailabilityGeneration
        modelAvailabilityPassesInFlight += 1
        isCheckingModel = true
        let resolved = await Task.detached(priority: .userInitiated) { () -> [ASRModelChoice: URL] in
            // All choices resolve concurrently: each verify hashes up to
            // ~1.2 GB, and parallel keeps the wall time at the slower one
            // instead of the sum.
            await withTaskGroup(of: (ASRModelChoice, URL?).self) { group in
                for choice in ASRModelChoice.allCases {
                    group.addTask { (choice, resolve(choice)) }
                }
                var availability: [ASRModelChoice: URL] = [:]
                for await (choice, url) in group {
                    availability[choice] = url
                }
                return availability
            }
        }.value
        modelAvailabilityPassesInFlight -= 1
        isCheckingModel = modelAvailabilityPassesInFlight > 0
        guard generation == modelAvailabilityGeneration else { return }
        // A pass can resolve a file the delete has just unlinked. A tombstoned
        // path is not a model any more; a re-downloaded file at the same path
        // is real again, so existence decides.
        let live = resolved.filter { _, url in
            guard deletedModelURLs.contains(url) else { return true }
            if FileManager.default.fileExists(atPath: url.path) {
                deletedModelURLs.remove(url)
                return true
            }
            return false
        }
        modelAvailability = live
        // Availability publishes even under the import lock — the Settings
        // rows and the selection gates read it — but the rest of the tail
        // defers atomically to the lock-release drain's fresh pass: the
        // `modelURL` swap, the phase move, and the warm-up, which must not
        // run during an import run (it could evict the checked-out engine
        // the producer is using).
        guard !importLockActive else {
            pendingModelRefresh = true
            return
        }
        let selected = asrModelSettings.selected
        let url = live[selected]
        modelURL = url
        // The machine owns the idle↔needsModel move; the warm-up runs either
        // way — it is not gated on the phase. It is only scheduled here,
        // never awaited: publication (and every caller parked on this
        // pass — adopt, delete) must not wait out the multi-second load.
        // The retained task still lets a checkout join it.
        reducePhase(.modelResolved(resolved: url != nil))
        sessionController.scheduleWarmUpIfNeeded(modelURL: url)
    }

    // MARK: - Selection

    /// Switches the active ASR model. Only a downloaded + verified model can
    /// be selected (its resolve result must be cached), and a session that
    /// exists must never be re-modelled mid-flight — the change applies at
    /// the next session start, like the translation provider. A lost capture
    /// and a stop in flight still own the session's engine, so re-resolving
    /// would close it under the live session.
    /// Persisting re-resolves (updating `modelURL` and `phase`) and re-warms
    /// the new engine in the background (`scheduleWarmUpIfNeeded` re-arms
    /// on the new path, via the refresh tail).
    func selectModel(_ choice: ASRModelChoice) {
        guard !SessionPhaseMachine.isLiveOrStopping(phase), modelAvailability[choice] != nil, !importLockActive else { return }
        asrModelSettings.select(choice)
        modelSelectionRefresh = Task { await refreshModelAvailability() }
    }

    /// Called after a Settings download of `choice` completes (the download
    /// button is explicit intent): re-resolves availability so the new file
    /// is hashed + verified, then auto-selects it. Under the import lock
    /// the refresh still publishes availability, but selecting is refused
    /// and the adopt intent is dropped rather than queued — the active
    /// model does not change.
    func adoptDownloadedModel(_ choice: ASRModelChoice) async {
        await refreshModelAvailability()
        // Under the import lock the refresh published availability but deferred
        // its tail; selecting now is refused by the lock anyway, and the adopt
        // intent is dropped rather than queued — the active model does not
        // change (same as a mid-session download, where selectModel refuses).
        guard !importLockActive else { return }
        selectModel(choice)
        // `selectModel` re-resolves in a tracked task; awaiting it here (one
        // extra pass, never overlapping `refreshModelAvailability`) means the
        // new model is published (`modelURL` updated) before we return; the
        // warm-up is spawned by the refresh tail, not joined here.
        await modelSelectionRefresh?.value
    }

    // MARK: - Deletion

    /// The models the app itself downloaded, in picker order. The map is a
    /// snapshot: a file deleted outside the app keeps its entry until the next
    /// check, so a choice whose file is gone is not installed — it neither
    /// counts toward the last-model rule nor becomes a hand-over target.
    var installedModels: [ASRModelChoice] {
        ModelInventory.installed(
            in: modelAvailability, modelsDirectory: modelFilesDirectory
        ).filter { choice in
            guard let url = modelAvailability[choice] else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// Whether this card may offer its delete control right now.
    func canDeleteModel(_ choice: ASRModelChoice) -> Bool {
        !importLockActive
            && ModelInventory.canDelete(
                choice,
                installed: installedModels,
                isLiveOrStopping: SessionPhaseMachine.isLiveOrStopping(phase)
            )
    }

    /// Deletes one downloaded model file. The last installed model is refused
    /// here as well as hidden in the UI — the rule is enforced twice on purpose.
    ///
    /// Deleting the model in use hands over to the first remaining one in picker
    /// order before any refresh runs, so the selection never resolves to nil and
    /// the phase never leaves idle. A delete of any other model drops its
    /// availability entry and nothing else.
    @discardableResult
    func deleteDownloadedModel(_ choice: ASRModelChoice) async -> Bool {
        guard canDeleteModel(choice) else { return false }
        // An in-flight pass would otherwise publish a map computed before the
        // unlink and resurrect the entry.
        await initialModelCheck?.value
        await modelSelectionRefresh?.value
        guard canDeleteModel(choice) else { return false }

        let replacement = ModelInventory.replacement(
            deleting: choice, installed: installedModels
        )
        let wasSelected = asrModelSettings.selected == choice
        // The countable set is all app-owned, so a selected delete always has a
        // successor; refuse rather than strand the selection if it ever does not.
        if wasSelected, replacement == nil {
            return false
        }

        let removedURL = modelAvailability[choice]
        // Final lock re-check immediately before the unlink: a delete that
        // parked across an await aborts here leaving selection and file
        // intact (the post-await guards above fold the same check in).
        guard !importLockActive else { return false }
        do {
            try modelRemove(choice)
        } catch {
            toasts.post(
                key: ToastKey.modelDelete,
                style: .yellowAuto,
                title: "Couldn't delete \(choice.displayName) model",
                body: "The model is still installed. \(error.localizedDescription)"
            )
            return false
        }

        // A pass that started before the unlink could still publish this path;
        // the tombstone keeps the deleted file out of every later map.
        if let removedURL {
            deletedModelURLs.insert(removedURL)
        }
        modelAvailability.removeValue(forKey: choice)
        if wasSelected, let replacement {
            // The hand-over refresh publishes the replacement's URL a hop
            // later; point the active model at it now so no render can start a
            // session from the path that was just unlinked.
            modelURL = modelAvailability[replacement]
            selectModel(replacement) // persists, then runs the one refresh
            await modelSelectionRefresh?.value
            // A concurrent selection change owns the switch now; the card flip
            // is the feedback, and the toast must not claim a stale successor.
            if asrModelSettings.selected == replacement {
                toasts.post(
                    key: ToastKey.modelDelete,
                    style: .info,
                    title: "Deleted \(choice.displayName) model",
                    body: "Switched to \(replacement.displayName)."
                )
            }
        }
        return true
    }
}

/// The model rows' shared reads: both the Settings and onboarding rows ask
/// whether a choice resolved to a file and whether it is the selected one,
/// in exactly these terms.
extension AppModel {
    /// The verified file for `choice`, or nil while it is missing.
    func resolvedModelURL(for choice: ASRModelChoice) -> URL? {
        modelAvailability[choice]
    }

    /// Whether `choice` is the selected model.
    func isModelSelected(_ choice: ASRModelChoice) -> Bool {
        asrModelSettings.selected == choice
    }
}
