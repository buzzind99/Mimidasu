// The re-translate lane runner of `RetranslateCoordinator` — the retry
// entry point, the serialized alternate-engine runner, the probe-deferral
// gate, and the marker bookkeeping — split from the main file to keep it
// under the lint file gate.

extension RetranslateCoordinator {

    // MARK: - Retry entry point

    /// Manual retry for one transcript row: routes through the configured
    /// engine. Idempotent: a click while this row already retranslates (the
    /// marker is still set), or while the sentence's translation is queued or
    /// airborne for any reason (the queue owns that check), is a no-op — both
    /// guards run before any marker insert so a no-op never dims the row.
    /// Gated on a live session; the session-path branch additionally requires
    /// an attached worker (`pending` outlives a run by design, so a request
    /// made with no engine to serve it would park indefinitely). The index
    /// rides the marker set(s) until the result lands — cleared by the
    /// landing result (`applyTranslation`), by a timeout/failure that engages
    /// no replay, by session stop, and by the next session's begin.
    ///
    /// `.sourceLost` counts as live: capture can die mid-session while
    /// translation keeps draining, and a line worth re-running is exactly
    /// what a user reaches for then. An open archive is the second gate: no
    /// live session, but the pane's rows are just as retryable.
    func retranslateSentence(_ sentence: Sentence) {
        let livePhase = SessionPhaseMachine.isLive(sessionPhase)
        guard livePhase || archiveOpen else { return }
        // The bulk job owns the archive's engines while a run is claimed
        // (resolution included): a session-backed Apple engine must never
        // see concurrent calls.
        guard host?.archiveTranslationRunning != true, !pendingRetranslations.contains(sentence.index) else { return }
        // The queue's awaited-sentence check guards the queue route's
        // double-click case. In archive mode the queue has no bearing on
        // these rows (its ids restart at 0 in every session and can collide
        // with the archive's), so the check is skipped with the route.
        if !archiveOpen, queue.isAwaitingTranslation(sentence) {
            return
        }
        // The click-time lane target, captured once: the archive's viewing
        // language can switch while the lane arms or waits, and the result
        // must be stamped — and the engine built — for the language the
        // retry was clicked in, never a later reading.
        let target = laneTargetLanguage
        // The click-time decision. Everything below executes this plan; the
        // route the click was gated on is the route that runs.
        let plan = plan(surface: archiveOpen ? .archive : .live, target: target)
        switch plan.route {
        case .session:
            // The queue owns the retry (cache evicted, re-enqueued) and the
            // result lands unstamped — never marked. No worker (the engine
            // was released after a terminal failure): report like the
            // deferred hand-over does instead of a click that does nothing.
            // No marker is set, so nothing dangles.
            guard queue.hasWorker else {
                postRetranslateUnavailableToast(
                    TranslationUnavailableCopy.noEngineAttached
                )
                return
            }
            markPending(sentence.index, laneOwned: false)
            queue.retranslate(sentence)
        case let .lane(engine):
            startRetranslateLane(sentence, engine: engine, target: target, plan: plan)
        case let .unavailable(reason):
            // Toast + skip — no state touched, the row keeps its translation.
            postRetranslateUnavailableToast(reason)
        }
    }

