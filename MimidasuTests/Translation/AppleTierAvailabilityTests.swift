import Foundation
@testable import Mimidasu
import Synchronization
import Testing
import Translation

/// Drives the tier-availability module directly: the pair-scoped landing
/// evidence, the offer and identity truth tables, the high-fidelity degrade,
/// the strategy application, and the sequence that drops superseded probe
/// landings.
@MainActor
@Suite("Apple tier availability", Tier2Trait())
struct AppleTierAvailabilityTests {

    private let pair = "fr"
    private let foreignPair = "de"

    /// Evidence layouts the tier and kind resolution must agree on.
    enum Evidence: String, CaseIterable, Sendable {
        case unlanded
        case installedForPair
        case notInstalledForPair
        case installedForForeignPair
        case notInstalledForForeignPair
    }

    private func makeSUT(installed: Bool = false) -> AppleTierAvailability {
        AppleTierAvailability(check: { _ in installed })
    }

    private func seed(_ evidence: Evidence, on sut: AppleTierAvailability) {
        switch evidence {
        case .unlanded:
            break
        case .installedForPair:
            sut.land(installed: true, targetCode: pair)
        case .notInstalledForPair:
            sut.land(installed: false, targetCode: pair)
        case .installedForForeignPair:
            sut.land(installed: true, targetCode: foreignPair)
        case .notInstalledForForeignPair:
            sut.land(installed: false, targetCode: foreignPair)
        }
    }

    // MARK: - Landed evidence

    @Test("evidence starts absent for every pair")
    func evidenceStartsAbsent() {
        let sut = makeSUT()

        #expect(!sut.probe.installed)
        #expect(sut.probe.targetCode == nil)
    }

    // MARK: - Offer and identity

    @Test("strategy support follows the OS availability gate")
    func strategySupportFollowsOSGate() throws {
        guard AppleTierAvailability.supportsStrategySelection else {
            #expect(!AppleTierAvailability.supportsStrategySelection)
            try Test.cancel("strategy selection requires macOS 26.4")
        }

        #expect(AppleTierAvailability.supportsStrategySelection)
    }

    /// One evidence layout with every table column the union test asserts.
    struct EvidenceRow: Sendable {
        let evidence: Evidence
        let offers: Bool
        let offersForeign: Bool
        let knownUnavailable: Bool
        let landsForPair: Bool
        let foreignIdentityAbsent: Bool
        let foreignUnavailable: Bool
        let available: Bool
    }

    @Test(
        "offer, identity, and availability tables follow the landed evidence",
        arguments: [
            EvidenceRow(
                evidence: .unlanded, offers: true, offersForeign: true, knownUnavailable: false,
                landsForPair: false, foreignIdentityAbsent: true, foreignUnavailable: false,
                available: false
            ),
            EvidenceRow(
                evidence: .installedForPair, offers: true, offersForeign: true,
                knownUnavailable: false, landsForPair: true, foreignIdentityAbsent: true,
                foreignUnavailable: false, available: true
            ),
            EvidenceRow(
                evidence: .notInstalledForPair, offers: false, offersForeign: true,
                knownUnavailable: true, landsForPair: true, foreignIdentityAbsent: true,
                foreignUnavailable: false, available: false
            ),
            EvidenceRow(
                evidence: .installedForForeignPair, offers: true, offersForeign: true,
                knownUnavailable: false, landsForPair: false, foreignIdentityAbsent: false,
                foreignUnavailable: false, available: false
            ),
            EvidenceRow(
                evidence: .notInstalledForForeignPair, offers: true, offersForeign: false,
                knownUnavailable: false, landsForPair: false, foreignIdentityAbsent: false,
                foreignUnavailable: true, available: false
            )
        ]
    )
    func offerIdentityAndAvailabilityFollowEvidence(row: EvidenceRow) throws {
        try TestEnvironment.requireMacOS26_4("tier availability tables require macOS 26.4")
        let sut = makeSUT()
        seed(row.evidence, on: sut)

        #expect(sut.offersHighFidelity(for: pair) == row.offers)
        #expect(sut.offersHighFidelity(for: foreignPair) == row.offersForeign)
        #expect(sut.knownUnavailable(for: pair) == row.knownUnavailable)
        #expect(sut.probeLanded(for: pair) == row.landsForPair)
        #expect(sut.identityKnown(for: pair) == row.landsForPair)
        #expect(!sut.identityKnown(for: foreignPair) == row.foreignIdentityAbsent)
        #expect(sut.knownUnavailable(for: foreignPair) == row.foreignUnavailable)
        #expect(sut.available(for: pair) == row.available)
    }

    // MARK: - Resolution

    @Test(
        "non-Apple tiers pass through unchanged",
        arguments: [
            RetranslateEngine.session, .appleFast, .google, .deepl, .openrouter,
            .openai, .anthropic, .moonshot, .zai, .deepseek, .xai, .opencodeGo, .opencodeConsole
        ]
    )
    func nonAppleTiersPassThrough(tier: RetranslateEngine) {
        let sut = makeSUT()

        sut.land(installed: false, targetCode: pair)

        #expect(sut.effectiveTier(tier, targetCode: pair) == tier)
    }

