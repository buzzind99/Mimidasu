import Foundation

/// The typed result of evicting the warm engine for one updating model path.
enum UpdateEvictionOutcome: Equatable, Sendable {
    /// No cached engine or warm-up task existed for the target path.
    case ready
    /// A cached target engine was dropped and closed cleanly.
    case evicted
    /// A session or import lease, a begin, or a checkout owns the engine.
    case refusedByLeaseOrCheckout
    /// The target engine's native close leaked its drain.
    case closeLeaked
    /// The runtime was already quarantined or became quarantined while settling.
    case runtimePoisoned
}

/// Target-scoped update settlement: freezing generic eviction of the held
/// target, holding the update gate, and evicting only the target engine after
/// joining the warm-up chain to completion and proving its close clean.
extension ResidentASREngine {
    /// Freezes the given model path as the update target for the gate's
    /// duration: warm-up and generic eviction refuse to touch it until the
    /// hold is released.
    func holdUpdateTarget(_ path: String) {
        updateHoldTargetPath = path
    }

    /// Releases the update hold and returns the non-target warm-up path that
    /// was deferred because it would have evicted the held target, if any.
    @discardableResult
    func releaseUpdateHold() -> String? {
        updateHoldTargetPath = nil
        let deferred = deferredWarmUpPath
        deferredWarmUpPath = nil
        return deferred
    }

    /// Evicts only the engine cached at `targetPath` for an in-flight model
    /// update. Joins the warm-up chain to completion without cancelling it,
    /// refuses while a lease, begin, or checkout owns the engine, drops the
    /// target cache entry before closing it off-main, and re-checks leases
    /// and quarantine after every suspension. The settlement is
    /// non-permanent: retirement stays untouched, another model's cached
    /// engine and warm bookkeeping stay intact, and a stale target warmed
    /// path is normalized away.
    func prepareUpdateEviction(targetPath: String) async -> UpdateEvictionOutcome {
        var evictedAny = false
        while true {
            if let failure = settlementGateFailure() {
                return failure
            }
            if let task = warmUpTask {
                await joinWarmUpTask(task)
                continue
            }
            guard let engine = cachedTargetEngine(targetPath: targetPath) else {
                clearStaleSettlementWarmedPath(targetPath: targetPath)
                return evictedAny ? .evicted : .ready
            }
            cachedEngine = nil
            cachedPath = nil
            clearStaleSettlementWarmedPath(targetPath: targetPath)
            let closedCleanly = await closeEngine(engine)
            if !closedCleanly {
                return .closeLeaked
            }
            if runtimeQuarantined {
                return .runtimePoisoned
            }
            evictedAny = true
        }
    }

    /// The refusal a settlement iteration reports before inspecting its
    /// cache: quarantine first, then any lease, begin, or checkout claim.
    private func settlementGateFailure() -> UpdateEvictionOutcome? {
        if runtimeQuarantined {
            return .runtimePoisoned
        }
        if hasActiveLease || beginInProgress || checkoutInProgress {
            return .refusedByLeaseOrCheckout
        }
        return nil
    }

    /// The cached engine only when it sits at the settlement target path.
    private func cachedTargetEngine(targetPath: String) -> (any ASREngine)? {
        guard cachedEngine != nil, cachedPath == targetPath else { return nil }
        return cachedEngine
    }

    /// Clears a stale target warmed path and normalizes mismatched readiness
    /// while leaving a non-target engine's legitimate warmed path intact.
    private func clearStaleSettlementWarmedPath(targetPath: String) {
        if warmedModelPath == targetPath {
            warmedModelPath = nil
        }
        normalizeWarmedState()
    }

    /// Joins one warm-up task to completion and clears its slot when the
    /// task's own token is still current. The task is never cancelled.
    func joinWarmUpTask(_ task: Task<Void, Never>) async {
        let token = warmUpTaskToken
        await task.value
        if let token {
            clearWarmUpTaskIfCurrent(token)
        }
    }
}