    /// Starts the lane branch of a click: records both markers, evicts a
    /// live backlog copy, and either builds the external engine or arms the
    /// dedicated Apple session before handing the flight to the serialized
    /// runner.
    private func startRetranslateLane(
        _ sentence: Sentence, engine: RetranslateEngine,
        target: TargetLanguage, plan: RetranslatePlan
    ) {
        // `.lane` never carries `.session`, which names no engine of its
        // own; a nil kind would mean the route produced an unnamed lane.
        guard let kind = engine.kind else { return }
        // The plan's key check made the route executable; building can
        // still fail when the stored key is unreadable (deleted from the
        // secure store, denied after a re-sign) or a test factory reports no
        // engine. Nothing has been marked or evicted yet, so a failed build
        // leaves the row and any queued backlog exactly as they were.
        let built: (any TranslationEngine)?
        if let provider = engine.provider {
            guard let engine = laneExternalEngine(for: provider, target: target) else {
                postRetranslateUnavailableToast(
                    TranslationUnavailableCopy.engineBuildFailed(
                        providerName: provider.displayName
                    )
                )
                return
            }
            built = engine
        } else {
            built = nil
        }
        // Both sets: `pendingRetranslations` is the row cue + double-click
        // guard every view reads; the lane-ownership record keeps the
        // queue's terminal `.unavailable` clear from dropping a marker whose
        // translation still has a deliverer.
        markPending(sentence.index, laneOwned: true)
        // The lane owns this sentence now: if it sits in a failed-out
        // backlog, drop the queued copy so a later Reconnect replay cannot
        // re-translate it and overwrite the lane's stamped result with an
        // unstamped one. Archive mode never touches the queue.
        if plan.context.surface == .live {
            queue.dropPending(sentence)
        }
        if built == nil {
            // The dedicated Apple session is armed optimistically; the
            // lane reads its storage once the config has handed over.
            appleSessions.arm(kind: kind, target: target.code)
        }
        runRetranslateLane(sentence, kind: kind, engine: built, plan: plan)
    }

    /// Builds the lane's external engine over `target` — the click-time lane
    /// target (the archive's viewing language in archive mode, the settings
    /// target live). The test factory is authoritative when set: a nil
    /// result means "unavailable" (no key), never a fall-through to the real
    /// engine. (Internal, not private: the bulk job's resolution in
    /// `+Sessions` reuses it.)
    func laneExternalEngine(
        for provider: TranslationProvider, target: TargetLanguage
    ) -> (any TranslationEngine)? {
        laneExternalEngineCapturingCredential(for: provider, target: target)?.engine
    }

    /// The lane engine with the credential it was built with: the bulk
    /// job's resolution captures this exact key for its per-sentence
    /// revocation comparison. The test-factory path reports the currently
    /// stored key (the factory builds its own engine); a nil credential
    /// there lets the job use the baseline it captured before resolution.
    func laneExternalEngineCapturingCredential(
        for provider: TranslationProvider, target: TargetLanguage
    ) -> (engine: any TranslationEngine, capturedCredential: String?)? {
        if let factory = retranslateEngineFactory {
            guard let engine = factory(provider, target) else { return nil }
            return (engine: engine, capturedCredential: settings.key(for: provider))
        }
        // A nil `live` is unreachable behind the caller's live-phase guard
        // (a live phase implies the host, which owns both coordinators); in
        // archive mode `live` exists with any app model.
        guard let live, let built = live.makeExternalEngineCapturingCredential(
            for: provider, target: target
        ) else { return nil }
        return (engine: built.engine, capturedCredential: built.capturedCredential)
    }

    // MARK: - Lane runner

