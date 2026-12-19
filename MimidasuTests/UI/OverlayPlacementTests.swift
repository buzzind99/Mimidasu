import Foundation
@testable import Mimidasu
import Testing

/// Tests the pure `OverlayPlacement` math against hand-computed frames in
/// AppKit's y-up coordinates. One screen starts at the origin; the other
/// carries a non-zero origin so min-edge laziness cannot pass.
@Suite("OverlayPlacement", Tier2Trait())
struct OverlayPlacementTests {

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let offsetScreen = CGRect(x: 100, y: 200, width: 1440, height: 900)

    // MARK: - Reference points

    @Test(
        "anchor points cover every edge and corner of the visible frame",
        arguments: [
            (OverlayAnchor.topLeading, CGPoint(x: 100, y: 1100)),
            (OverlayAnchor.top, CGPoint(x: 820, y: 1100)),
            (OverlayAnchor.topTrailing, CGPoint(x: 1540, y: 1100)),
            (OverlayAnchor.leading, CGPoint(x: 100, y: 650)),
            (OverlayAnchor.center, CGPoint(x: 820, y: 650)),
            (OverlayAnchor.trailing, CGPoint(x: 1540, y: 650)),
            (OverlayAnchor.bottomLeading, CGPoint(x: 100, y: 200)),
            (OverlayAnchor.bottom, CGPoint(x: 820, y: 200)),
            (OverlayAnchor.bottomTrailing, CGPoint(x: 1540, y: 200))
        ]
    )
    func anchorPointMapping(anchor: OverlayAnchor, expected: CGPoint) {
        let point = OverlayPlacement.anchorPoint(in: offsetScreen, anchor: anchor)

        #expect(point == expected)
    }

    @Test(
        "panel points cover every edge and corner of the panel itself",
        arguments: [
            (OverlayAnchor.topLeading, CGPoint(x: 0, y: 480)),
            (OverlayAnchor.top, CGPoint(x: 180, y: 480)),
            (OverlayAnchor.topTrailing, CGPoint(x: 360, y: 480)),
            (OverlayAnchor.leading, CGPoint(x: 0, y: 240)),
            (OverlayAnchor.center, CGPoint(x: 180, y: 240)),
            (OverlayAnchor.trailing, CGPoint(x: 360, y: 240)),
            (OverlayAnchor.bottomLeading, CGPoint(x: 0, y: 0)),
            (OverlayAnchor.bottom, CGPoint(x: 180, y: 0)),
            (OverlayAnchor.bottomTrailing, CGPoint(x: 360, y: 0)),
        ]
    )
    func panelPointMapping(anchor: OverlayAnchor, expected: CGPoint) {
        let size = CGSize(width: 360, height: 480)

        let point = OverlayPlacement.panelPoint(for: size, anchor: anchor)

        #expect(point == expected)
    }

    // MARK: - Frame placement

