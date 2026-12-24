import Foundation

/// Code owned by the resident engine for borrowing into a live session and
/// checking out for an import run, plus the shared build validation, idle
/// wait, and abort checkpoints. Every cache/lease mutation stays on the
/// main actor.
extension ResidentASREngine {

    // MARK: - Live-session borrow

    /// Claims the resident engine for a live session: joins the warm-up
    /// chain, reuses a same-path cache hit, evicts a different-path cached
    /// engine only when no lease is held, or runs the pure builder. A native
    /// engine lands in the cache immediately and gets a session lease; a
    /// mock holds no lease and leaves a model-less cache and warmed path
    /// untouched. A quarantined runtime, a retired owner, and an update hold
    /// on the requested path refuse with a failure build instead of reusing
    /// or building.
    func borrowForSession(modelURL: URL?) async -> SessionBorrow {
        if let refusal = await borrowPreambleRefusal(modelURL: modelURL) {
            return refusal
        }
        guard let modelURL else {
            return SessionBorrow(build: makeEngine(nil, true), lease: nil)
        }
        if let handled = await cachedBorrowResult(modelURL: modelURL) {
            return handled
        }
        let build = makeEngine(modelURL, true)
        guard let engine = build.engine, !engine.isMock else {
            warmedModelPath = nil
            return SessionBorrow(build: build, lease: nil)
        }
        cachedEngine = engine
        cachedPath = modelURL.path
        normalizeWarmedState()
        return borrow(cached: engine, path: modelURL.path)
    }

    /// The refusal or outcome that precedes building for a borrow: an
    /// owner-local or process-wide quarantine, a retired owner, joining the
    /// warm-up chain, or the model-less mock borrow. Nil means build.
    private func borrowPreambleRefusal(modelURL: URL?) async -> SessionBorrow? {
        if retired {
            warmedModelPath = nil
            return SessionBorrow(build: ASREngineBuild(), lease: nil)
        }
        if runtimeQuarantined {
            return quarantinedBorrow()
        }
        while let task = warmUpTask {
            await joinWarmUpTask(task)
        }
        if runtimeQuarantined {
            return quarantinedBorrow()
        }
        if retired {
            warmedModelPath = nil
            return SessionBorrow(build: ASREngineBuild(), lease: nil)
        }
        guard modelURL != nil else {
            return SessionBorrow(build: makeEngine(nil, true), lease: nil)
        }
        return nil
    }

    /// Handles an update hold on the requested path, a same-path cache hit,
    /// or the eviction of a different-path cached engine before a build.
    private func cachedBorrowResult(modelURL: URL) async -> SessionBorrow? {
        if let holdPath = updateHoldTargetPath, modelURL.path == holdPath {
            return failedBorrow("ASR engine is held for a model update")
        }
        if let cached = cachedEngine, cachedPath == modelURL.path {
            return borrow(cached: cached, path: modelURL.path)
        }
        return await evictForBorrow()
    }

    private func evictForBorrow() async -> SessionBorrow? {
        guard cachedEngine != nil else { return nil }
        if hasActiveLease {
            return failedBorrow("ASR engine is in use by an active lease")
        }
        let evicted = await evictCachedEngine()
        if runtimeQuarantined {
            return quarantinedBorrow()
        }
        if retired {
            warmedModelPath = nil
            return SessionBorrow(build: ASREngineBuild(), lease: nil)
        }
        if !evicted {
            return failedBorrow("ASR engine is held for a model update")
        }
        return nil
    }

    private func quarantinedBorrow() -> SessionBorrow {
        SessionBorrow(build: quarantinedBuild(), lease: nil)
    }

    private func failedBorrow(_ message: String) -> SessionBorrow {
        SessionBorrow(
            build: ASREngineBuild(failure: .createFailed(message)), lease: nil
        )
    }