    /// Runs one alternate-engine translation through the serialized lane.
    /// Lane tasks chain on the previous one (`await previous?.value`), so a
    /// session-backed engine never sees concurrent `translate` calls —
    /// `TranslationSession` makes no reentrancy promise. Cancelling the
    /// stored task reaches only the newest link: earlier tasks are
    /// independent `Task`s awaited by value, so their in-flight engine call
    /// runs to completion and the post-await phase guards (not cancellation)
    /// drop their results.
    ///
    /// Apple-kind lanes first defer (bounded) to the activation probe:
    /// while it is unlanded the live identity is unknown, so flying would
    /// risk a duplicate of the live session (same-engine no-op) or a
    /// high-fidelity stamp over the framework's silent fast fallback. The
    /// landing re-plans from the click-time surface, target, and selection;
    /// a same-engine retry is handed to the queue path there. External
    /// lanes skip the wait — the probe gates only Apple-session identity,
    /// which an external lane never duplicates.
    ///
    /// The plan rides the task so every later read — storage, arming,
    /// stamping, seeding — uses the click-time target even if the archive's
    /// viewing language or the settings target changes mid-flight.
    private func runRetranslateLane(
        _ sentence: Sentence, kind: TranslationEngineKind,
        engine: (any TranslationEngine)?, plan: RetranslatePlan
    ) {
        let previous = newestLaneTask
        // The session this retry belongs to. See `currentLaneEpoch`: a lane
        // task outliving its session would otherwise land on an unrelated
        // row of the next one, whose indexes restart at 0.
        let epoch = currentLaneEpoch
        let serial = beginLaneChainLink()
        let task = Task { [weak self] in
            await previous?.value
            // A deallocated coordinator has no markers left to retire, so
            // the weak unwrap is the only exit that skips `retireLaneMarker`.
            guard let self else { return }
            // Every exit drains this link; a superseded link's exit leaves
            // the chain busy for the newer one still running.
            defer { endLaneChainLink(serial: serial) }
            guard retranslateLaneCanDeliver(epoch: epoch) else {
                retireLaneMarker(sentence.index, epoch: epoch)
                return
            }
            // Probe deferral — Apple-kind lanes only (external lanes pass straight through).
            let laneKind: TranslationEngineKind
            switch await probeGate(for: kind, epoch: epoch, sentence: sentence, plan: plan) {
            case .done:
                return
            case let .proceed(resolvedKind):
                laneKind = resolvedKind
            }
            await flyResolvedLane(
                sentence, laneKind: laneKind, engine: engine, epoch: epoch, plan: plan
            )
        }
        trackLaneTask(task)
    }

    /// The lane task's second half, split out at the function-length gate:
    /// resolves the engine for the (possibly probe-degraded) lane kind and
    /// flies it, or reports the resolution's outcome. An Apple kind re-reads
    /// its own storage for the click-time target — after a degrade, the
    /// click-time engine belongs to the abandoned kind (a stored hifi engine
    /// while the lane now flies fast), and a config re-armed for another
    /// target must not serve this lane. Externals keep their click-time
    /// engine.
    private func flyResolvedLane(
        _ sentence: Sentence, laneKind: TranslationEngineKind,
        engine: (any TranslationEngine)?, epoch: Int, plan: RetranslatePlan
    ) async {
        let targetCode = plan.context.target.code
        let laneEngineCandidate: (any TranslationEngine)? = switch laneKind {
        case .appleFast, .appleHighFidelity:
            appleSessions.engine(for: laneKind, target: targetCode)
        default:
            engine
        }
        let resolved = await laneEngine(
            laneEngineCandidate, kind: laneKind, target: targetCode
        )
        switch resolved {
        case .cancelled:
            // The stop already cleared every toast; a "still starting"
            // message here would outlive it and misreport a cancellation.
            retireLaneMarker(sentence.index, epoch: epoch)
            return
        case .timedOut:
            // The dedicated Apple session is still starting (or a
            // first-use language-pack prompt is up). The config stays
            // armed, so the next click is instant once it lands. Only
            // Apple selections can arrive here — externals build their
            // engine (or fail) at resolve time.
            retireLaneMarker(sentence.index, epoch: epoch)
            // The wait consumed the whole arm window — the outcome most
            // likely to have crossed a stop (older links are not
            // cancelled), so the same delivery guard as `.ready` applies
            // before reporting; a stale expiry must not repost over the
            // cleared stack.
            guard retranslateLaneCanDeliver(epoch: epoch) else { return }
            postRetranslateUnavailableToast(
                TranslationUnavailableCopy.sessionStillStarting(
                    engineName: laneKind.tier.name
                )
            )
            return
        case let .ready(engine):
            // The wait may have consumed the stop window; re-check before
            // flying so a stopped session never issues an engine call.
            guard retranslateLaneCanDeliver(epoch: epoch) else {
                retireLaneMarker(sentence.index, epoch: epoch)
                return
            }
            await fly(sentence, through: engine, kind: laneKind, epoch: epoch, plan: plan)
        }
    }

