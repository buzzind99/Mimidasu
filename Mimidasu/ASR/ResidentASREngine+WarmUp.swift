import Foundation

/// The single warm-up chain owned by the resident engine: scheduling without
/// awaiting, predecessor joining, token-cleared task slot, off-main build and
/// prepare, and readiness publication through the owner.
extension ResidentASREngine {
    /// Loads the ASR model + compiles the Metal pipelines in the background
    /// and awaits completion. Joins an in-flight warm-up chain first.
    func warmUpIfNeeded(modelURL: URL?) async {
        guard let task = scheduleWarmUpIfNeeded(modelURL: modelURL) else { return }
        await task.value
    }

    /// Claims the warm-up task slot and spawns the background load without
    /// awaiting it. Returns nil when warm-up is retired, a checkout or
    /// session lease owns the engine, or the path is already warmed with no
    /// task queued.
    @discardableResult
    func scheduleWarmUpIfNeeded(modelURL: URL?) -> Task<Void, Never>? {
        guard let url = modelURL else { return nil }
        if let reason = warmUpSpawnRefusal() {
            sessionDebugLog("[warmup] skipped: \(reason)")
            return nil
        }
        if warmUpTask == nil, warmedModelPath == url.path {
            return nil
        }
        let predecessor = warmUpTask
        let token = UUID()
        let targetPath = url.path
        let makeEngine = makeEngine
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            if let predecessor {
                await predecessor.value
            }
            let plan = await warmUpPlan(path: targetPath)
            switch plan {
            case .skip:
                await MainActor.run { self.clearWarmUpTaskIfCurrent(token) }
            case let .reuse(engine):
                await prepareWarmUpEngine(engine, path: targetPath, token: token)
            case .build:
                sessionDebugLog("[warmup] preparing ASR engine in background")
                let build = makeEngine(url, false)
                let engine = await installWarmUpBuild(
                    build, path: targetPath, token: token
                )
                guard let engine else { return }
                await prepareWarmUpEngine(engine, path: targetPath, token: token)
            }
        }
        warmUpTask = task
        warmUpTaskToken = token
        return task
    }

    /// Why a new warm-up task must not spawn right now, or nil when it may.
    private func warmUpSpawnRefusal() -> String? {
        if retired {
            return "engine is retired"
        }
        if checkoutInProgress {
            return "a checkout owns the engine"
        }
        if beginInProgress || hasActiveLease {
            return "a session or lease owns the engine"
        }
        return nil
    }

    private enum WarmUpPlan: Sendable {
        case skip
        case reuse(any ASREngine)
        case build
    }

    /// Decides what the warm-up task does once its predecessor settled:
    /// reuse a same-path cached engine, evict an unleased different-path
    /// engine and build, or skip.
    private func warmUpPlan(path: String) async -> WarmUpPlan {
        if retired {
            sessionDebugLog("[warmup] skipped: engine is retired")
            return .skip
        }
        if warmedModelPath == path {
            return .skip
        }
        if let cached = cachedEngine {
            if cachedPath == path {
                return .reuse(cached)
            }
            guard await evictCachedEngine() else {
                sessionDebugLog("[warmup] skipped: a lease owns the engine")
                return .skip
            }
            if retired {
                sessionDebugLog("[warmup] skipped: engine is retired")
                return .skip
            }
        }
        return .build
    }

    /// Installs a built non-mock engine in the cache immediately (before
    /// prepare) so later same-path attempts share it even if prepare fails.
    /// Returns the engine to prepare, or nil when the task already finished.
    private func installWarmUpBuild(
        _ build: ASREngineBuild, path: String, token: UUID
    ) async -> (any ASREngine)? {
        if retired {
            if let engine = build.engine, !engine.isMock {
                await closeEngine(engine)
            }
            clearWarmUpTaskIfCurrent(token)
            return nil
        }
        guard let engine = build.engine, !engine.isMock else {
            sessionDebugLog(
                "[warmup] no engine built: "
                    + "\(build.failure?.localizedDescription ?? "unknown failure")"
            )
            warmedModelPath = nil
            clearWarmUpTaskIfCurrent(token)
            return nil
        }
        cachedEngine = engine
        cachedPath = path
        return engine
    }

    /// Prepares the warm engine off the main actor, then publishes the
    /// warmed path on success or clears it on failure.
    private nonisolated func prepareWarmUpEngine(
        _ engine: any ASREngine, path: String, token: UUID
    ) async {
        do {
            try engine.prepare()
            await MainActor.run {
                self.warmUpDidPrepare(path: path, token: token)
            }
        } catch {
            sessionDebugLog("[warmup] prepare failed: \(error.localizedDescription)")
            await MainActor.run {
                self.warmUpDidFailPrepare(token: token)
            }
        }
    }

    private func warmUpDidPrepare(path: String, token: UUID) {
        if !retired {
            warmedModelPath = path
        }
        clearWarmUpTaskIfCurrent(token)
    }

    private func warmUpDidFailPrepare(token: UUID) {
        warmedModelPath = nil
        clearWarmUpTaskIfCurrent(token)
    }

    /// Clears the retained slot only when its token is still current, so a
    /// late-finishing task never drops a successor's task.
    func clearWarmUpTaskIfCurrent(_ token: UUID) {
        if warmUpTaskToken == token {
            warmUpTask = nil
            warmUpTaskToken = nil
        }
    }
}
