import Foundation
import Observation
import Translation

/// Outcome of resolving a lane or bulk-run engine. `.timedOut` and
/// `.cancelled` are distinct on purpose: the timeout reports a still-starting
/// session, while a cancellation is a user-initiated stop/teardown whose
/// toasts are already cleared, so reporting it would post a stray message.
enum LaneEngineResolution: Sendable {
    case ready(any TranslationEngine)
    case timedOut
    case cancelled
}

/// The lane's two dedicated Apple sessions behind one seam: per-kind arming,
/// the target-gated engine hand-over, the awaited wait for that hand-over,
/// and the invalidate-and-rebuild cycle a `.translationTask` host re-fires
/// on. One arm per Apple kind (fast model, Apple Intelligence) owns its
/// config, the target it was built for, and the session handed over by its
/// host.
@Observable
@MainActor
final class RetranslateAppleSessions {
    /// One armed session. `config` is nil until the first retry through the
    /// kind arms it; `target` records what the armed config pins; `engine`
    /// is the session its `.translationTask` host handed over.
    private struct Arm {
        var config: TranslationSession.Configuration?
        var target: String?
        var engine: (any TranslationEngine)?
    }

    /// A bound wait for a hand-over: the kind and target it was registered
    /// for, and whether a lane generation turn may cancel it.
    private struct WaiterMeta {
        let kind: TranslationEngineKind
        let target: String
        let laneOwned: Bool
    }

    private var fastArm = Arm()
    private var hifiArm = Arm()

    @ObservationIgnored private let engineWaiters = WaitRegistry<LaneEngineResolution, WaiterMeta>()

    /// Hand-over waits currently parked — the observable form of a wait in
    /// flight, for callers that must not deliver past a boundary.
    var parkedWaiterCount: Int {
        engineWaiters.parkedCount
    }

    private let tierAvailability: AppleTierAvailability

    init(tierAvailability: AppleTierAvailability) {
        self.tierAvailability = tierAvailability
    }

    /// The fast-model session's config, read by its `.translationTask` host.
    var fastConfig: TranslationSession.Configuration? {
        fastArm.config
    }

    /// The Apple Intelligence session's config, read by its host.
    var hifiConfig: TranslationSession.Configuration? {
        hifiArm.config
    }

    /// The target the kind's armed config pins, if any.
    func armedTarget(for kind: TranslationEngineKind) -> String? {
        arm(for: kind)?.target
    }

    /// The stored session for an Apple kind — target-gated, so an armed
    /// config rebuilt for another target never serves a wait for this one.
    func engine(for kind: TranslationEngineKind, target: String) -> (any TranslationEngine)? {
        guard let arm = arm(for: kind), arm.target == target else { return nil }
        return arm.engine
    }

    /// Arms the kind's dedicated session on the first retry through it.
    /// Never reassigns an armed config: reassignment is a path SwiftUI's
    /// `.translationTask` may not reliably re-fire on, and a timeout keeps
    /// the config armed so the next click is instant once the session (or
    /// its language-pack prompt) lands. An armed config pins its target, so
    /// a retry whose target differs rebuilds through the proven
    /// invalidate-and-reassign path. Arming also clears the stored engine:
    /// the wait that follows must be for this config's hand-over, never a
    /// stale engine an unknown path left behind.
    func arm(kind: TranslationEngineKind, target: String) {
        guard var arm = arm(for: kind) else { return }
        guard arm.config == nil || arm.target != target else { return }
        if arm.config != nil {
            invalidateStoredConfig(for: kind)
        }
        arm.engine = nil
        arm.config = tierAvailability.makeConfig(
            target: target, highFidelity: kind == .appleHighFidelity
        )
        arm.target = target
        setArm(arm, for: kind)
    }