    private func borrow(cached engine: any ASREngine, path: String) -> SessionBorrow {
        let lease = makeSessionLease(path: path)
        return SessionBorrow(build: ASREngineBuild(engine: engine), lease: lease)
    }

    private func makeSessionLease(path: String) -> Lease {
        let lease = Lease(id: UUID(), modelPath: path)
        sessionLease = lease
        return lease
    }

    // MARK: - Import checkout

    /// Checks out the resident native engine for exclusive outside use:
    /// joins the warm-up chain, builds off-main with the mock refused,
    /// prepares off-main, waits out any in-flight engine work, reports the
    /// resolved engine, and latches streaming off before delivering the
    /// engine with its import lease. `wireEngine` runs before prepare so the
    /// engine's error channel is already connected. `resolve` runs after the
    /// final abort checkpoint and before streaming is latched off, so only a
    /// checkout that will deliver reports its resolution. `shouldContinue`
    /// is polled between steps and idle slices; a false value throws
    /// `CancellationError`. A quarantined runtime refuses at entry and is
    /// re-checked after every suspension before delivery.
    func checkoutWarmEngine(
        modelURL: URL,
        shouldContinue: @Sendable () -> Bool,
        wireEngine: (CrispASREngine) -> Void,
        resolve: @MainActor (CrispASREngine) -> Void = { _ in }
    ) async throws -> CheckoutLoan {
        try checkCheckoutAllowed()
        checkoutInProgress = true
        defer { checkoutInProgress = false }
        while let task = warmUpTask {
            await joinWarmUpTask(task)
        }
        try checkRuntimeQuarantined()
        try throwIfCheckoutAborted(shouldContinue)
        let build = await checkoutBuild(modelURL: modelURL)
        clearWarmPathAfterBuild(build, modelURL: modelURL)
        try checkRuntimeQuarantined()
        try throwIfCheckoutAborted(shouldContinue)
        let engine = try validatedCheckoutEngine(from: build)
        wireEngine(engine)
        try throwIfCheckoutAborted(shouldContinue)
        try await prepareCheckedOutEngine(engine, modelURL: modelURL)
        try checkRuntimeQuarantined()
        try throwIfCheckoutAborted(shouldContinue)
        try await awaitIdleForCheckout(
            engine, modelURL: modelURL, shouldContinue: shouldContinue
        )
        try checkRuntimeQuarantined()
        try throwIfCheckoutAborted(shouldContinue)
        resolve(engine)
        engine.latchFinishingForImport()
        let lease = Lease(id: UUID(), modelPath: modelURL.path)
        importLease = lease
        return CheckoutLoan(engine: engine, lease: lease)
    }

    /// Resolves the build for a checkout: cache hit same path, no build when
    /// retired, otherwise evict an unleased cached engine and build detached
    /// with the mock refused. A native result is cached immediately. A
    /// quarantined runtime, an eviction the update hold refused, or a
    /// quarantine latched while the build ran all yield a failure build
    /// instead of caching or handing out an engine.
    private func checkoutBuild(modelURL: URL) async -> ASREngineBuild {
        if retired {
            return ASREngineBuild()
        }
        if runtimeQuarantined {
            return quarantinedBuild()
        }
        if let cached = cachedEngine, cachedPath == modelURL.path {
            return ASREngineBuild(engine: cached)
        }
        if let refusal = await evictCachedEngineForCheckout() {
            return refusal
        }
        if retired {
            return ASREngineBuild()
        }
        let makeEngine = makeEngine
        let build = await Task.detached(priority: .userInitiated) {
            makeEngine(modelURL, false)
        }.value
        return await finishCheckoutBuild(build, modelURL: modelURL)
    }

