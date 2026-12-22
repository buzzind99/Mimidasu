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
    /// untouched.
    func borrowForSession(modelURL: URL?) async -> SessionBorrow {
        while let task = warmUpTask {
            await task.value
        }
        guard let modelURL else {
            return SessionBorrow(build: makeEngine(nil, true), lease: nil)
        }
        if retired {
            warmedModelPath = nil
            return SessionBorrow(build: ASREngineBuild(), lease: nil)
        }
        if let cached = cachedEngine, cachedPath == modelURL.path {
            let lease = makeSessionLease(path: modelURL.path)
            return SessionBorrow(build: ASREngineBuild(engine: cached), lease: lease)
        }
        if cachedEngine != nil {
            if hasActiveLease {
                let failure = ASREngineError.createFailed(
                    "ASR engine is in use by an active lease"
                )
                return SessionBorrow(build: ASREngineBuild(failure: failure), lease: nil)
            }
            await evictCachedEngine()
            if retired {
                warmedModelPath = nil
                return SessionBorrow(build: ASREngineBuild(), lease: nil)
            }
        }
        let build = makeEngine(modelURL, true)
        guard let engine = build.engine, !engine.isMock else {
            warmedModelPath = nil
            return SessionBorrow(build: build, lease: nil)
        }
        cachedEngine = engine
        cachedPath = modelURL.path
        let lease = makeSessionLease(path: modelURL.path)
        return SessionBorrow(build: build, lease: lease)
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
    /// `CancellationError`.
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
            await task.value
        }
        try throwIfCheckoutAborted(shouldContinue)
        let build = await checkoutBuild(modelURL: modelURL)
        clearWarmPathAfterBuild(build, modelURL: modelURL)
        try throwIfCheckoutAborted(shouldContinue)
        let engine = try validatedCheckoutEngine(from: build)
        wireEngine(engine)
        try throwIfCheckoutAborted(shouldContinue)
        try await prepareCheckedOutEngine(engine, modelURL: modelURL)
        try throwIfCheckoutAborted(shouldContinue)
        try await awaitIdleForCheckout(
            engine, modelURL: modelURL, shouldContinue: shouldContinue
        )
        try throwIfCheckoutAborted(shouldContinue)
        resolve(engine)
        engine.latchFinishingForImport()
        let lease = Lease(id: UUID(), modelPath: modelURL.path)
        importLease = lease
        return CheckoutLoan(engine: engine, lease: lease)
    }

    /// Resolves the build for a checkout: cache hit same path, no build when
    /// retired, otherwise evict an unleased cached engine and build detached
    /// with the mock refused. A native result is cached immediately.
    private func checkoutBuild(modelURL: URL) async -> ASREngineBuild {
        if retired {
            return ASREngineBuild()
        }
        if let cached = cachedEngine, cachedPath == modelURL.path {
            return ASREngineBuild(engine: cached)
        }
        if cachedEngine != nil {
            guard await evictCachedEngine() else {
                let failure = ASREngineError.createFailed(
                    "ASR engine is in use by an active lease"
                )
                return ASREngineBuild(failure: failure)
            }
        }
        if retired {
            return ASREngineBuild()
        }
        let makeEngine = makeEngine
        let build = await Task.detached(priority: .userInitiated) {
            makeEngine(modelURL, false)
        }.value
        if let built = build.engine, !built.isMock {
            cachedEngine = built
            cachedPath = modelURL.path
        }
        return build
    }

    /// A build that yields no concrete native engine leaves nothing warmed;
    /// a build for another path forgets the previously warmed path first.
    private func clearWarmPathAfterBuild(_ build: ASREngineBuild, modelURL: URL) {
        if build.engine == nil || build.engine?.isMock == true
            || !(build.engine is CrispASREngine)
        {
            warmedModelPath = nil
        }
        if warmedModelPath != nil, warmedModelPath != modelURL.path {
            warmedModelPath = nil
        }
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