    /// Stores the session handed over by a `.translationTask` host and
    /// resumes the waits it answers. Gated on the kind having been armed at
    /// least once: a session for a lane that never armed must not be stored
    /// for the next lane to acquire instantly. `targetLanguage` is the
    /// session's own target: a late hand-over from a config superseded by a
    /// target rebuild is refused so a session pinned to another language can
    /// never serve this arm.
    func retranslateSessionArrived(
        kind: TranslationEngineKind, engine: any TranslationEngine,
        targetLanguage: Locale.Language? = nil
    ) {
        guard var arm = arm(for: kind), arm.config != nil, let target = arm.target else {
            return
        }
        if let targetLanguage,
           !Locale.Language(identifier: target).isEquivalent(to: targetLanguage)
        {
            return
        }
        arm.engine = engine
        setArm(arm, for: kind)
        engineWaiters.resumeAll(
            matching: { meta in meta.kind == kind && meta.target == target },
            with: .ready(engine)
        )
    }

    /// Waits bounded for the kind's session to be handed over for `target`.
    /// Returns the stored engine immediately when one exists; otherwise
    /// registers a continuation that the hand-over, the timeout, or task
    /// cancellation resolves. The deadline is monotonic because the timeout
    /// runs on `ContinuousClock` through `Task.sleep(for:)`.
    func awaitEngine(
        for kind: TranslationEngineKind, target: String, timeout: Duration,
        laneOwned: Bool
    ) async -> LaneEngineResolution {
        if Task.isCancelled {
            return .cancelled
        }
        if let engine = engine(for: kind, target: target) {
            return .ready(engine)
        }
        // No suspension exists between the stored-engine check above and
        // this registration, so a hand-over cannot land in between. A
        // cancellation that is already pending runs its handler's
        // main-actor hop only after the synchronous registration.
        return await engineWaiters.wait(
            timeout: timeout, timedOutOutcome: .timedOut, cancelledOutcome: .cancelled,
            meta: WaiterMeta(kind: kind, target: target, laneOwned: laneOwned)
        )
    }

    /// Cancels the hand-over waits a lane generation turn makes stale,
    /// leaving the bulk run's own resolution parked. Lane waiters are the
    /// per-row retries; only a teardown cancels the job's waiter too.
    func cancelLaneWaiters() {
        engineWaiters.resumeAll(matching: { meta in meta.laneOwned }, with: .cancelled)
    }

    /// Drops both armed-session states for a new lane generation. Armed
    /// configs are REBUILT, never nil-ed: a nil → fresh-equal-config
    /// transition is the path `.translationTask` does not reliably re-fire
    /// on, and the next retry through the kind would arm onto it while the
    /// host never fires. The rebuild preserves each config's target; a
    /// never-armed config stays nil (lazy arming preserved). Stored engines
    /// go with the old configs, and outstanding waits resolve as cancelled —
    /// no task can deliver past the generation boundary this marks.
    func teardown() {
        engineWaiters.resumeAll(matching: { _ in true }, with: .cancelled)
        for kind in [TranslationEngineKind.appleFast, .appleHighFidelity] {
            guard var arm = arm(for: kind), arm.config != nil,
                  let target = arm.target
            else {
                continue
            }
            // Mutate the stored config (bumping its version) before the
            // reassignment, the same invalidate-then-reassign shape the live
            // session's refresh uses so the host re-fires.
            invalidateStoredConfig(for: kind)
            arm.config = tierAvailability.makeConfig(
                target: target, highFidelity: kind == .appleHighFidelity
            )
            arm.engine = nil
            setArm(arm, for: kind)
        }
    }

    // MARK: - Wait bookkeeping

    private func arm(for kind: TranslationEngineKind) -> Arm? {
        switch kind {
        case .appleFast: fastArm
        case .appleHighFidelity: hifiArm
        default: nil
        }
    }

    /// Invalidates the kind's stored config in place so its version bumps
    /// before the fresh replacement is assigned.
    private func invalidateStoredConfig(for kind: TranslationEngineKind) {
        switch kind {
        case .appleFast: fastArm.config?.invalidate()
        case .appleHighFidelity: hifiArm.config?.invalidate()
        default: break
        }
    }

    private func setArm(_ arm: Arm, for kind: TranslationEngineKind) {
        switch kind {
        case .appleFast: fastArm = arm
        case .appleHighFidelity: hifiArm = arm
        default: break
        }
    }
}
