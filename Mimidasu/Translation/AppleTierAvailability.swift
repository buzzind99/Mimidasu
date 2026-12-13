import Foundation
import Translation

/// Pair-scoped availability of the high-fidelity (Apple Intelligence)
/// translation strategy: the landed probe evidence, the supersede token,
/// the tier resolution that degrades an unsupported high-fidelity pick to
/// the fast model, and the strategy application for a session
/// configuration. The target-language catalog lives separately in
/// `AppleTranslationAvailability`.
@MainActor
@Observable
final class AppleTierAvailability {
    /// Outcome of waiting for a pair's probe to land. `.cancelled` is
    /// distinct from `.timedOut`: a stop already cleared the toast stack,
    /// so a cancelled wait must report nothing.
    enum ProbeLandingWait: Sendable {
        case landed
        case timedOut
        case cancelled
    }

    /// Landed probe evidence: (installed, the pair it was probed for).
    /// `(false, nil)` until a landing; every `beginProbe` resets it.
    private(set) var probe: (installed: Bool, targetCode: String?) = (false, nil)

    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private let check: @Sendable (String) async -> Bool

    /// What one bound wait for a pair's landing is parked on: the pair it
    /// waits for, and whether a lane generation turn may cancel it.
    private struct LandingWaiterMeta {
        let targetCode: String
        let laneOwned: Bool
    }

    @ObservationIgnored private let landingWaiters = WaitRegistry<ProbeLandingWait, LandingWaiterMeta>()

    init(check: @escaping @Sendable (String) async -> Bool = AppleTierAvailability.check) {
        self.check = check
    }

    /// True when the OS exposes the high-fidelity strategy API (macOS 26.4+).
    static var supportsStrategySelection: Bool {
        guard #available(macOS 26.4, *) else { return false }
        return true
    }

    /// Re-fires the activation probe for `targetCode`: evidence resets
    /// synchronously, the async landing applies unless superseded.
    func beginProbe(for targetCode: String) {
        probe = (false, nil)
        sequence += 1
        let sequence = sequence
        let check = check
        Task { @MainActor [weak self] in
            let installed = await check(targetCode)
            guard let self,
                  sequence == self.sequence
            else { return }
            land(installed: installed, targetCode: targetCode)
        }
    }

    /// Records a landing — the probe task's write and the test seam —
    /// resuming every wait registered for the landed pair.
    func land(installed: Bool, targetCode: String?) {
        probe = (installed, targetCode)
        guard let targetCode else { return }
        landingWaiters.resumeAll(
            matching: { meta in meta.targetCode == targetCode }, with: .landed
        )
    }

    /// Cancels the probe waits a lane generation turn makes stale. The probe
    /// only gates lane deferrals, so every waiter is lane-owned today.
    func cancelLaneWaiters() {
        landingWaiters.resumeAll(matching: { meta in meta.laneOwned }, with: .cancelled)
    }

    /// Drops an airborne probe without touching the landed evidence.
    func supersedeInFlightProbe() {
        sequence += 1
    }

    /// Waits bounded for `targetCode`'s probe to land. Already-landed
    /// evidence answers immediately; otherwise a continuation is resumed by
    /// the landing, the timeout, or task cancellation. The probe itself is a
    /// fast async check fired by an activation — the bound only catches
    /// pathological cases, and a monotonic clock keeps a wall-clock change
    /// from stretching it.
    func awaitProbeLanding(
        for targetCode: String, timeout: Duration, laneOwned: Bool
    ) async -> ProbeLandingWait {
        if Task.isCancelled {
            return .cancelled
        }
        if probeLanded(for: targetCode) {
            return .landed
        }
        // No suspension exists between the landed check above and this
        // registration, so the evidence cannot land in between.
        return await landingWaiters.wait(
            timeout: timeout, timedOutOutcome: .timedOut, cancelledOutcome: .cancelled,
            meta: LandingWaiterMeta(targetCode: targetCode, laneOwned: laneOwned)
        )
    }

