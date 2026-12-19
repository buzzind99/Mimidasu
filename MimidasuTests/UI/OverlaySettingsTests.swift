import Foundation
@testable import Mimidasu
import Testing

/// Tests `OverlaySettings` with an isolated `UserDefaults` suite, so
/// parallel tests never share persisted state.
@MainActor
@Suite("OverlaySettings", Tier2Trait())
struct OverlaySettingsTests {

    // MARK: - Helpers

    private func makeSUT(
        defaults: UserDefaults? = nil
    ) -> (settings: OverlaySettings, defaults: UserDefaults) {
        let suiteName = "test.OverlaySettings.\(UUID().uuidString)"
        let defaults = defaults ?? UserDefaults(suiteName: suiteName)!
        return (OverlaySettings(defaults: defaults), defaults)
    }

    private func seededDefaults() -> UserDefaults {
        let suiteName = "test.OverlaySettings.\(UUID().uuidString)"
        return UserDefaults(suiteName: suiteName)!
    }

    // MARK: - Defaults

    @Test("fresh settings carry the default sizes, anchors, offsets, and opacities")
    func freshDefaults() {
        let (settings, _) = makeSUT()

        #expect(settings.hudWidth == 800.0)
        #expect(settings.hudAnchor == .bottom)
        #expect(settings.hudOffsetX == 0.0)
        #expect(settings.hudOffsetY == 90.0)
        #expect(!settings.hudLockedByDefault)
        #expect(settings.translationWidth == 360.0)
        #expect(settings.translationHeight == 480.0)
        #expect(settings.translationAnchor == .bottomTrailing)
        #expect(settings.translationOffsetX == -24.0)
        #expect(settings.translationOffsetY == 90.0)
        #expect(!settings.translationLockedByDefault)
        #expect(!settings.translationOpenByDefault)
        #expect(settings.panelOpacity == 1.0)
        #expect(settings.backgroundOpacity == 0.62)
    }

    @Test(
        "anchor accessibility names read as picker labels",
        arguments: [
            (OverlayAnchor.topLeading, "Top Leading"),
            (OverlayAnchor.top, "Top"),
            (OverlayAnchor.topTrailing, "Top Trailing"),
            (OverlayAnchor.leading, "Leading"),
            (OverlayAnchor.center, "Center"),
            (OverlayAnchor.trailing, "Trailing"),
            (OverlayAnchor.bottomLeading, "Bottom Leading"),
            (OverlayAnchor.bottom, "Bottom"),
            (OverlayAnchor.bottomTrailing, "Bottom Trailing"),
        ]
    )
    func anchorAccessibilityName(anchor: OverlayAnchor, expected: String) {
        let name = anchor.accessibilityName

        #expect(name == expected)
    }

    // MARK: - Persistence

    @Test("every property persists across instances on the same suite")
    func everyPropertyPersists() {
        let (first, defaults) = makeSUT()
        first.hudWidth = 900.0
        first.hudAnchor = .topLeading
        first.hudOffsetX = 12.0
        first.hudOffsetY = -40.0
        first.hudLockedByDefault = true
        first.translationWidth = 400.0
        first.translationHeight = 500.0
        first.translationAnchor = .leading
        first.translationOffsetX = 33.0
        first.translationOffsetY = 44.0
        first.translationLockedByDefault = true
        first.translationOpenByDefault = true
        first.panelOpacity = 0.8
        first.backgroundOpacity = 0.5

        let (second, _) = makeSUT(defaults: defaults)

        #expect(second.hudWidth == 900.0)
        #expect(second.hudAnchor == .topLeading)
        #expect(second.hudOffsetX == 12.0)
        #expect(second.hudOffsetY == -40.0)
        #expect(second.hudLockedByDefault)
        #expect(second.translationWidth == 400.0)
        #expect(second.translationHeight == 500.0)
        #expect(second.translationAnchor == .leading)
        #expect(second.translationOffsetX == 33.0)
        #expect(second.translationOffsetY == 44.0)
        #expect(second.translationLockedByDefault)
        #expect(second.translationOpenByDefault)
        #expect(second.panelOpacity == 0.8)
        #expect(second.backgroundOpacity == 0.5)
    }