    /// Evicts a different-path cached engine for a checkout, returning the
    /// refusal build when the runtime is quarantined, the owner retired, or
    /// the update hold or a lease froze the cache.
    private func evictCachedEngineForCheckout() async -> ASREngineBuild? {
        guard cachedEngine != nil else { return nil }
        let evicted = await evictCachedEngine()
        if runtimeQuarantined {
            return quarantinedBuild()
        }
        if retired {
            return ASREngineBuild()
        }
        if !evicted {
            if updateHoldTargetPath == cachedPath {
                return ASREngineBuild(
                    failure: .createFailed("ASR engine is held for a model update")
                )
            }
            return ASREngineBuild(
                failure: .createFailed("ASR engine is in use by an active lease")
            )
        }
        return nil
    }

    /// Caches a native checkout build, unless the runtime was quarantined
    /// while the build ran: then the engine is closed and the build refused.
    private func finishCheckoutBuild(
        _ build: ASREngineBuild, modelURL: URL
    ) async -> ASREngineBuild {
        if runtimeQuarantined {
            if let built = build.engine, !built.isMock {
                await closeEngine(built)
            }
            normalizeWarmedState()
            return quarantinedBuild()
        }
        if let built = build.engine, !built.isMock {
            cachedEngine = built
            cachedPath = modelURL.path
            normalizeWarmedState()
        }
        return build
    }

    /// A build that yields no concrete native engine leaves nothing warmed;
    /// a build for another path forgets the previously warmed path first.
    /// Readiness is normalized against the cached engine afterwards.
    private func clearWarmPathAfterBuild(_ build: ASREngineBuild, modelURL: URL) {
        if build.engine == nil || build.engine?.isMock == true
            || !(build.engine is CrispASREngine)
        {
            warmedModelPath = nil
        }
        if warmedModelPath != nil, warmedModelPath != modelURL.path {
            warmedModelPath = nil
        }
        normalizeWarmedState()
    }

    /// Validates a checkout build as a concrete non-mock engine, preserving
    /// the build's typed failure when one exists.
    private func validatedCheckoutEngine(
        from build: ASREngineBuild
    ) throws -> CrispASREngine {
        guard let builtEngine = build.engine, !builtEngine.isMock,
              let engine = builtEngine as? CrispASREngine
        else {
            throw build.failure
                ?? ASREngineError.createFailed(
                    "no native ASR engine could be built for checkout"
                )
        }
        return engine
    }

    private func prepareCheckedOutEngine(
        _ engine: CrispASREngine, modelURL: URL
    ) async throws {
        do {
            try await Task.detached(priority: .userInitiated) { try engine.prepare() }.value
        } catch {
            if warmedModelPath == modelURL.path {
                warmedModelPath = nil
            }
            throw error
        }
        if runtimeQuarantined {
            if warmedModelPath == modelURL.path {
                warmedModelPath = nil
            }
            normalizeWarmedState()
            throw ASREngineError.createFailed(ASRRuntimeQuarantine.restartMessage)
        }
        warmedModelPath = modelURL.path
    }

    private func awaitIdleForCheckout(
        _ engine: CrispASREngine, modelURL: URL,
        shouldContinue: @Sendable () -> Bool
    ) async throws {
        let idle = try await awaitCheckoutIdle(engine, shouldContinue: shouldContinue)
        guard idle else {
            let failure = ASREngineError.createFailed(
                "ASR engine did not become idle for checkout"
            )
            if warmedModelPath == modelURL.path {
                warmedModelPath = nil
            }
            throw failure
        }
    }

    // MARK: - Shared checkout waits

    /// Blocks on a semaphore off the main actor. An already-idle engine
    /// answers a non-blocking probe without polling `shouldContinue`; the
    /// wait otherwise runs in bounded slices with `shouldContinue` polled
    /// before each one so a cancelled checkout throws promptly.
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

    /// Longest stretch the checkout idle wait sleeps between `shouldContinue`
    /// polls while in-flight engine work outlives it.
    private static let checkoutIdleSlice: TimeInterval = 0.25

    private func throwIfCheckoutAborted(
        _ shouldContinue: @Sendable () -> Bool
    ) throws {
        if !shouldContinue() {
            throw CancellationError()
        }
    }
}