    // Pair-scoped evidence

    /// The last landing was recorded for exactly `targetCode`.
    func probeLanded(for targetCode: String) -> Bool {
        probe.targetCode == targetCode
    }

    /// The pair has landed evidence and the strategy is not installed.
    func knownUnavailable(for targetCode: String) -> Bool {
        probeLanded(for: targetCode) && !probe.installed
    }

    /// The OS supports strategy selection, the pair's probe landed, and the
    /// strategy is installed.
    func available(for targetCode: String) -> Bool {
        Self.supportsStrategySelection && probeLanded(for: targetCode) && probe.installed
    }

    /// High fidelity can be offered: the OS supports it and no landing for
    /// this pair says it is unavailable.
    func offersHighFidelity(for targetCode: String) -> Bool {
        Self.supportsStrategySelection && !knownUnavailable(for: targetCode)
    }

    /// The pair's identity is established: below the strategy API the fast
    /// model is the only identity, and above it a landing is required.
    func identityKnown(for targetCode: String) -> Bool {
        !Self.supportsStrategySelection || probeLanded(for: targetCode)
    }

    // Resolution

    /// Degrades a high-fidelity selection to the fast model where the OS
    /// lacks the API or the pair's landing says it is unavailable. Every
    /// other tier — including high fidelity with no evidence for the pair —
    /// passes through unchanged.
    func effectiveTier(_ tier: RetranslateEngine, targetCode: String) -> RetranslateEngine {
        // The degrade is implemented once, on the kind; this spelling bridges
        // through the selection's kind (external selections share their
        // kind's raw value, so the way back is the raw-value lookup).
        guard let kind = tier.kind else { return tier }
        let effective = effectiveKind(kind, targetCode: targetCode)
        return RetranslateEngine(rawValue: effective.rawValue) ?? tier
    }

    /// The engine-kind spelling of `effectiveTier(_:targetCode:)` — and the
    /// one implementation of the degrade: both spellings route through here.
    func effectiveKind(_ kind: TranslationEngineKind, targetCode: String) -> TranslationEngineKind {
        guard kind == .appleHighFidelity else { return kind }
        guard Self.supportsStrategySelection, !knownUnavailable(for: targetCode) else {
            return .appleFast
        }
        return kind
    }

    /// Applies the selected strategy where the API exists; no-op below 26.4.
    func applyPreferredStrategy(to config: inout TranslationSession.Configuration, highFidelity: Bool) {
        guard #available(macOS 26.4, *) else { return }
        config.preferredStrategy = highFidelity ? .highFidelity : .lowLatency
    }

    /// ja→`target` session configuration with the strategy applied
    /// EXPLICITLY above the strategy API: the property's default follows the
    /// SDK the app was built against, which would hand every session the
    /// same model and return byte-identical text where a distinct lane
    /// model is the point. Below the strategy API the config stays plain
    /// (the session is the fast model by definition). The one builder for
    /// the live session and both dedicated lane sessions.
    func makeConfig(
        target: String, highFidelity: Bool
    ) -> TranslationSession.Configuration {
        var config = TranslationSession.Configuration(
            source: Locale.Language(identifier: TargetLanguage.japaneseCode),
            target: Locale.Language(identifier: target)
        )
        applyPreferredStrategy(to: &config, highFidelity: highFidelity)
        return config
    }

    /// The real probe: asks `LanguageAvailability` whether the
    /// high-fidelity strategy is installed for ja→`targetCode`. Only
    /// `.installed` counts — a downloadable pair still runs the fast model —
    /// and older systems report false.
    nonisolated static func check(targetCode: String) async -> Bool {
        guard #available(macOS 26.4, *) else { return false }
        let availability = LanguageAvailability(preferredStrategy: .highFidelity)
        let status = await availability.status(
            from: Locale.Language(identifier: TargetLanguage.japaneseCode),
            to: Locale.Language(identifier: targetCode)
        )
        return status == .installed
    }
}
