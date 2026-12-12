import Foundation
@testable import Mimidasu
import Testing

/// The translation overlay's open-by-default setting, applied at each HUD
/// appearance through the `hudVisible` funnel.
@MainActor
@Suite("AppModel overlay defaults")
struct AppModelOverlayDefaultTests {

    // MARK: - Helpers

    private let suiteName = "test.AppModelOverlayDefaults"

    private func makeSUT(translationOpenByDefault: Bool) -> AppModel {
        let overlaySettings = isolatedOverlaySettings(suite: suiteName)
        overlaySettings.translationOpenByDefault = translationOpenByDefault
        return makeIdleModel(suite: suiteName, overlaySettings: overlaySettings)
    }

    // MARK: - HUD appearance

    @Test("showing the HUD opens the translation overlay when the default is on")
    func showingHUDOpensTranslationOverlayWhenDefaultOn() {
        let model = makeSUT(translationOpenByDefault: true)

        model.hudVisible = true

        #expect(model.translationOverlayVisible, "the HUD appearance applies the open-by-default setting")
    }

    @Test("showing the HUD keeps the translation overlay closed when the default is off")
    func showingHUDKeepsTranslationOverlayClosedWhenDefaultOff() {
        let model = makeSUT(translationOpenByDefault: false)

        model.hudVisible = true

        #expect(!model.translationOverlayVisible, "the HUD appearance applies the closed-by-default setting")
    }

    @Test("toggling overlays from all-closed opens both when the default is on")
    func togglingOverlaysFromClosedOpensBothWhenDefaultOn() {
        let model = makeSUT(translationOpenByDefault: true)

        model.toggleOverlays()

        #expect(
            model.hudVisible && model.translationOverlayVisible,
            "the master switch opens the HUD and the translation overlay follows its default"
        )
    }

    @Test("toggling overlays from any-open closes both and the default does not reopen the translation overlay")
    func togglingOverlaysFromOpenClosesBothAndDefaultDoesNotReopen() {
        let model = makeSUT(translationOpenByDefault: true)
        model.hudVisible = true

        model.toggleOverlays()

        #expect(
            !model.hudVisible && !model.translationOverlayVisible,
            "closing wins over the open-by-default setting"
        )
    }

    // MARK: - In-session toggles

    @Test("hiding the HUD alone leaves a manually opened translation overlay open")
    func hidingHUDAloneLeavesTranslationOverlayOpen() {
        let model = makeSUT(translationOpenByDefault: false)
        model.hudVisible = true
        model.translationOverlayVisible = true

        model.hudVisible = false

        #expect(model.translationOverlayVisible, "hiding the HUD never touches the translation overlay directly")
    }

    @Test("reshowing the HUD reapplies a closed-by-default setting over a manually opened overlay")
    func reshowingHUDReappliesClosedDefault() {
        let model = makeSUT(translationOpenByDefault: false)
        model.hudVisible = true
        model.translationOverlayVisible = true
        model.hudVisible = false

        model.hudVisible = true

        #expect(!model.translationOverlayVisible, "the next HUD appearance applies the default again")
    }

    @Test("reshowing the HUD reapplies an open-by-default setting over a manually closed overlay")
    func reshowingHUDReappliesOpenDefault() {
        let model = makeSUT(translationOpenByDefault: true)
        model.hudVisible = true
        model.translationOverlayVisible = false
        model.hudVisible = false

        model.hudVisible = true

        #expect(model.translationOverlayVisible, "the next HUD appearance applies the default again")
    }
}
