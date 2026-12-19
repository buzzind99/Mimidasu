import Foundation

/// Warm-up retention and engine checkout for `SessionController`: the
/// retained warm-up task, its async joining, and the checkout facade that
/// hands the warm native engine to an exclusive outside user. Stored state
/// stays on the type in `SessionController.swift`; only the members this
/// behavior needs are internal rather than private.
extension SessionController {
    /// Loads the ASR model + compiles the Metal pipelines in the background
    /// (at app launch, when a model becomes available, or after a model
    /// switch) so the first session start is instant. Async and joinable:
    /// a warm-up already in flight — for this path or a different one — is
    /// awaited first, so model loads never run in parallel and a
    /// different-path load swaps only after its predecessor finished. Safe
    /// against racing `begin`: the engine's `prepare` is serialized, and a
    /// second opener reuses the already-open session.
    ///
    /// `warmedModelPath` is recorded only on prepare success (in the task's
    /// completion hop, before the task completes, so joiners observe it).
    /// Any failure clears it unconditionally, whichever path was recorded:
    /// a failed swap to a new path closes the previously warmed engine, so
    /// the old path must not be trusted (or short-circuited) afterwards.
    /// Repeat calls with the warmed path are no-ops.
    func warmUpIfNeeded(modelURL: URL?) async {
        guard let task = scheduleWarmUpIfNeeded(modelURL: modelURL) else { return }
        await task.value
    }

