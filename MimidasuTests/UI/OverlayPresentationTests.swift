import Foundation
@testable import Mimidasu
import Testing

/// Tests `OverlayPresentation`: the screen resolvers and opacity
/// conversion as pure rect/double functions, the settings snapshot's
/// nil-store fallbacks, and the show-time plans against the placement
/// math they wrap. No panels, screens, or app model involved.
@MainActor
@Suite("OverlayPresentation", Tier2Trait())
struct OverlayPresentationTests {

    private let mainRect = CGRect(x: 0, y: 0, width: 1920, height: 1040)
    private let panelRect = CGRect(x: 1920, y: 0, width: 1280, height: 800)
    private let firstRect = CGRect(x: 0, y: 1040, width: 1440, height: 900)
    private let capturedRect = CGRect(x: 100, y: 200, width: 1440, height: 900)

    // MARK: - Helpers

    private func makeSnapshot(
        panelOpacity: Double = OverlaySettings.panelOpacityDefault,
        hudLockedByDefault: Bool = OverlaySettings.hudLockedDefault,
        hudWidth: Double = OverlaySettings.hudWidthDefault,
        hudAnchor: OverlayAnchor = OverlaySettings.hudAnchorDefault,
        hudOffsetX: Double = OverlaySettings.hudOffsetXDefault,
        hudOffsetY: Double = OverlaySettings.hudOffsetYDefault,
        translationLockedByDefault: Bool = OverlaySettings.translationLockedDefault,
        translationWidth: Double = OverlaySettings.translationWidthDefault,
        translationHeight: Double = OverlaySettings.translationHeightDefault,
        translationAnchor: OverlayAnchor = OverlaySettings.translationAnchorDefault,
        translationOffsetX: Double = OverlaySettings.translationOffsetXDefault,
        translationOffsetY: Double = OverlaySettings.translationOffsetYDefault
    ) -> OverlaySettingsSnapshot {
        OverlaySettingsSnapshot(
            panelOpacity: panelOpacity,
            hudLockedByDefault: hudLockedByDefault,
            hudWidth: hudWidth,
            hudAnchor: hudAnchor,
            hudOffsetX: hudOffsetX,
            hudOffsetY: hudOffsetY,
            translationLockedByDefault: translationLockedByDefault,
            translationWidth: translationWidth,
            translationHeight: translationHeight,
            translationAnchor: translationAnchor,
            translationOffsetX: translationOffsetX,
            translationOffsetY: translationOffsetY
        )
    }

    // MARK: - Screen resolution