    @Test(
        "frames pin the panel reference point to the screen reference plus the offset",
        arguments: [
            (OverlayAnchor.bottom, CGPoint(x: 0, y: 0), CGPoint(x: 540, y: 0)),
            (OverlayAnchor.bottom, CGPoint(x: 10, y: 20), CGPoint(x: 550, y: 20)),
            (OverlayAnchor.bottomTrailing, CGPoint(x: 0, y: 0), CGPoint(x: 1080, y: 0)),
            (OverlayAnchor.bottomTrailing, CGPoint(x: -24, y: 90), CGPoint(x: 1056, y: 90)),
            (OverlayAnchor.topLeading, CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 420)),
            (OverlayAnchor.center, CGPoint(x: 0, y: 0), CGPoint(x: 540, y: 210)),
            (OverlayAnchor.top, CGPoint(x: 0, y: 0), CGPoint(x: 540, y: 420)),
            (OverlayAnchor.leading, CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 210)),
        ]
    )
    func framePinsReferencePoints(anchor: OverlayAnchor, offset: CGPoint, expectedOrigin: CGPoint) {
        let size = CGSize(width: 360, height: 480)

        let placed = OverlayPlacement.frame(
            visibleFrame: screen, size: size, anchor: anchor, offset: offset
        )

        #expect(placed == CGRect(origin: expectedOrigin, size: size))
    }

    @Test(
        "frames respect a non-zero visible-frame origin",
        arguments: [
            (
                OverlayAnchor.bottom, CGPoint(x: 0, y: 90), CGSize(width: 800, height: 200),
                CGPoint(x: 420, y: 290)
            ),
            (
                OverlayAnchor.topLeading, CGPoint(x: 0, y: 0), CGSize(width: 360, height: 480),
                CGPoint(x: 100, y: 620)
            ),
            (
                OverlayAnchor.bottomTrailing, CGPoint(x: -24, y: 90),
                CGSize(width: 360, height: 480), CGPoint(x: 1156, y: 290)
            ),
        ]
    )
    func frameRespectsNonZeroOrigin(
        anchor: OverlayAnchor, offset: CGPoint, size: CGSize, expectedOrigin: CGPoint
    ) {
        let placed = OverlayPlacement.frame(
            visibleFrame: offsetScreen, size: size, anchor: anchor, offset: offset
        )

        #expect(placed == CGRect(origin: expectedOrigin, size: size))
    }

    @Test("the HUD default placement sits bottom-center, raised 90 points")
    func hudDefaultPlacement() {
        let size = CGSize(width: 800, height: 200)

        let placed = OverlayPlacement.frame(
            visibleFrame: screen, size: size, anchor: .bottom, offset: CGPoint(x: 0, y: 90)
        )

        #expect(placed == CGRect(x: 320, y: 90, width: 800, height: 200))
    }

    @Test("the translation default placement sits bottom-trailing, inset 24 and raised 90")
    func translationDefaultPlacement() {
        let size = CGSize(width: 360, height: 480)

        let placed = OverlayPlacement.frame(
            visibleFrame: screen,
            size: size,
            anchor: .bottomTrailing,
            offset: CGPoint(x: -24, y: 90)
        )

        #expect(placed == CGRect(x: 1056, y: 90, width: 360, height: 480))
    }

    // MARK: - Clamping

    @Test(
        "offsets pushing past any edge clamp the frame fully inside",
        arguments: [
            (OverlayAnchor.bottom, CGPoint(x: -1000, y: 0), CGPoint(x: 0, y: 0)),
            (OverlayAnchor.bottom, CGPoint(x: 1000, y: 0), CGPoint(x: 1080, y: 0)),
            (OverlayAnchor.bottom, CGPoint(x: 0, y: -100), CGPoint(x: 540, y: 0)),
            (OverlayAnchor.top, CGPoint(x: 0, y: 100), CGPoint(x: 540, y: 420)),
        ]
    )
    func frameClampsInsideVisibleFrame(
        anchor: OverlayAnchor, offset: CGPoint, expectedOrigin: CGPoint
    ) {
        let size = CGSize(width: 360, height: 480)

        let placed = OverlayPlacement.frame(
            visibleFrame: screen, size: size, anchor: anchor, offset: offset
        )

        #expect(placed == CGRect(origin: expectedOrigin, size: size))
    }

    @Test("a panel larger than the visible frame pins to the minimum edge and keeps its size")
    func oversizedPanelPinsToMinimumEdge() {
        let size = CGSize(width: 1600, height: 1000)

        let placed = OverlayPlacement.frame(
            visibleFrame: offsetScreen, size: size, anchor: .center, offset: CGPoint(x: 30, y: 40)
        )

        #expect(placed == CGRect(x: 100, y: 200, width: 1600, height: 1000))
    }

    @Test("a panel wider than the visible frame pins only the horizontal axis")
    func widePanelPinsOnlyHorizontalAxis() {
        let size = CGSize(width: 1600, height: 480)

        let placed = OverlayPlacement.frame(
            visibleFrame: offsetScreen, size: size, anchor: .bottom, offset: CGPoint(x: 0, y: 10)
        )

        #expect(placed == CGRect(x: 100, y: 210, width: 1600, height: 480))
    }

    // MARK: - Inverse lookup

    @Test(
        "anchor and offset round-trip interior frames at every anchor",
        arguments: [
            (OverlayAnchor.topLeading, CGPoint(x: 10, y: 690)),
            (OverlayAnchor.top, CGPoint(x: 620, y: 690)),
            (OverlayAnchor.topTrailing, CGPoint(x: 1230, y: 690)),
            (OverlayAnchor.leading, CGPoint(x: 10, y: 350)),
            (OverlayAnchor.center, CGPoint(x: 620, y: 350)),
            (OverlayAnchor.trailing, CGPoint(x: 1230, y: 350)),
            (OverlayAnchor.bottomLeading, CGPoint(x: 10, y: 10)),
            (OverlayAnchor.bottom, CGPoint(x: 620, y: 10)),
            (OverlayAnchor.bottomTrailing, CGPoint(x: 1230, y: 10)),
        ]
    )
    func anchorAndOffsetRoundTrips(anchor: OverlayAnchor, origin: CGPoint) {
        let original = CGRect(origin: origin, size: CGSize(width: 200, height: 200))

        let resolved = OverlayPlacement.anchorAndOffset(frame: original, visibleFrame: screen)
        let rebuilt = OverlayPlacement.frame(
            visibleFrame: screen, size: original.size, anchor: resolved.anchor, offset: resolved.offset
        )

        #expect(resolved.anchor == anchor)
        #expect(rebuilt == original)
    }

    @Test("the anchor with the smallest implied offset wins")
    func nearestImpliedOffsetResolvesToLeading() {
        let placed = CGRect(x: 260, y: 350, width: 200, height: 200)

        let resolved = OverlayPlacement.anchorAndOffset(frame: placed, visibleFrame: screen)

        #expect(resolved.anchor == .leading)
    }

    @Test("a genuine implied-offset tie resolves to the earlier anchor")
    func genuineTieResolvesToEarlierAnchor() {
        // Leading implied offset (310, 0) and center (−310, 0) score
        // identically; the earlier anchor in allCases order must win.
        let placed = CGRect(x: 310, y: 350, width: 200, height: 200)

        let resolved = OverlayPlacement.anchorAndOffset(frame: placed, visibleFrame: screen)

        #expect(resolved.anchor == .leading)
        #expect(resolved.offset == CGPoint(x: 310, y: 0))
    }

    @Test(
        "a wide panel flush with an anchor resolves to that anchor with zero offset",
        arguments: [
            (CGPoint(x: 0, y: 700), OverlayAnchor.topLeading),
            (CGPoint(x: 320, y: 700), OverlayAnchor.top),
            (CGPoint(x: 0, y: 0), OverlayAnchor.bottomLeading),
        ]
    )
    func widePanelFlushWithAnchorResolvesWithZeroOffset(
        origin: CGPoint, expectedAnchor: OverlayAnchor
    ) {
        let placed = CGRect(origin: origin, size: CGSize(width: 800, height: 200))

        let resolved = OverlayPlacement.anchorAndOffset(frame: placed, visibleFrame: screen)

        #expect(resolved.anchor == expectedAnchor)
        #expect(resolved.offset == CGPoint(x: 0, y: 0))
    }

    // MARK: - Fractional geometry

    @Test("placement stays accurate for fractional frame geometry")
    func fractionalGeometryPlacement() {
        let fractionalScreen = CGRect(x: 0.5, y: 0.25, width: 1000.5, height: 800.75)
        let size = CGSize(width: 100, height: 100)

        let placed = OverlayPlacement.frame(
            visibleFrame: fractionalScreen, size: size, anchor: .center, offset: CGPoint(x: 0, y: 0)
        )

        #expect(abs(placed.origin.x - 450.75) < 0.0001)
        #expect(abs(placed.origin.y - 350.625) < 0.0001)
        #expect(placed.size == size)
    }
}
