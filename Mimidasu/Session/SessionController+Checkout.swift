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
    /// completion hop, before the task completes, so joiners observe it)
    /// and cleared again for the path on failure.
    func warmUpIfNeeded(modelURL: URL?) async {
        guard warmUpEnabled(), let url = modelURL else { return }
        if checkoutInProgress {
            sessionDebugLog("[warmup] skipped: a checkout owns the factory engine")
            return
        }
        // Claim the task slot in this call's first synchronous turn, before
        // any suspension: a checkout arriving while this call is suspended
        // on its predecessor still sees (and joins) this task, so the load
        // below can never run beside a checkout build for another path.
        // The predecessor join happens inside the task instead.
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
                return
            }
            sessionDebugLog("[warmup] preparing ASR engine in background")
            let prepared: Bool = {
                guard let engine = makeEngine(url, false).engine else { return false }
                do {
                    try engine.prepare()
                    return true
                } catch {
                    return false
                }
            }()
            await MainActor.run {
                if prepared {
                    self.warmedModelPath = url.path
                } else if self.warmedModelPath == url.path {
                    self.warmedModelPath = nil
                }
            }
        }
        warmUpTask = task
        warmUpTaskToken = token
        await task.value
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
    /// that prepare succeeds (cleared on failure); finally wait out any
    /// in-flight engine work off the main actor and latch streaming off
    /// before returning, so nothing can dispatch a concurrent decode on
    /// the session afterwards. `onCheckoutResolved` fires only at
    /// delivery — after prepare, the idle wait, and the final abort
    /// checkpoint — so the owner's engine-failure state clears only when
    /// an engine is actually handed out.
    /// `shouldContinue` is polled between steps; a false value throws
    /// `CancellationError`.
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
        let idle = await awaitCheckoutIdle(engine)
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
    private func awaitCheckoutIdle(_ engine: CrispASREngine) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            engine.awaitIdleJobs(timeout: engine.drainTimeout)
        }.value
    }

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
