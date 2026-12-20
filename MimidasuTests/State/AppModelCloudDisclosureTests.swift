import Foundation
@testable import Mimidasu
import Testing

/// Tests the cloud disclosure gate on external provider activation: a
/// key-verified probe that switches to a cloud provider holds the selection
/// in `providerAwaitingDisclosure` until the user confirms (which completes the
/// selection) or declines (which keeps the current provider and re-arms the
/// gate). The gate is per-switch, not a persisted one-time acknowledgment:
/// switching to an external provider raises it every time.
@MainActor
@Suite("AppModel cloud disclosure gate", Tier2Trait())
struct AppModelCloudDisclosureTests {

    // MARK: - Fixtures

    /// Transport that answers 200 with a body the probed provider can parse:
    /// a Google v2 translate envelope for Google, a chat-completions reply for
    /// the LLM providers.
    private func successfulProbeTransport() -> HTTPTranslationTransport {
        HTTPTranslationTransport(timeout: 5) { request in
            let body = if request.url?.host?.contains("googleapis") == true {
                Data(#"{"data":{"translations":[{"translatedText":"Hello"}]}}"#.utf8)
            } else {
                Data(#"{"choices":[{"message":{"content":"Hello"}}]}"#.utf8)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (body, response)
        }
    }

    // MARK: - Disclosure gate

    /// The first activation of a cloud provider is held: the probe verifies
    /// (`.success` recorded, `true` returned) but the selection stays put
    /// until the disclosure is confirmed, which completes the held selection.
    @Test("the first external activation is held behind the cloud disclosure")
    func firstExternalProbeHoldsForDisclosure() async {
        let settings = configuredSettings(.apple, suite: "test.AppModelCloudDisclosure")
        try? settings.saveKey("test-key-1234", for: .openrouter)
        let model = makeIdleModel(
            suite: "test.AppModelCloudDisclosure",
            translationSettings: settings,
            translationTransport: successfulProbeTransport()
        )

        let verified = await model.translationSession.verifyAndSelect(.openrouter)

        #expect(verified.didVerify)
        #expect(settings.testResult(for: .openrouter) == .success)
        #expect(settings.selectedProvider == .apple, "the selection is held")
        #expect(model.translationSession.providerAwaitingDisclosure == .providerSwitch(.openrouter))
        #expect(model.translationSession.runtime.externalProvider == nil, "activation waits for the selection")

        model.translationSession.confirmDisclosure(.providerSwitch(.openrouter))

        #expect(model.translationSession.providerAwaitingDisclosure == nil)
        #expect(settings.selectedProvider == .openrouter)

        await stopTranslation(model)
    }

    /// Confirming applies the sheet the user read, not whatever occupies the
    /// slot at button-time: a slot clobbered between presentation and the
    /// click holds a newer intent whose own sheet will present, and applying
    /// it from the stale sheet's confirm would be a consent mismatch.
    @Test("confirming a stale disclosure does not apply a newer intent")
    func confirmingStaleDisclosureDoesNotApplyNewerIntent() async {
        let settings = configuredSettings(.apple, suite: "test.AppModelCloudDisclosure")
        try? settings.saveKey("test-key-1234", for: .openrouter)
        try? settings.saveKey("test-key-1234", for: .deepl)
        let model = makeIdleModel(
            suite: "test.AppModelCloudDisclosure",
            translationSettings: settings,
            translationTransport: successfulProbeTransport()
        )
        // The launch check resolves nil (stubbed) and would otherwise land
        // mid-test, flipping the freshly stopped `.idle` to `.needsModel`.
        await model.initialModelCheck?.value

        _ = await model.translationSession.verifyAndSelect(.openrouter)
        #expect(model.translationSession.providerAwaitingDisclosure == .providerSwitch(.openrouter))

        // A re-translate selection lands while the provider sheet is up.
        model.translationSession.providerAwaitingDisclosure = .retranslateEngine(.deepl)
        model.translationSession.confirmDisclosure(.providerSwitch(.openrouter))

        #expect(settings.selectedProvider == .apple, "the read sheet's switch is not applied")
        #expect(
            model.translationSession.providerAwaitingDisclosure == .retranslateEngine(.deepl),
            "the newer intent stays staged for its own sheet"
        )
        #expect(
            model.translationSettings.retranslateEngine != .deepl,
            "the newer intent is not applied either — it waits for its own confirm"
        )

        await stopTranslation(model)
    }

    /// A verified provider probe that lands while another intent is already
    /// held does not clobber it: the raise would swap the presented sheet's
    /// content mid-flight, so the switch is simply not offered — the key
    /// still records its success, the held intent stays staged for its own
    /// sheet, and the user re-clicks once it resolves.
    @Test("a verified provider switch does not clobber a held intent")
    func verifiedProbeDoesNotClobberHeldIntent() async {
        let settings = configuredSettings(.apple, suite: "test.AppModelCloudDisclosure")
        try? settings.saveKey("test-key-1234", for: .openrouter)
        let model = makeIdleModel(
            suite: "test.AppModelCloudDisclosure",
            translationSettings: settings,
            translationTransport: successfulProbeTransport()
        )
        // A re-translate selection holds the slot, the way
        // `selectRetranslateEngine` stages it behind the disclosure.
        model.translationSession.providerAwaitingDisclosure = .retranslateEngine(.deepl)

        let verified = await model.translationSession.verifyAndSelect(.openrouter)

        #expect(verified.didVerify)
        #expect(settings.testResult(for: .openrouter) == .success)
        #expect(
            model.translationSession.providerAwaitingDisclosure == .retranslateEngine(.deepl),
            "the held re-translate intent stays staged — the probe does not clobber it"
        )
        #expect(settings.selectedProvider == .apple, "the switch is not applied either")

        await stopTranslation(model)
    }