    /// Resolves the lane's engine: a built engine passes through; nil (an
    /// Apple selection while its dedicated session is still arming) waits a
    /// bounded interval for the `.translationTask` host to hand one over —
    /// acquisition is sub-second once armed, the bound only catches
    /// pathological cases. Storage is read for `target` only: a config
    /// re-armed for another target never serves this wait. A cancelled lane
    /// task exits promptly instead of waiting out the arm window.
    private func laneEngine(
        _ engine: (any TranslationEngine)?, kind: TranslationEngineKind, target: String
    ) async -> LaneEngineResolution {
        if let engine {
            return .ready(engine)
        }
        return await appleSessions.awaitEngine(
            for: kind, target: target, timeout: laneArmTimeout, laneOwned: true
        )
    }

    /// Outcome of the probe-deferral gate at the head of a lane task.
    private enum ProbeGateOutcome {
        /// Continue with the (possibly re-resolved) lane kind.
        case proceed(TranslationEngineKind)
        /// The lane has exited — markers and reporting were handled here.
        case done
    }

    /// The probe-deferral gate: Apple-kind lanes wait bounded for the
    /// activation probe to land (external lanes pass straight through),
    /// and the landing re-plans — session hand-over when the live session
    /// turns out to run the requested engine, degrade-to-fast when the
    /// pair cannot serve high fidelity, or a "still checking" toast on
    /// timeout. Archive mode skips the gate entirely: the probe describes
    /// the live session's identity, and there is no live session to
    /// duplicate. The surface and target are the click-time plan's, so a
    /// later viewing-language switch neither skips nor retargets the wait.
    private func probeGate(
        for kind: TranslationEngineKind, epoch: Int, sentence: Sentence, plan: RetranslatePlan
    ) async -> ProbeGateOutcome {
        if plan.context.surface == .archive {
            return .proceed(kind)
        }
        switch kind {
        case .appleFast, .appleHighFidelity:
            break // the landing decides duplicate-vs-alternate for both
        default:
            return .proceed(kind)
        }
        guard AppleTierAvailability.supportsStrategySelection else { return .proceed(kind) }
        switch await tierAvailability.awaitProbeLanding(
            for: plan.context.target.code, timeout: probeSettleTimeout, laneOwned: true
        ) {
        case .cancelled:
            // The stop already cleared every toast; reporting here
            // would outlive it and misreport a cancellation.
            retireLaneMarker(sentence.index, epoch: epoch)
            return .done
        case .timedOut:
            retireLaneMarker(sentence.index, epoch: epoch)
            // The wait may have crossed a stop; a stale expiry must
            // not repost over the cleared stack.
            guard retranslateLaneCanDeliver(epoch: epoch) else { return .done }
            postRetranslateUnavailableToast(
                "Still checking \(TranslationTier.appleHighFidelity.name) availability "
                    + "— try again in a moment."
            )
            return .done
        case .landed:
            // The landing can race a stop between the wait's resume and
            // this point; a stopped lane must not re-plan or hand over.
            guard retranslateLaneCanDeliver(epoch: epoch) else {
                retireLaneMarker(sentence.index, epoch: epoch)
                return .done
            }
            return probeLandedOutcome(kind: kind, epoch: epoch, sentence: sentence, plan: plan)
        }
    }

    /// The gate's `.landed` successor: the landing can change the
    /// selection's resolution — a not-installed landing degrades a
    /// high-fidelity selection to the fast model, whose dedicated session
    /// this lane must then arm and wait on instead — and a same-engine
    /// resolution is handed to the queue path. The refreshed plan reuses
    /// the click-time surface, target, and selection; only the tier
    /// evidence is new.
    private func probeLandedOutcome(
        kind: TranslationEngineKind, epoch: Int, sentence: Sentence, plan: RetranslatePlan
    ) -> ProbeGateOutcome {
        let refreshed = self.plan(
            surface: plan.context.surface,
            target: plan.context.target,
            selection: plan.context.selection
        )
        if refreshed.route == .session {
            handRetranslateToSession(sentence)
            return .done
        }
        let laneKind = refreshed.context.effectiveSelection.kind ?? kind
        if laneKind != kind {
            appleSessions.arm(kind: laneKind, target: plan.context.target.code)
        }
        return .proceed(laneKind)
    }