    @Test("the fresh-show resolver prefers main, then panel, then first, then the fallback")
    func resolveVisibleFramePrecedence() {
        #expect(
            OverlayPresentation.resolveVisibleFrame(
                main: mainRect, panelScreen: panelRect, firstScreen: firstRect
            ) == mainRect
        )
        #expect(
            OverlayPresentation.resolveVisibleFrame(
                main: nil, panelScreen: panelRect, firstScreen: firstRect
            ) == panelRect
        )
        #expect(
            OverlayPresentation.resolveVisibleFrame(
                main: nil, panelScreen: nil, firstScreen: firstRect
            ) == firstRect
        )
        #expect(
            OverlayPresentation.resolveVisibleFrame(
                main: nil, panelScreen: nil, firstScreen: nil
            ) == OverlayPresentation.fallbackVisibleFrame
        )
        #expect(
            OverlayPresentation.fallbackVisibleFrame
                == CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
    }

    @Test("the editor show capture prefers the key window, then main, then first, then the fallback")
    func editorShowVisibleFramePrecedence() {
        #expect(
            OverlayPresentation.editorShowVisibleFrame(
                keyWindowScreen: panelRect, main: mainRect, firstScreen: firstRect
            ) == panelRect
        )
        #expect(
            OverlayPresentation.editorShowVisibleFrame(
                keyWindowScreen: nil, main: mainRect, firstScreen: firstRect
            ) == mainRect
        )
        #expect(
            OverlayPresentation.editorShowVisibleFrame(
                keyWindowScreen: nil, main: nil, firstScreen: firstRect
            ) == firstRect
        )
        #expect(
            OverlayPresentation.editorShowVisibleFrame(
                keyWindowScreen: nil, main: nil, firstScreen: nil
            ) == OverlayPresentation.fallbackVisibleFrame
        )
    }

    @Test("the mid-edit resolver keeps the panel's screen and falls back to the capture")
    func editorVisibleFramePreservesPanelScreen() {
        #expect(
            OverlayPresentation.editorVisibleFrame(
                panelScreen: panelRect, captured: capturedRect
            ) == panelRect
        )
        #expect(
            OverlayPresentation.editorVisibleFrame(
                panelScreen: nil, captured: capturedRect
            ) == capturedRect
        )
    }

    // MARK: - Opacity conversion

    @Test(
        "alpha passes the stored opacity through unchanged",
        arguments: [(1.0, 1.0), (0.5, 0.5), (0.25, 0.25)]
    )
    func alphaPassthrough(panelOpacity: Double, expected: CGFloat) {
        #expect(OverlayPresentation.alpha(panelOpacity) == expected)
    }

    // MARK: - Snapshot

    @Test("a nil-store snapshot reads every field's constant default")
    func snapshotFromNilReadsDefaults() {
        let snapshot = OverlaySettingsSnapshot(settings: nil)

        #expect(snapshot == makeSnapshot())
        #expect(snapshot.panelOpacity == OverlaySettings.panelOpacityDefault)
        #expect(snapshot.hudWidth == OverlaySettings.hudWidthDefault)
        #expect(snapshot.translationAnchor == OverlaySettings.translationAnchorDefault)
    }

    @Test("a snapshot from a settings store reflects the stored values")
    func snapshotFromSettingsReflectsValues() {
        let settings = isolatedOverlaySettings(suite: "test.OverlayPresentation")
        settings.panelOpacity = 0.8
        settings.hudLockedByDefault = true
        settings.hudWidth = 900
        settings.hudAnchor = .topLeading
        settings.hudOffsetX = 12
        settings.hudOffsetY = -40
        settings.translationLockedByDefault = true
        settings.translationWidth = 400
        settings.translationHeight = 500
        settings.translationAnchor = .leading
        settings.translationOffsetX = 33
        settings.translationOffsetY = 44

        let snapshot = OverlaySettingsSnapshot(settings: settings)

        #expect(snapshot.panelOpacity == 0.8)
        #expect(snapshot.hudLockedByDefault)
        #expect(snapshot.hudWidth == 900)
        #expect(snapshot.hudAnchor == .topLeading)
        #expect(snapshot.hudOffsetX == 12)
        #expect(snapshot.hudOffsetY == -40)
        #expect(snapshot.translationLockedByDefault)
        #expect(snapshot.translationWidth == 400)
        #expect(snapshot.translationHeight == 500)
        #expect(snapshot.translationAnchor == .leading)
        #expect(snapshot.translationOffsetX == 33)
        #expect(snapshot.translationOffsetY == 44)
    }

    // MARK: - Plans

    @Test("the HUD plan carries the snapshot's alpha, lock, width, anchor, and offset")
    func hudPlanFieldsFromSnapshot() {
        let snapshot = makeSnapshot(
            panelOpacity: 0.5,
            hudLockedByDefault: true,
            hudWidth: 900,
            hudAnchor: .top,
            hudOffsetX: 10,
            hudOffsetY: 20
        )

        let plan = OverlayPresentation.hudPlan(snapshot: snapshot, visibleFrame: mainRect)

        #expect(plan.alpha == 0.5)
        #expect(plan.locked)
        #expect(plan.width == 900)
        #expect(plan.anchor == .top)
        #expect(plan.offset == CGPoint(x: 10, y: 20))
        #expect(plan.visibleFrame == mainRect)
    }

    @Test("the HUD plan's origin places the fitted size through the placement math")
    func hudPlanOriginForFittedSize() {
        let snapshot = OverlaySettingsSnapshot(settings: nil)
        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let fittedSize = CGSize(width: 800, height: 200)
        let plan = OverlayPresentation.hudPlan(snapshot: snapshot, visibleFrame: visibleFrame)

        let expected = OverlayPlacement.frame(
            visibleFrame: visibleFrame,
            size: fittedSize,
            anchor: plan.anchor,
            offset: plan.offset
        ).origin

        #expect(plan.origin(forFittedSize: fittedSize) == expected)
        #expect(plan.origin(forFittedSize: fittedSize) == CGPoint(x: 320, y: 90))
    }

    @Test("the translation plan's frame places its size through the placement math")
    func translationPlanFrame() {
        let snapshot = OverlaySettingsSnapshot(settings: nil)
        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let plan = OverlayPresentation.translationPlan(
            snapshot: snapshot, visibleFrame: visibleFrame
        )

        let expected = OverlayPlacement.frame(
            visibleFrame: visibleFrame,
            size: plan.size,
            anchor: plan.anchor,
            offset: plan.offset
        )

        #expect(plan.frame == expected)
        #expect(plan.frame == CGRect(x: 1056, y: 90, width: 360, height: 480))
        #expect(plan.alpha == 1.0)
        #expect(!plan.locked)
        #expect(plan.size == CGSize(width: 360, height: 480))
    }

    @Test("the HUD plan caps an oversized width at the display bound and passes in-range widths through")
    func hudPlanWidthDisplayCap() {
        let smallFrame = CGRect(x: 0, y: 0, width: 800, height: 600)

        let oversized = OverlayPresentation.hudPlan(
            snapshot: makeSnapshot(
                hudLockedByDefault: true,
                hudWidth: OverlaySettings.hudWidthRange.upperBound
            ),
            visibleFrame: smallFrame
        )
        #expect(oversized.width == 752)

        // The cap is unconditional: an unlocked oversized HUD caps too.
        let oversizedUnlocked = OverlayPresentation.hudPlan(
            snapshot: makeSnapshot(
                hudLockedByDefault: false,
                hudWidth: OverlaySettings.hudWidthRange.upperBound
            ),
            visibleFrame: smallFrame
        )
        #expect(oversizedUnlocked.width == 752)
        #expect(!oversizedUnlocked.locked)

        let inRange = OverlayPresentation.hudPlan(
            snapshot: makeSnapshot(hudWidth: 700),
            visibleFrame: smallFrame
        )
        #expect(inRange.width == 700)

        let tinyFrame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let tinyOversized = OverlayPresentation.hudPlan(
            snapshot: makeSnapshot(
                hudLockedByDefault: true,
                hudWidth: OverlaySettings.hudWidthRange.upperBound
            ),
            visibleFrame: tinyFrame
        )
        #expect(tinyOversized.width == 360)
    }

    @Test("the translation plan caps oversized dimensions at the display bounds and passes in-range sizes through")
    func translationPlanSizeDisplayCap() {
        let smallFrame = CGRect(x: 0, y: 0, width: 800, height: 600)

        let oversized = OverlayPresentation.translationPlan(
            snapshot: makeSnapshot(
                translationLockedByDefault: true,
                translationWidth: OverlaySettings.translationWidthRange.upperBound,
                translationHeight: OverlaySettings.translationHeightRange.upperBound
            ),
            visibleFrame: smallFrame
        )
        #expect(oversized.size == CGSize(width: 752, height: 552))

        // The cap is unconditional: an unlocked oversized panel caps too.
        let oversizedUnlocked = OverlayPresentation.translationPlan(
            snapshot: makeSnapshot(
                translationLockedByDefault: false,
                translationWidth: OverlaySettings.translationWidthRange.upperBound,
                translationHeight: OverlaySettings.translationHeightRange.upperBound
            ),
            visibleFrame: smallFrame
        )
        #expect(oversizedUnlocked.size == CGSize(width: 752, height: 552))
        #expect(!oversizedUnlocked.locked)

        let inRange = OverlayPresentation.translationPlan(
            snapshot: makeSnapshot(translationWidth: 400, translationHeight: 500),
            visibleFrame: smallFrame
        )
        #expect(inRange.size == CGSize(width: 400, height: 500))

        let tinyFrame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let tinyOversized = OverlayPresentation.translationPlan(
            snapshot: makeSnapshot(
                translationLockedByDefault: true,
                translationWidth: OverlaySettings.translationWidthRange.upperBound,
                translationHeight: OverlaySettings.translationHeightRange.upperBound
            ),
            visibleFrame: tinyFrame
        )
        #expect(tinyOversized.size == CGSize(width: 280, height: 200))
    }
}