    // MARK: - Clamping on set

    @Test(
        "hud width clamps to its range on set, non-finite to its default",
        arguments: [(100.0, 360.0), (9999.0, 1600.0), (Double.nan, 800.0), (Double.infinity, 800.0)]
    )
    func hudWidthClampsOnSet(input: Double, expected: Double) {
        let (settings, _) = makeSUT()

        settings.hudWidth = input

        #expect(settings.hudWidth == expected)
    }

    @Test(
        "translation width clamps to its range on set",
        arguments: [(100.0, 280.0), (9999.0, 1200.0)]
    )
    func translationWidthClampsOnSet(input: Double, expected: Double) {
        let (settings, _) = makeSUT()

        settings.translationWidth = input

        #expect(settings.translationWidth == expected)
    }

    @Test(
        "translation height clamps to its range on set",
        arguments: [(100.0, 200.0), (9999.0, 1200.0)]
    )
    func translationHeightClampsOnSet(input: Double, expected: Double) {
        let (settings, _) = makeSUT()

        settings.translationHeight = input

        #expect(settings.translationHeight == expected)
    }

    @Test(
        "panel opacity clamps to its range on set",
        arguments: [(0.1, 0.30), (1.5, 1.00)]
    )
    func panelOpacityClampsOnSet(input: Double, expected: Double) {
        let (settings, _) = makeSUT()

        settings.panelOpacity = input

        #expect(settings.panelOpacity == expected)
    }

    @Test(
        "background opacity clamps to its range on set",
        arguments: [(0.0, 0.10), (2.0, 1.00)]
    )
    func backgroundOpacityClampsOnSet(input: Double, expected: Double) {
        let (settings, _) = makeSUT()

        settings.backgroundOpacity = input

        #expect(settings.backgroundOpacity == expected)
    }

    @Test("non-finite offset sets fall back to the default offset")
    func nonFiniteOffsetSetsFallBackToDefault() {
        let (settings, _) = makeSUT()

        settings.hudOffsetX = .nan
        settings.hudOffsetY = .infinity
        settings.translationOffsetX = -.infinity
        settings.translationOffsetY = .nan

        #expect(settings.hudOffsetX == 0.0)
        #expect(settings.hudOffsetY == 90.0)
        #expect(settings.translationOffsetX == -24.0)
        #expect(settings.translationOffsetY == 90.0)
    }

    // MARK: - Loading persisted values

    @Test("out-of-range persisted sizes and opacities clamp on load")
    func outOfRangePersistedValuesClampOnLoad() {
        let defaults = seededDefaults()
        defaults.set(9999.0, forKey: "overlay.hudWidth")
        defaults.set(10.0, forKey: "overlay.translationWidth")
        defaults.set(99999.0, forKey: "overlay.translationHeight")
        defaults.set(0.0, forKey: "overlay.panelOpacity")
        defaults.set(5.0, forKey: "overlay.backgroundOpacity")

        let (settings, _) = makeSUT(defaults: defaults)

        #expect(settings.hudWidth == 1600.0)
        #expect(settings.translationWidth == 280.0)
        #expect(settings.translationHeight == 1200.0)
        #expect(settings.panelOpacity == 0.30)
        #expect(settings.backgroundOpacity == 1.00)
    }

    @Test("a persisted zero hud width clamps on load instead of reading as the default")
    func persistedZeroHudWidthClampsOnLoad() {
        let defaults = seededDefaults()
        defaults.set(0.0, forKey: "overlay.hudWidth")

        let (settings, _) = makeSUT(defaults: defaults)

        #expect(settings.hudWidth == 360.0)
    }

    @Test(
        "an unknown persisted anchor raw value falls back per panel",
        arguments: [
            ("corrupt", "top", OverlayAnchor.bottom, OverlayAnchor.top),
            ("leading", "corrupt", OverlayAnchor.leading, OverlayAnchor.bottomTrailing),
        ]
    )
    func unknownAnchorFallsBackPerPanel(
        hudRaw: String,
        translationRaw: String,
        expectedHUD: OverlayAnchor,
        expectedTranslation: OverlayAnchor
    ) {
        let defaults = seededDefaults()
        defaults.set(hudRaw, forKey: "overlay.hudAnchor")
        defaults.set(translationRaw, forKey: "overlay.translationAnchor")

        let (settings, _) = makeSUT(defaults: defaults)

        #expect(settings.hudAnchor == expectedHUD)
        #expect(settings.translationAnchor == expectedTranslation)
    }

