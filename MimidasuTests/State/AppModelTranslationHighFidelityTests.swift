import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests the high-fidelity (Apple Intelligence) probe wiring: a positive
/// probe marks the attached Apple engine for the ENGINES card, a negative
/// one leaves the row unchanged, and an external attach re-probes — the
/// pair's availability is a machine fact, so the marker reflects the pair
/// under any live engine. The probe is the injected seam, so outcomes don't
/// depend on the host's Apple Intelligence state.
@MainActor
@Suite("AppModel high-fidelity probe", Tier2Trait())
struct AppModelTranslationHighFidelityTests {

    // MARK: - Fixtures

    // MARK: - Probe wiring

    /// The default probe is the real `LanguageAvailability` check — every
    /// other suite injects a probe, so this one deliberately non-hermetic
    /// construction keeps the production closure wired. Any settled answer
    /// counts; the installed/not-installed split is the OS's to make.
    @Test("the default probe drives the real availability check")
    func defaultProbeDrivesRealCheck() async throws {
        try TestEnvironment.requireMacOS26_4("the high-fidelity probe requires macOS 26.4")
        let model = makeIdleModel(
            suite: "test.AppModelHighFidelity",
            translationSettings: configuredSettings(.apple, suite: "test.AppModelHighFidelity"),
            highFidelityProbe: AppleTierAvailability.check(targetCode:)
        )
        await model.initialModelCheck?.value

        model.translationSession.retry()
        #expect(
            model.translationSession.runtime.engine == .apple,
            "the Apple engine attaches through the default probe"
        )

        await stopTranslation(model)
    }

    /// A negative probe keeps the marker off — the Apple row stays
    /// "Apple (NMT)".
    /// The marker is reset synchronously at activation, so the negative
    /// assertion only pins the wiring once a probe has actually landed: a
    /// call-counting probe answers `true` on the first activation, `false`
    /// on the second, and the test polls for the second call before
    /// asserting.
    @Test("a negative probe leaves the marker off")
    func negativeProbeLeavesMarkerOff() async {
        let probeCalls = Mutex(0)
        let model = makeIdleModel(
            suite: "test.AppModelHighFidelity",
            translationSettings: configuredSettings(.apple, suite: "test.AppModelHighFidelity"),
            highFidelityProbe: { _ in
                probeCalls.withLock { calls in
                    calls += 1
                    return calls == 1
                }
            }
        )

        model.translationSession.retry()
        #expect(await pollUntil { model.translationSession.appleHighFidelity }, "the first (positive) probe marks the engine")

        model.translationSession.retry()
        #expect(
            await pollUntil { probeCalls.withLock { calls in calls >= 2 } },
            "the second (negative) probe fires"
        )
        #expect(!model.translationSession.appleHighFidelity, "the negative probe leaves the marker off")

        await stopTranslation(model)
    }

    /// Switching to an external provider re-probes: the sequence token
    /// drops any probe airborne from the Apple attach, and the fresh probe
    /// lands for the pair no matter which engine is live — so the marker
    /// reflects the machine, not the live engine (an external-live session
    /// with a stale "unknown" would let a persisted Apple Intelligence
    /// re-translate selection stamp fast-model output).
    @Test("an external attach re-probes and the marker reflects the pair")
    func externalAttachReprobesAndMarkerReflectsPair() async {
        let probeCalls = Mutex(0)
        let settings = configuredSettings(.apple, suite: "test.AppModelHighFidelity")
        let model = makeIdleModel(
            suite: "test.AppModelHighFidelity",
            translationSettings: settings,
            translationTransport: constantStatusTransport(401),
            highFidelityProbe: { _ in
                probeCalls.withLock { calls in
                    calls += 1
                    return true
                }
            }
        )

        model.translationSession.retry()
        #expect(await pollUntil { model.translationSession.appleHighFidelity }, "the Apple attach's probe marks the engine")

        model.phase = .running
        try? settings.saveKey("test-key-1234", for: .google)
        settings.select(.google)
        model.translationSession.providerDidChange()
        #expect(model.translationSession.runtime.engine == .external)
        // The attach reset the tuple synchronously (probe re-fires), so a
        // landed marker after the second probe call is the re-probe's
        // landing, not the Apple probe's.
        #expect(
            await pollUntil {
                probeCalls.withLock { calls in calls >= 2 } && model.translationSession.appleHighFidelity
            },
            "the external attach re-probes and lands the pair's availability"
        )

        await stopTranslation(model)
    }

    /// A probe superseded before it landed must not mark the engine: every
    /// activation resets the tuple and bumps the sequence, so the stale
    /// landing is dropped and the fresh probe's answer stands.
    @Test("a superseded probe landing is dropped by the sequence token")
    func supersededProbeLandingIsDropped() async {
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        let probeCalls = Mutex(0)
        let model = makeIdleModel(
            suite: "test.AppModelHighFidelity",
            translationSettings: configuredSettings(.apple, suite: "test.AppModelHighFidelity"),
            highFidelityProbe: { _ in
                let call = probeCalls.withLock { calls in
                    calls += 1
                    return calls
                }
                guard call == 1 else { return true }
                // The first probe parks until the test releases it, so the
                // second activation supersedes it mid-flight.
                var iterator = gateStream.makeAsyncIterator()
                _ = await iterator.next()
                return false
            }
        )

        model.translationSession.retry()
        #expect(
            await pollUntil { probeCalls.withLock { calls in calls >= 1 } },
            "the first probe is airborne"
        )

        model.translationSession.retry()
        let targetCode = model.translationSettings.targetLanguage.code
        #expect(
            await pollUntil { model.translationSession.appleHighFidelityProbe == (true, targetCode) },
            "the fresh probe lands and marks the engine"
        )

        // Release the stale probe: its (negative) landing must be dropped.
        // The negative poll gives the stale landing time to (incorrectly)
        // arrive; `(false, targetCode)` cannot legitimately appear.
        gate.yield(())
        let staleOverwrote = await pollUntil(timeout: 0.5) {
            model.translationSession.appleHighFidelityProbe == (false, targetCode)
        }
        #expect(!staleOverwrote, "the superseded probe's landing must not re-mark the engine")
    }
}