    /// Declining leaves the selection untouched; the next switch to that
    /// provider raises the disclosure again.
    @Test("declining the disclosure keeps the current provider and re-arms the gate")
    func decliningDisclosureKeepsSelection() async {
        let settings = configuredSettings(.apple, suite: "test.AppModelCloudDisclosure")
        try? settings.saveKey("test-key-1234", for: .openrouter)
        let model = makeIdleModel(
            suite: "test.AppModelCloudDisclosure",
            translationSettings: settings,
            translationTransport: successfulProbeTransport()
        )

        _ = await model.translationSession.verifyAndSelect(.openrouter)
        model.translationSession.declineDisclosure()

        #expect(model.translationSession.providerAwaitingDisclosure == nil)
        #expect(settings.selectedProvider == .apple)

        let verified = await model.translationSession.verifyAndSelect(.openrouter)

        #expect(verified.didVerify)
        #expect(model.translationSession.providerAwaitingDisclosure == .providerSwitch(.openrouter), "the disclosure re-arms")
        #expect(settings.selectedProvider == .apple)

        await stopTranslation(model)
    }

    /// The gate is per-switch, not a persisted one-time acknowledgment:
    /// switching from one external provider to another raises it again.
    @Test("switching between external providers raises the disclosure every time")
    func switchingExternalProvidersRepeatsDisclosure() async {
        let settings = configuredSettings(.apple, suite: "test.AppModelCloudDisclosure")
        try? settings.saveKey("test-key-1234", for: .openrouter)
        try? settings.saveKey("test-key-1234", for: .google)
        let model = makeIdleModel(
            suite: "test.AppModelCloudDisclosure",
            translationSettings: settings,
            translationTransport: successfulProbeTransport()
        )

        _ = await model.translationSession.verifyAndSelect(.openrouter)
        model.translationSession.confirmDisclosure(.providerSwitch(.openrouter))
        #expect(settings.selectedProvider == .openrouter)

        _ = await model.translationSession.verifyAndSelect(.google)

        #expect(model.translationSession.providerAwaitingDisclosure == .providerSwitch(.google), "the switch re-raises the disclosure")
        #expect(settings.selectedProvider == .openrouter, "the selection waits for confirmation")

        await stopTranslation(model)
    }