    @Test(
        "non-Apple kinds pass through unchanged",
        arguments: [
            TranslationEngineKind.appleFast, .google, .deepl, .openrouter,
            .openai, .anthropic, .moonshot, .zai, .deepseek, .xai, .opencodeGo, .opencodeConsole
        ]
    )
    func nonAppleKindsPassThrough(kind: TranslationEngineKind) {
        let sut = makeSUT()

        sut.land(installed: false, targetCode: pair)

        #expect(sut.effectiveKind(kind, targetCode: pair) == kind)
    }

    @Test("a high-fidelity pick passes through or degrades with the landed evidence", arguments: [
        (Evidence.unlanded, RetranslateEngine.appleHighFidelity, TranslationEngineKind.appleHighFidelity),
        (Evidence.installedForPair, RetranslateEngine.appleHighFidelity, TranslationEngineKind.appleHighFidelity),
        (Evidence.notInstalledForPair, RetranslateEngine.appleFast, TranslationEngineKind.appleFast),
        (Evidence.notInstalledForForeignPair, RetranslateEngine.appleHighFidelity, TranslationEngineKind.appleHighFidelity)
    ])
    func highFidelityResolutionFollowsEvidence(
        evidence: Evidence, expectedTier: RetranslateEngine, expectedKind: TranslationEngineKind
    ) throws {
        try TestEnvironment.requireMacOS26_4("strategy selection requires macOS 26.4")
        let sut = makeSUT()
        seed(evidence, on: sut)

        #expect(sut.effectiveTier(.appleHighFidelity, targetCode: pair) == expectedTier)
        #expect(sut.effectiveKind(.appleHighFidelity, targetCode: pair) == expectedKind)
    }

    @Test("tier and kind degrade in agreement across evidence states", arguments: Evidence.allCases)
    func tierAndKindAgree(evidence: Evidence) {
        let sut = makeSUT()

        seed(evidence, on: sut)

        let tier = sut.effectiveTier(.appleHighFidelity, targetCode: pair)
        let kind = sut.effectiveKind(.appleHighFidelity, targetCode: pair)

        #expect((kind == .appleFast) == (tier == .appleFast))
    }

    // MARK: - Probe lifecycle

    @Test("beginProbe lands the probe's answer for its pair")
    func beginProbeLandsAnswer() async {
        let sut = makeSUT(installed: true)

        sut.beginProbe(for: pair)

        #expect(await pollUntil { sut.probeLanded(for: pair) }, "the probe lands")
        #expect(sut.probe.installed, "the landing records the answer")
        #expect(sut.probe.targetCode == pair, "the landing records its pair")
    }

    @Test("beginProbe clears evidence synchronously and drops a superseded landing")
    func supersededLandingIsDropped() async {
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        let probeCalls = Mutex(0)
        let sut = AppleTierAvailability(check: { _ in
            let call = probeCalls.withLock { calls in
                calls += 1
                return calls
            }
            guard call == 1 else { return true }
            var iterator = gateStream.makeAsyncIterator()
            _ = await iterator.next()
            return false
        })

        sut.land(installed: true, targetCode: pair)
        sut.beginProbe(for: pair)

        #expect(!sut.probe.installed, "beginProbe clears the evidence synchronously")
        #expect(sut.probe.targetCode == nil)
        #expect(
            await pollUntil { probeCalls.withLock { calls in calls >= 1 } },
            "the first probe is airborne"
        )

        sut.beginProbe(for: pair)
        #expect(await pollUntil { sut.probe == (true, pair) }, "the fresh probe lands")

        gate.yield(())
        let staleOverwrote = await pollUntil(timeout: 0.5) {
            sut.probe == (false, pair)
        }
        #expect(!staleOverwrote, "the superseded landing is dropped")
    }

    @Test("a superseded airborne probe never lands after a session boundary")
    func sessionBoundaryDropsAirborneProbe() async {
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        let sut = AppleTierAvailability(check: { _ in
            var iterator = gateStream.makeAsyncIterator()
            _ = await iterator.next()
            return true
        })

        sut.beginProbe(for: pair)
        sut.supersedeInFlightProbe()
        gate.yield(())
        let staleLanded = await pollUntil(timeout: 0.5) {
            sut.probe.installed
        }

        #expect(!staleLanded, "the session boundary drops the airborne landing")
        #expect(sut.probe.targetCode == nil)
    }

    // MARK: - Strategy application

    @Test(
        "the preferred strategy follows the requested fidelity on macOS 26.4+",
        arguments: [true, false]
    )
    func appliesRequestedStrategy(highFidelity: Bool) throws {
        guard #available(macOS 26.4, *) else { try Test.cancel("preferredStrategy requires macOS 26.4") }
        let sut = makeSUT()
        var config = TranslationSession.Configuration(
            source: Locale.Language(identifier: "ja"),
            target: Locale.Language(identifier: pair)
        )

        sut.applyPreferredStrategy(to: &config, highFidelity: highFidelity)

        #expect(config.preferredStrategy == (highFidelity ? .highFidelity : .lowLatency))
    }

    @Test("the configuration follows the OS strategy gate")
    func configurationFollowsOSGate() {
        let sut = makeSUT()
        var config = TranslationSession.Configuration(
            source: Locale.Language(identifier: "ja"),
            target: Locale.Language(identifier: pair)
        )
        let original = config

        sut.applyPreferredStrategy(to: &config, highFidelity: true)

        if #available(macOS 26.4, *) {
            #expect(config.preferredStrategy == .highFidelity)
        } else {
            #expect(config == original)
        }
    }
}

