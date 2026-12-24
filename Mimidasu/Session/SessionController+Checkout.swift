import Foundation

/// Controller-facing warm-up, checkout, and retirement facades over the
/// resident engine owner. The controller keeps no warm cache, readiness
/// path, or checkout claim of its own; these forward to `resident` and map
/// owner-thrown engine failures onto the controller's callbacks.
extension SessionController {
    /// Loads the ASR model + compiles the Metal pipelines in the background
    /// so the first session start is instant. Async and joinable through the
    /// owner's single warm-up chain. A repeat call for the warmed path is a
    /// no-op; any failure clears the recorded path.
    func warmUpIfNeeded(modelURL: URL?) async {
        guard warmUpEnabled() else { return }
        await resident.warmUpIfNeeded(modelURL: modelURL)
    }

    /// Claims the owner's warm-up task slot and spawns the background load
    /// without awaiting it. Returns nil when warm-up is disabled, no URL is
    /// supplied, or the owner refuses the spawn (quarantined runtime, held
    /// update target, retired, checkout, begin, active lease, or already
    /// warmed with no task queued).
    @discardableResult
    func scheduleWarmUpIfNeeded(modelURL: URL?) -> Task<Void, Never>? {
        guard warmUpEnabled() else { return nil }
        return resident.scheduleWarmUpIfNeeded(modelURL: modelURL)
    }

    /// Checks out the warm native engine for exclusive import use and
    /// returns the engine together with its import lease. The lease stays
    /// held until the caller releases it through `releaseImportLease`;
    /// `onEngineError` is wired before prepare, and `onCheckoutResolved`
    /// fires only on successful delivery, as the owner resolves the engine
    /// and before the engine latches finishing for import. Engine failures
    /// surface through `onEngineUnavailable` before being rethrown;
    /// cancellation does not.
    func checkoutWarmEngine(
        modelURL: URL, shouldContinue: @Sendable () -> Bool
    ) async throws -> ResidentASREngine.CheckoutLoan {
        try throwIfModelUpdateInFlight()
        do {
            return try await resident.checkoutWarmEngine(
                modelURL: modelURL,
                shouldContinue: shouldContinue,
                wireEngine: { [weak self] engine in
                    engine.onEngineError = { [weak self] message in
                        Task { @MainActor in self?.onEngineError?(message) }
                    }
                },
                resolve: { [weak self] engine in
                    self?.onCheckoutResolved?(engine.isMock, modelURL)
                }
            )
        } catch let failure as ASREngineError {
            onEngineUnavailable?(failure)
            throw failure
        }
    }

    /// Releases an import run's lease once the producer terminated or
    /// restaged. Idempotent and token-checked by the owner.
    func releaseImportLease(_ lease: ResidentASREngine.Lease) {
        resident.releaseImportLease(lease)
    }

    /// Latches retirement without closing the warm engine: for a caller
    /// that could not drain engine work first and must never free the
    /// session under a running decode.
    func latchRetiredWithoutClose() {
        resident.latchRetiredWithoutClose()
    }

    /// Freezes the updating model's path so warm-up and generic eviction
    /// leave its warm engine for the settlement operation.
    func holdUpdateTarget(_ path: String) {
        resident.holdUpdateTarget(path)
    }

    /// Releases the update hold and returns the non-target warm-up path that
    /// was deferred while the hold was active, if any.
    @discardableResult
    func releaseUpdateHold() -> String? {
        resident.releaseUpdateHold()
    }

    /// Evicts only the engine cached at the updating model's path, joining
    /// any warm-up chain to completion and reporting whether its close
    /// drained cleanly.
    func prepareUpdateEviction(targetPath: String) async -> UpdateEvictionOutcome {
        await resident.prepareUpdateEviction(targetPath: targetPath)
    }
}