    /// Hands a deferred same-engine retry to the queue path — what the
    /// `.session` route would have done had the probe been landed at click
    /// time. The cue is already in place and stays (the queue's landing,
    /// failure, or stop clears it) while the lane-ownership record goes, so
    /// the queue's terminal `.unavailable` clear can drop the cue.
    private func handRetranslateToSession(_ sentence: Sentence) {
        handPendingToQueue(sentence.index)
        guard queue.hasWorker else {
            clearMarkers(at: sentence.index)
            postRetranslateUnavailableToast(
                TranslationUnavailableCopy.noEngineAttached
            )
            return
        }
        queue.retranslate(sentence)
    }

    /// Runs the engine call and lands (or reports) the result. Split out of
    /// the lane task so the `do`/`catch` stays legible next to the guards.
    /// The plan's target is the click-time lane target: an archive close (or
    /// a viewing-language switch) during the round-trip turns over the epoch
    /// and the delivery guard below retires the result, so the stamp
    /// describes the pane the retry was clicked in.
    private func fly(
        _ sentence: Sentence, through engine: any TranslationEngine,
        kind: TranslationEngineKind, epoch: Int, plan: RetranslatePlan
    ) async {
        do {
            let results = try await engine.translate([sentence.text])
            // Re-check after the flight: a stop during the round-trip already
            // cleared the markers, and the transcript stays visible after stop
            // — a late landing must not swap the row.
            guard retranslateLaneCanDeliver(epoch: epoch) else {
                retireLaneMarker(sentence.index, epoch: epoch)
                return
            }
            guard let text = results.first, !text.isEmpty else {
                // An empty result must not land: it would render the row's
                // provenance marker with no sentence attached to it.
                throw TranslationEngineError.badResponse(
                    TranslationUnavailableCopy.emptyTranslationResult
                )
            }
            let pair = SentenceTranslation(
                lang: plan.context.target.code,
                text: text,
                engine: kind
            )
            let landed = host?.applyTranslation(index: sentence.index, translation: pair) ?? false
            // Seed the repeat-sentence cache with the retried *text* unstamped:
            // a fresh row repeating the sentence serves through the normal
            // queue path without the lane's provenance marker. Seeded only
            // when the row actually took the result — `applyTranslation`
            // reports whether the row was still present, so a result whose
            // row vanished (transcript cleared underneath it) never leaves
            // the retried text in the cache. Archive clicks never seed: the
            // cache belongs to the live session's queue, and an archive
            // result must not leak into a later session's rows.
            if landed, plan.context.surface == .live {
                queue.seedCache(sentence, pair)
            }
        } catch {
            retireLaneMarker(sentence.index, epoch: epoch)
            // A cancellation reports nothing: the stop already cleared
            // every toast, so reposting would outlive it.
            guard !(error is CancellationError) else { return }
            // Stop already cleared all toasts; don't repost after it.
            guard retranslateLaneCanDeliver(epoch: epoch) else { return }
            postRetranslateFailedToast(error, targetLangCode: plan.context.target.code)
        }
    }

    // MARK: - Lane toasts

    /// Yellow auto-dismiss toast for an unavailable retry engine; the row
    /// keeps its previous translation. Private: only the lane runner posts it.
    private func postRetranslateUnavailableToast(_ body: String) {
        toasts?.post(
            key: ToastKey.retranslate, style: .yellowAuto,
            title: "Re-translate unavailable", body: body
        )
    }

    /// Shares the queue's failure copy so the two surfaces never drift.
    private func postRetranslateFailedToast(_ error: Error, targetLangCode: String) {
        toasts?.post(
            key: ToastKey.retranslate, style: .yellowAuto,
            title: "Re-translate failed",
            body: TranslationQueue.describe(error, targetLangCode: targetLangCode)
        )
    }
}