    @Test("archive disclosure ids include the run identity")
    func archiveDisclosureID() {
        let disclosure = PendingCloudDisclosure.archiveTranslation(
            .openai, lang: "en", session: 7, presenter: .archiveWindow
        )

        #expect(disclosure.id == "archive.openai.en.7.archiveWindow")
    }

    // MARK: - Archive picker

    /// The archive picker shares the one disclosure slot: a held intent is
    /// never clobbered (the raise would swap the presented sheet's content
    /// mid-flight), and with a free slot the external pick stages the run's
    /// own intent while the Apple Intelligence pick starts its run directly.
    @Test("the archive picker respects a held intent and stages its own")
    func archivePickerRespectsHeldIntent() async {
        let sut = await makeSUT()

        sut.model.translationSession.providerAwaitingDisclosure = .retranslateEngine(.deepl)
        sut.model.requestArchiveTranslation(engine: .google, lang: "fr")

        #expect(
            sut.model.translationSession.providerAwaitingDisclosure == .retranslateEngine(.deepl),
            "the held intent is untouched — the raise would swap the presented sheet"
        )
        #expect(!sut.model.archiveTranslationRunning, "the blocked pick starts nothing")

        sut.model.translationSession.providerAwaitingDisclosure = nil
        sut.model.requestArchiveTranslation(engine: .google, lang: "fr")

        #expect(
            sut.model.translationSession.providerAwaitingDisclosure
                == .archiveTranslation(.google, lang: "fr", session: sut.id, presenter: .mainWindow),
            "the external pick stages its own disclosure intent"
        )
        #expect(!sut.model.archiveTranslationRunning)

        // With the slot free, the Apple Intelligence pick needs no sheet and starts.
        sut.model.translationSession.providerAwaitingDisclosure = nil
        sut.model.retranslate.laneArmTimeout = .milliseconds(40)
        sut.model.requestArchiveTranslation(engine: .appleHighFidelity, lang: "fr")

        #expect(
            sut.model.archiveTranslationJob.activity != .idle,
            "the Apple Intelligence pick starts its run without a sheet"
        )
        #expect(sut.model.translationSession.providerAwaitingDisclosure == nil)
        #expect(
            await pollUntil(timeout: resultTimeout) { !sut.model.archiveTranslationRunning },
            "the sheet-less Apple start winds down"
        )
    }

    @Test("the disclosure count reads the open archive or the listed summary by presenter")
    func disclosureSentenceCountByPresenter() async {
        let sut = await makeSUT()
        sut.model.archiveProjection.reload()

        #expect(
            sut.model.cloudDisclosureSentenceCount(
                .archiveTranslation(.google, lang: "fr", session: sut.id, presenter: .mainWindow)
            ) == 3,
            "the main-window count reads the opened archive's missing sentences"
        )
        #expect(
            sut.model.cloudDisclosureSentenceCount(
                .archiveTranslation(.google, lang: "fr", session: sut.id, presenter: .archiveWindow)
            ) == 3,
            "the archive-window count reads the listed summary's missing sentences"
        )
        #expect(
            sut.model.cloudDisclosureSentenceCount(
                .archiveTranslation(.google, lang: "fr", session: 999_999, presenter: .archiveWindow)
            ) == nil,
            "an unlisted session has no count to show"
        )
        #expect(
            sut.model.cloudDisclosureSentenceCount(.providerSwitch(.google)) == nil
                && sut.model.cloudDisclosureSentenceCount(.retranslateEngine(.google)) == nil,
            "the settings intents carry no count"
        )
    }
}
