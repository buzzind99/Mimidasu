import Foundation
@testable import Mimidasu
import Testing

/// Tests `RetranslateCoordinator.activeEngineKind` — the row marker's
/// comparison target.
/// An attached external provider maps through its kind; the Apple branch
/// reads `.appleFast` provisionally until the high-fidelity probe lands, and
/// only for the pair the probe actually measured.
@MainActor
@Suite("AppModel engine kind identity", Tier2Trait())
struct AppModelTranslationEngineKindTests {

    // MARK: - Fixtures

    /// Builds an `AppModel` over the given settings with the model resolve
    /// and the high-fidelity probe stubbed hermetically.
    private func makeModel(
        settings: TranslationSettings,
        transport: HTTPTranslationTransport? = nil
    ) -> AppModel {
        makeIdleModel(
            suite: "test.AppModelEngineKind",
            translationSettings: settings,
            translationTransport: transport
        )
    }

    // MARK: - Kind identity

    @Test("an attached external provider maps to its kind")
    func attachedExternalProviderMapsToKind() async {
        // OpenRouter, whose 401 is permanent — the ladder stops, `stop` winds
        // down. (Google's 401 is a transient `.serverError` and would retry.)
        let model = makeModel(
            settings: configuredSettings(.openrouter, suite: "test.AppModelEngineKind"),
            transport: constantStatusTransport(401)
        )
        // Let the launch check land while detached: a late `resolved` would
        // otherwise flip the freshly stopped `.idle` to `.needsModel`.
        await model.initialModelCheck?.value
        model.phase = .running
        model.translationSession.providerDidChange()
        #expect(model.translationSession.runtime.engine == .external)

        #expect(model.retranslate.activeEngineKind == .openrouter)

        model.stop()
        #expect(
            await pollUntil(timeout: 5) { model.phase == .idle },
            "stop() winds the phase down to idle"
        )
    }

    @Test("an unprobed Apple activation reads fast provisionally")
    func unprobedAppleReadsFastProvisionally() {
        let model = makeModel(settings: configuredSettings(.apple, suite: "test.AppModelEngineKind"))

        #expect(model.retranslate.activeEngineKind == .appleFast)
    }

    @Test(
        "the high-fidelity label follows the probed pair",
        arguments: [
            (probeTarget: "en", expected: TranslationEngineKind.appleHighFidelity),
            (probeTarget: "zh-Hans", expected: .appleFast),
        ]
    )
    func installedProbeForCurrentPairReadsHighFidelity(
        probeTarget: String, expected: TranslationEngineKind
    ) throws {
        // `activeEngineKind` only reports the high-fidelity identity on
        // 26.4+; below it the answer is always the fast model.
        try TestEnvironment.requireMacOS26_4("the high-fidelity identity requires macOS 26.4")
        let model = makeModel(settings: configuredSettings(.apple, suite: "test.AppModelEngineKind"))
        model.translationSession.appleHighFidelityProbe = (true, probeTarget)

        #expect(model.retranslate.activeEngineKind == expected)
    }
}
