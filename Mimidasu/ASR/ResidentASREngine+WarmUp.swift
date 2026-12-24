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
    /// awaiting it. Returns nil when the runtime is quarantined, the path is
    /// held for an update, warm-up is retired, a checkout or session lease
    /// owns the engine, or the path is already warmed with no task queued.
    @discardableResult
    func scheduleWarmUpIfNeeded(modelURL: URL?) -> Task<Void, Never>? {
        guard let url = modelURL else { return nil }
        if let reason = warmUpSpawnRefusal(for: url) {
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

    /// Why a new warm-up task for the URL must not spawn right now, or nil
    /// when it may.
    private func warmUpSpawnRefusal(for url: URL) -> String? {
        if runtimeQuarantined {
            return "runtime is quarantined"
        }
        if let holdPath = updateHoldTargetPath, url.path == holdPath {
            return "path is held for an update"
        }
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
    /// engine and build, or skip. A quarantined runtime and a held update
    /// target never warm; a non-target warm-up that would evict the held
    /// target records its deferred path and skips instead.
    private func warmUpPlan(path: String) async -> WarmUpPlan {
        if let reason = warmUpSkipReason(path: path) {
            sessionDebugLog("[warmup] skipped: \(reason)")
            return .skip
        }
        normalizeWarmedState()
        if warmedModelPath == path {
            return .skip
        }
        if let cached = cachedEngine {
            if cachedPath == path {
                return .reuse(cached)
            }
            if let holdPath = updateHoldTargetPath, cachedPath == holdPath {
                deferredWarmUpPath = path
                sessionDebugLog("[warmup] deferred: cached engine is held for an update")
                return .skip
            }
            guard await evictCachedEngine() else {
                sessionDebugLog("[warmup] skipped: a lease or update hold owns the engine")
                return .skip
            }
            if let reason = warmUpSkipReason(path: path) {
                sessionDebugLog("[warmup] skipped: \(reason)")
                return .skip
            }
            normalizeWarmedState()
        }
        return .build
    }

    /// Why a warm-up plan must skip its path right now, or nil when it may
    /// proceed: a quarantined runtime, a retired owner, or the held update
    /// target never warms.
    private func warmUpSkipReason(path: String) -> String? {
        if runtimeQuarantined {
            return "runtime is quarantined"
        }
        if retired {
            return "engine is retired"
        }
        if let holdPath = updateHoldTargetPath, path == holdPath {
            return "path is held for an update"
        }
        return nil
    }

    /// Installs a built non-mock engine in the cache immediately (before
    /// prepare) so later same-path attempts share it even if prepare fails.
    /// Returns the engine to prepare, or nil when the task already finished,
    /// the owner retired, or the runtime became quarantined.
    private func installWarmUpBuild(
        _ build: ASREngineBuild, path: String, token: UUID
    ) async -> (any ASREngine)? {
        if retired || runtimeQuarantined {
            if let engine = build.engine, !engine.isMock {
                await closeEngine(engine)
            }
            normalizeWarmedState()
            clearWarmUpTaskIfCurrent(token)
            return nil
        }
        guard let engine = build.engine, !engine.isMock else {
            sessionDebugLog(
                "[warmup] no engine built: "
                    + "\(build.failure?.localizedDescription ?? "unknown failure")"
            )
            warmedModelPath = nil
            normalizeWarmedState()
            clearWarmUpTaskIfCurrent(token)
            return nil
        }
        cachedEngine = engine
        cachedPath = path
        normalizeWarmedState()
        return engine
    }

    /// Prepares the warm engine off the main actor, then publishes the
    /// warmed path on success or clears it on failure. An engine no longer
    /// cached at its path, a retired owner, or a quarantined runtime is never
    /// published as warm.
    private nonisolated func prepareWarmUpEngine(
        _ engine: any ASREngine, path: String, token: UUID
    ) async {
        do {
            try engine.prepare()
            await warmUpDidPrepare(engine, path: path, token: token)
        } catch {
            sessionDebugLog("[warmup] prepare failed: \(error.localizedDescription)")
            await warmUpDidFailPrepare(path: path, token: token)
        }
    }

    private func warmUpDidPrepare(
        _ engine: any ASREngine, path: String, token: UUID
    ) async {
        if retired || runtimeQuarantined {
            if cachedEngine === engine {
                cachedEngine = nil
                cachedPath = nil
                if warmedModelPath == path {
                    warmedModelPath = nil
                }
                normalizeWarmedState()
                await closeEngine(engine)
            }
            normalizeWarmedState()
            clearWarmUpTaskIfCurrent(token)
            return
        }
        guard cachedEngine === engine, cachedPath == path else {
            normalizeWarmedState()
            clearWarmUpTaskIfCurrent(token)
            return
        }
        warmedModelPath = path
        clearWarmUpTaskIfCurrent(token)
    }

    private func warmUpDidFailPrepare(path: String, token: UUID) {
        if warmedModelPath == path {
            warmedModelPath = nil
        }
        normalizeWarmedState()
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
