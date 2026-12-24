import Foundation

/// The one custodian of the resident ASR engine: it owns the warm cache and
/// its path, the warmed-path readiness record, the single warm-up chain,
/// eviction, retirement, the begin/checkout claims, and the borrower leases
/// that keep an in-use engine from being closed or replaced. All mutation
/// happens on the main actor; detached builds hop back here to install.
@MainActor
final class ResidentASREngine {
    /// One borrower's claim on the resident native engine. `modelPath` is the
    /// model the lease was granted for; nil for a model-less native engine.
    struct Lease: Hashable, Sendable {
        let id: UUID
        let modelPath: String?
    }

    /// The checked-out native engine plus the import lease that keeps it
    /// resident until the producer ends and releases the loan.
    struct CheckoutLoan: Sendable {
        let engine: CrispASREngine
        let lease: Lease
    }

    /// The outcome of one live-session borrow: the build to run, and for a
    /// native engine the session lease that is released at stop or rollback.
    struct SessionBorrow: Sendable {
        let build: ASREngineBuild
        let lease: Lease?
    }

    /// The pure builder seam: returns the engine for one attempt (or the
    /// failure / fallback decision). The owner caches its non-mock results.
    let makeEngine: @Sendable (URL?, Bool) -> ASREngineBuild
    /// The process-wide runtime quarantine shared with the rest of the app.
    let quarantine: ASRRuntimeQuarantine

    /// The cached non-mock engine and the model path it was built for.
    var cachedEngine: (any ASREngine)?
    var cachedPath: String?
    /// The path whose engine prepared successfully for reuse.
    var warmedModelPath: String?
    /// The retained warm-up task and its slot identity.
    var warmUpTask: Task<Void, Never>?
    var warmUpTaskToken: UUID?
    /// True from a `begin` entry until its exit: a checkout requested in
    /// that window refuses instead of swapping the engine under begin's
    /// build.
    var beginInProgress = false
    /// True while a checkout flow owns the engine.
    var checkoutInProgress = false
    /// Latched by retirement; once set, no build or warm-up starts.
    var retired = false
    /// Latched when a close had to leak its session; the runtime's
    /// cached-model free must never run again in this process.
    var runtimePoisoned = false
    /// True when this owner poisoned the runtime or the process-wide
    /// quarantine is latched.
    var runtimeQuarantined: Bool {
        runtimePoisoned || quarantine.isQuarantined
    }

    /// The model path whose warm engine is frozen for an update in flight;
    /// warm-up and generic eviction may not drop or rebuild it while held.
    var updateHoldTargetPath: String?
    /// The non-target path whose warm-up was skipped because it would have
    /// evicted the held update target.
    var deferredWarmUpPath: String?

    var sessionLease: Lease?
    var importLease: Lease?

    init(
        makeEngine: @escaping @Sendable (URL?, Bool) -> ASREngineBuild = { modelURL, allowMock in
            ASREngineFactory.makeEngine(modelURL: modelURL, allowMock: allowMock)
        },
        quarantine: ASRRuntimeQuarantine = .shared
    ) {
        self.makeEngine = makeEngine
        self.quarantine = quarantine
    }

    // MARK: - Lease state

    var hasActiveLease: Bool {
        sessionLease != nil || importLease != nil
    }

    var sessionLeaseHeld: Bool {
        sessionLease != nil
    }

    var importLeaseHeld: Bool {
        importLease != nil
    }

    // MARK: - Exclusion claims

    func beginClaim() {
        beginInProgress = true
    }

    func endBeginClaim() {
        beginInProgress = false
    }

    /// A session start is refused while a checkout owns the engine, or
    /// while a file import still holds the engine under its lease. A
    /// quarantined runtime refuses every start with the restart message.
    func checkBeginAllowed() throws {
        try checkRuntimeQuarantined()
        if checkoutInProgress {
            throw ASREngineError.createFailed(
                "Session start refused while an engine checkout is in progress"
            )
        }
        if importLease != nil {
            throw ASREngineError.createFailed(
                "Session start refused while a file import is using the engine"
            )
        }
    }