/// Drives the awaited probe-landing member: immediate landed evidence,
/// landing/timeout/cancellation outcomes, pair scoping, and the
/// lane-generation cancel.
@MainActor
@Suite("Apple tier availability waits", Tier2Trait())
struct AppleTierAvailabilityWaitTests {

    private let pair = "fr"
    private let foreignPair = "de"

    private func makeSUT() -> AppleTierAvailability {
        AppleTierAvailability(check: { _ in false })
    }

    // MARK: - Awaited probe landing

    @Test("landed evidence answers a wait immediately")
    func landedEvidenceAnswersWait() async {
        let sut = makeSUT()
        sut.land(installed: true, targetCode: pair)

        switch await sut.awaitProbeLanding(for: pair, timeout: .seconds(1), laneOwned: true) {
        case .landed:
            break
        case .timedOut, .cancelled:
            Issue.record("landed evidence must not wait")
        }
    }

    @Test("a landing resolves the parked wait")
    func landingResolvesWait() async {
        let sut = makeSUT()
        let waitEntered = Mutex(false)
        let wait = Task {
            // The flag flips in the same main-actor segment that registers
            // the wait, so polling it proves the wait has parked.
            waitEntered.withLock { entered in entered = true }
            return await sut.awaitProbeLanding(for: pair, timeout: .seconds(5), laneOwned: true)
        }
        #expect(
            await pollUntil { waitEntered.withLock { entered in entered } },
            "the wait has parked"
        )

        sut.land(installed: true, targetCode: pair)

        switch await wait.value {
        case .landed:
            break
        case .timedOut, .cancelled:
            Issue.record("the landing must resolve the wait")
        }
    }

    @Test("a foreign pair's landing does not resolve the wait")
    func foreignLandingDoesNotResolveWait() async {
        let sut = makeSUT()
        sut.beginProbe(for: foreignPair)
        let waitEntered = Mutex(false)
        let wait = Task {
            waitEntered.withLock { entered in entered = true }
            return await sut.awaitProbeLanding(for: pair, timeout: .milliseconds(100), laneOwned: true)
        }
        #expect(
            await pollUntil { waitEntered.withLock { entered in entered } },
            "the wait has parked"
        )

        sut.land(installed: true, targetCode: foreignPair)

        switch await wait.value {
        case .timedOut:
            break
        case .landed, .cancelled:
            Issue.record("only the requested pair's landing may answer")
        }
    }

    @Test("an unlanded probe times the wait out")
    func unlandedProbeTimesOut() async {
        let sut = makeSUT()

        switch await sut.awaitProbeLanding(for: pair, timeout: .milliseconds(50), laneOwned: true) {
        case .timedOut:
            break
        case .landed, .cancelled:
            Issue.record("an unlanded pair must time out")
        }
    }

    @Test("cancelling the waiting task reports cancellation")
    func cancelledWaitReportsCancellation() async {
        let sut = makeSUT()
        let waitEntered = Mutex(false)
        let wait = Task {
            waitEntered.withLock { entered in entered = true }
            return await sut.awaitProbeLanding(for: pair, timeout: .seconds(10), laneOwned: true)
        }
        #expect(
            await pollUntil { waitEntered.withLock { entered in entered } },
            "the wait has parked"
        )

        wait.cancel()

        switch await wait.value {
        case .cancelled:
            break
        case .landed, .timedOut:
            Issue.record("task cancellation must win over the timeout")
        }
    }

    @Test("an already-cancelled task reports cancellation without registering")
    func cancelledTaskReportsCancellation() async {
        let sut = makeSUT()

        let result = await Task {
            withUnsafeCurrentTask { current in current?.cancel() }
            return await sut.awaitProbeLanding(for: pair, timeout: .seconds(10), laneOwned: true)
        }.value

        switch result {
        case .cancelled:
            break
        case .landed, .timedOut:
            Issue.record("a cancelled task must not wait for a landing")
        }
    }

    @Test("a lane-generation cancel abandons a parked probe wait")
    func laneCancelAbandonsProbeWait() async {
        let sut = makeSUT()
        let waitEntered = Mutex(false)
        let wait = Task {
            waitEntered.withLock { entered in entered = true }
            return await sut.awaitProbeLanding(for: pair, timeout: .seconds(5), laneOwned: true)
        }
        #expect(
            await pollUntil { waitEntered.withLock { entered in entered } },
            "the wait has parked"
        )

        sut.cancelLaneWaiters()

        switch await wait.value {
        case .cancelled:
            break
        case .landed, .timedOut:
            Issue.record("the probe wait must be abandoned")
        }
    }
}