    /// Claims the warm-up task slot and spawns the background load without
    /// awaiting it: returns as soon as the task is retained, so a caller
    /// that only publishes state (the model-refresh tail) never parks on
    /// the multi-second load. The retained task still lets a later caller
    /// — `warmUpIfNeeded` or a checkout — join it, and the task clears its
    /// own retained slot on completion while its token is current.
    /// Returns nil when no load was spawned: warm-up disabled, no URL, a
    /// checkout owns the factory engine, or the path is already warmed
    /// with no load queued.
    @discardableResult
    func scheduleWarmUpIfNeeded(modelURL: URL?) -> Task<Void, Never>? {
        guard warmUpEnabled(), let url = modelURL else { return nil }
        if checkoutInProgress {
            sessionDebugLog("[warmup] skipped: a checkout owns the factory engine")
            return nil
        }
        // Already warmed and nothing queued: a repeat call is a no-op
        // here in the synchronous entry, instead of spawning a task whose
        // first act is to notice. A queued task falls through — its
        // predecessor semantics (join, then re-check) still apply.
        if warmUpTask == nil, warmedModelPath == url.path {
            return nil
        }
        // Claim the task slot in this synchronous turn, before any
        // suspension: a checkout arriving while the spawned task is
        // suspended on its predecessor still sees (and joins) this task,
        // so the load below can never run beside a checkout build for
        // another path. The predecessor join happens inside the task.
        let predecessor = warmUpTask
        let token = UUID()
        let makeEngine = makeEngine
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            if let predecessor {
                await predecessor.value
            }
            let alreadyWarmed = await MainActor.run { self.warmedModelPath == url.path }
            if alreadyWarmed {
                await MainActor.run { self.clearWarmUpTaskIfCurrent(token) }
                return
            }
            sessionDebugLog("[warmup] preparing ASR engine in background")
            let build = makeEngine(url, false)
            guard let engine = build.engine else {
                sessionDebugLog(
                    "[warmup] no engine built: "
                        + "\(build.failure?.localizedDescription ?? "unknown failure")"
                )
                await MainActor.run {
                    self.warmedModelPath = nil
                    self.clearWarmUpTaskIfCurrent(token)
                }
                return
            }
            do {
                try engine.prepare()
                await MainActor.run {
                    self.warmedModelPath = url.path
                    self.clearWarmUpTaskIfCurrent(token)
                }
            } catch {
                sessionDebugLog("[warmup] prepare failed: \(error.localizedDescription)")
                await MainActor.run {
                    self.warmedModelPath = nil
                    self.clearWarmUpTaskIfCurrent(token)
                }
            }
        }
        warmUpTask = task
        warmUpTaskToken = token
        return task
    }

    /// Clears the retained warm-up slot when `token` still names it: a
    /// task finishing late must never drop a successor's task.
    private func clearWarmUpTaskIfCurrent(_ token: UUID) {
        if warmUpTaskToken == token {
            warmUpTask = nil
            warmUpTaskToken = nil
        }
    }

    /// Checks out the warm native engine for exclusive use outside a live
    /// session and returns the concrete engine, session open and idle with
    /// streaming latched off. The controller's own session engine is not
    /// touched, and `onEngineChosen` does not fire.
    ///
    /// Sequence: join any warm-up in flight (never parallel loads); build
    /// the engine off-main with the mock refused; reject a mock, missing,
    /// or non-native build through `onEngineUnavailable` preserving the
    /// build's typed failure when one exists; on success wire the engine's
    /// error channel; prepare off-main; record the warmed path only after
    /// that prepare succeeds (cleared on failure); a build that yields no
    /// native engine forgets the warmed path outright; finally wait out any
    /// in-flight engine work off the main actor and latch streaming off
    /// before returning, so nothing can dispatch a concurrent decode on
    /// the session afterwards. `onCheckoutResolved` fires only at
    /// delivery — after prepare, the idle wait, and the final abort
    /// checkpoint — so the owner's engine-failure state clears only when
    /// an engine is actually handed out.
    /// `shouldContinue` is polled between steps and between idle-wait
    /// slices; a false value throws `CancellationError`.
    ///
    /// Caller contract: exclusive. At most one checkout at a time, and no
    /// live `begin` overlapping it — `checkoutInProgress` is a plain Bool
    /// claim, not a refcount, so a second checkout would clear the first
    /// one's claim on exit. Production composition enforces this (the
    /// import lock is held for the whole run and phase guards refuse a
    /// session start meanwhile), and `begin` refuses while the claim is
    /// held as a backstop. Symmetrically, a checkout refuses while a
    /// `begin` is in flight (`beginInProgress`).
    func checkoutWarmEngine(
        modelURL: URL, shouldContinue: @Sendable () -> Bool
    ) async throws -> CrispASREngine {
        try throwIfBeginInProgress()
        checkoutInProgress = true
        defer { checkoutInProgress = false }
        if let warmUpTask {
            await warmUpTask.value
        }
        try throwIfCheckoutAborted(shouldContinue)
        let makeEngine = makeEngine
        let build = await Task.detached(priority: .userInitiated) {
            makeEngine(modelURL, false)
        }.value
        // A build that yields no native engine (nil, mock, or another
        // non-native substitute) leaves nothing warmed for the recorded
        // path: the factory may have evicted the old engine before the
        // attempt, so forget the path outright, whichever one it names.
        if build.engine == nil || build.engine?.isMock == true || !(build.engine is CrispASREngine) {
            warmedModelPath = nil
        }
        // Swap point: the factory evicts (closes) the cached engine when
        // the build path differs from the cached one — before it
        // constructs the replacement, so even a build that then fails
        // (or an abort at the next checkpoint) has already closed the
        // previously warmed engine. Forget that path here, before any
        // exit below can leave it stale.
        if warmedModelPath != nil, warmedModelPath != modelURL.path {
            warmedModelPath = nil
        }
        try throwIfCheckoutAborted(shouldContinue)
        let engine = try validatedCheckoutEngine(from: build)
        engine.onEngineError = { [weak self] message in
            Task { @MainActor in self?.onEngineError?(message) }
        }
        try throwIfCheckoutAborted(shouldContinue)
        do {
            try await Task.detached(priority: .userInitiated) { try engine.prepare() }.value
        } catch {
            if warmedModelPath == modelURL.path {
                warmedModelPath = nil
            }
            if let engineError = error as? ASREngineError {
                onEngineUnavailable?(engineError)
                throw engineError
            }
            throw error
        }
        warmedModelPath = modelURL.path
        try throwIfCheckoutAborted(shouldContinue)
        let idle = try await awaitCheckoutIdle(engine, shouldContinue: shouldContinue)
        guard idle else {
            let failure = ASREngineError.createFailed(
                "ASR engine did not become idle for checkout"
            )
            if warmedModelPath == modelURL.path {
                warmedModelPath = nil
            }
            onEngineUnavailable?(failure)
            throw failure
        }
        try throwIfCheckoutAborted(shouldContinue)
        onCheckoutResolved?(engine.isMock, modelURL)
        engine.latchFinishingForImport()
        return engine
    }

    /// Entry guard of `checkoutWarmEngine`: a begin in flight owns the
    /// factory engine, so the checkout refuses on the unavailable
    /// channel before claiming anything.
    private func throwIfBeginInProgress() throws {
        guard !beginInProgress else {
            let failure = ASREngineError.createFailed(
                "Engine checkout refused while a session start is in progress"
            )
            onEngineUnavailable?(failure)
            throw failure
        }
    }

    /// The build-validation branch of `checkoutWarmEngine`: refuses a
    /// mock, missing, or non-native build through `onEngineUnavailable`,
    /// preserving the build's typed failure when one exists.
    private func validatedCheckoutEngine(from build: ASREngineBuild) throws -> CrispASREngine {
        guard let builtEngine = build.engine, !builtEngine.isMock,
              let engine = builtEngine as? CrispASREngine
        else {
            let failure = build.failure
                ?? ASREngineError.createFailed("no native ASR engine could be built for checkout")
            onEngineUnavailable?(failure)
            throw failure
        }
        return engine
    }

    /// The idle wait of `checkoutWarmEngine`: blocks on a semaphore, so
    /// it runs off the main actor; the finishing latch lands after the
    /// hop back, before the engine is returned. Nothing else can start
    /// a span decode on this engine before the caller receives it from
    /// that return, so latching there keeps the same ordering as
    /// latching at the moment idleness was detected.
    ///
    /// An already-idle engine answers a non-blocking probe without polling
    /// `shouldContinue`, so the abort checkpoints stay where they were.
    /// Otherwise the wait runs in bounded slices with `shouldContinue`
    /// polled before each one: a cancelled checkout throws
    /// `CancellationError` instead of parking out `drainTimeout` for
    /// someone else's long-running job. Returns false only when the drain
    /// budget runs out first.
    private func awaitCheckoutIdle(
        _ engine: CrispASREngine, shouldContinue: @Sendable () -> Bool
    ) async throws -> Bool {
        let immediatelyIdle = await Task.detached(priority: .userInitiated) {
            engine.awaitIdleJobs(timeout: 0)
        }.value
        if immediatelyIdle {
            return true
        }
        let deadline = ContinuousClock.now + Duration.seconds(engine.drainTimeout)
        while true {
            try throwIfCheckoutAborted(shouldContinue)
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return false }
            let remainingSeconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            let slice = min(Self.checkoutIdleSlice, remainingSeconds)
            let idle = await Task.detached(priority: .userInitiated) {
                engine.awaitIdleJobs(timeout: slice)
            }.value
            if idle {
                return true
            }
        }
    }

    /// Longest stretch the checkout idle wait sleeps between
    /// `shouldContinue` polls while in-flight engine work outlives it.
    private static let checkoutIdleSlice: TimeInterval = 0.25

    /// Checkpoint between checkout steps: a caller that no longer wants the
    /// checkout (its run was cancelled) stops it with `CancellationError`
    /// before the next step touches the engine.
    private func throwIfCheckoutAborted(_ shouldContinue: @Sendable () -> Bool) throws {
        if !shouldContinue() {
            throw CancellationError()
        }
    }

    /// Latches the factory's warm cache retired without closing its engine
    /// (see `ASREngineFactory.latchRetiredWithoutClose()`): for a caller
    /// that could not drain engine work first and must never free the
    /// session under a running decode.
    func latchRetiredWithoutClose() {
        ASREngineFactory.latchRetiredWithoutClose()
    }
}