    /// A checkout is refused while a session start is in flight, a live
    /// session holds the engine, an import run holds its lease, or another
    /// checkout is in progress. A quarantined runtime refuses every checkout
    /// with the restart message.
    func checkCheckoutAllowed() throws {
        try checkRuntimeQuarantined()
        if beginInProgress {
            throw ASREngineError.createFailed(
                "Engine checkout refused while a session start is in progress"
            )
        }
        if sessionLease != nil {
            throw ASREngineError.createFailed(
                "Engine checkout refused while a live session holds the engine"
            )
        }
        if importLease != nil {
            throw ASREngineError.createFailed(
                "Engine checkout refused while an import engine is in use"
            )
        }
        if checkoutInProgress {
            throw ASREngineError.createFailed(
                "Engine checkout refused while another checkout is in progress"
            )
        }
    }

    /// Refuses ASR work once this owner or the process-wide runtime is
    /// quarantined.
    func checkRuntimeQuarantined() throws {
        if runtimeQuarantined {
            throw ASREngineError.createFailed(ASRRuntimeQuarantine.restartMessage)
        }
    }

    /// The build a quarantined owner hands back: no engine, restart copy.
    func quarantinedBuild() -> ASREngineBuild {
        ASREngineBuild(failure: .createFailed(ASRRuntimeQuarantine.restartMessage))
    }

    // MARK: - Session lease transitions

    func releaseSessionLease(_ lease: Lease?) {
        guard let lease, sessionLease?.id == lease.id else { return }
        sessionLease = nil
    }

    func releaseImportLease(_ lease: Lease) {
        guard importLease?.id == lease.id else { return }
        importLease = nil
    }

    /// Records readiness after the session fully acquired its engine.
    func sessionDidStart(_ lease: Lease?) {
        guard let lease, sessionLease?.id == lease.id else { return }
        if let path = lease.modelPath {
            warmedModelPath = path
        }
    }

    /// Rolls back a failed session acquisition. A lease that still names the
    /// current session clears readiness and releases it; a stale lease from
    /// an earlier session is a no-op so a newer session's warmed path and
    /// lease survive. A nil lease (a model-less native build) clears readiness.
    func sessionAcquireFailed(_ lease: Lease?) {
        if let lease {
            guard sessionLease?.id == lease.id else { return }
            sessionLease = nil
            warmedModelPath = nil
            return
        }
        warmedModelPath = nil
    }

    // MARK: - Cache eviction

    /// Drops the cached engine only when no borrower holds a lease and no
    /// update hold freezes its path, closing it when it is a concrete native
    /// engine; a leaked close poisons the runtime and latches the
    /// process-wide quarantine. Other engine types are simply dropped. The
    /// cache entry is removed on the main actor before the close runs off
    /// it, so a close that drains in-flight work never blocks the main
    /// actor. Readiness is normalized so a missing or dropped engine never
    /// leaves a stale warmed path. Returns false when a lease or an update
    /// hold refused the eviction.
    @discardableResult
    func evictCachedEngine() async -> Bool {
        guard !hasActiveLease else { return false }
        guard let engine = cachedEngine else {
            normalizeWarmedState()
            return true
        }
        if let holdPath = updateHoldTargetPath, cachedPath == holdPath {
            return false
        }
        let droppedPath = cachedPath
        cachedEngine = nil
        cachedPath = nil
        if let droppedPath, warmedModelPath == droppedPath {
            warmedModelPath = nil
        }
        normalizeWarmedState()
        await closeEngine(engine)
        normalizeWarmedState()
        return true
    }

    /// Closes a concrete native engine off the main actor. Returns false and
    /// latches both this owner's poison flag and the process-wide quarantine
    /// when the drain leaked the session; other engine types close
    /// vacuously clean.
    @discardableResult
    func closeEngine(_ engine: any ASREngine) async -> Bool {
        guard let crisp = engine as? CrispASREngine else { return true }
        let drained = await Task.detached(priority: .userInitiated) {
            crisp.close()
        }.value
        if !drained {
            runtimePoisoned = true
            quarantine.latch()
            return false
        }
        return true
    }

    /// Enforces the cache/readiness invariant: nothing is warmed unless the
    /// cached engine sits at that exact path.
    func normalizeWarmedState() {
        if cachedEngine == nil || cachedPath != warmedModelPath {
            warmedModelPath = nil
        }
    }
}