    @Test("non-finite persisted values fall back to their defaults on load")
    func nonFinitePersistedValuesFallBackOnLoad() {
        let defaults = seededDefaults()
        defaults.set(Double.nan, forKey: "overlay.hudWidth")
        defaults.set(Double.infinity, forKey: "overlay.hudOffsetX")
        defaults.set(-Double.infinity, forKey: "overlay.translationOffsetY")

        let (settings, _) = makeSUT(defaults: defaults)

        #expect(settings.hudWidth == 800.0)
        #expect(settings.hudOffsetX == 0.0)
        #expect(settings.translationOffsetY == 90.0)
    }

    // MARK: - Display-capped ranges

    @Test(
        "a display dimension above the range plus the margin leaves the range unchanged",
        arguments: [2000.0, 5000.0]
    )
    func cappedRangeUnchangedAboveRange(displayDimension: Double) {
        let capped = OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: displayDimension
        )

        #expect(capped == OverlaySettings.hudWidthRange)
    }

    @Test("a smaller display dimension caps the upper bound at the dimension less the margin")
    func cappedRangeCapsUpperAtDisplayDimensionLessMargin() {
        let capped = OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: 1000
        )

        #expect(OverlaySettings.displaySizeMargin == 48)
        #expect(capped.lowerBound == 360)
        #expect(capped.upperBound == 952)
    }

    @Test(
        "a non-finite display dimension leaves the range unchanged",
        arguments: [Double.nan, Double.infinity, -Double.infinity]
    )
    func cappedRangeUnchangedForNonFiniteDimension(displayDimension: Double) {
        let capped = OverlaySettings.cappedRange(
            OverlaySettings.translationWidthRange, displayDimension: displayDimension
        )

        #expect(capped == OverlaySettings.translationWidthRange)
    }

    @Test("a tiny display dimension floors the upper bound at the lower bound")
    func cappedRangeFloorsUpperAtLowerBoundForTinyDisplay() {
        let capped = OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: 100
        )

        #expect(capped.lowerBound == 360)
        #expect(capped.upperBound == 360)
    }

    @Test("a display dimension exactly at the floor boundary caps to a single value")
    func cappedRangeAtExactFloorBoundary() {
        let capped = OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: 408
        )

        #expect(capped.lowerBound == 360)
        #expect(capped.upperBound == 360)
    }

    // MARK: - Reset

    @Test("reset restores every default after mutating all properties")
    func resetRestoresEveryDefault() {
        let (settings, _) = makeSUT()
        settings.hudWidth = 900.0
        settings.hudAnchor = .topLeading
        settings.hudOffsetX = 12.0
        settings.hudOffsetY = -40.0
        settings.hudLockedByDefault = true
        settings.translationWidth = 400.0
        settings.translationHeight = 500.0
        settings.translationAnchor = .leading
        settings.translationOffsetX = 33.0
        settings.translationOffsetY = 44.0
        settings.translationLockedByDefault = true
        settings.translationOpenByDefault = true
        settings.panelOpacity = 0.8
        settings.backgroundOpacity = 0.5

        settings.reset()

        #expect(settings.hudWidth == 800.0)
        #expect(settings.hudAnchor == .bottom)
        #expect(settings.hudOffsetX == 0.0)
        #expect(settings.hudOffsetY == 90.0)
        #expect(!settings.hudLockedByDefault)
        #expect(settings.translationWidth == 360.0)
        #expect(settings.translationHeight == 480.0)
        #expect(settings.translationAnchor == .bottomTrailing)
        #expect(settings.translationOffsetX == -24.0)
        #expect(settings.translationOffsetY == 90.0)
        #expect(!settings.translationLockedByDefault)
        #expect(!settings.translationOpenByDefault)
        #expect(settings.panelOpacity == 1.0)
        #expect(settings.backgroundOpacity == 0.62)
    }
}
