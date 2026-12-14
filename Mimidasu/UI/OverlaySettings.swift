import Foundation

/// One of the nine anchor points a panel can pin to, in AppKit's y-up
/// coordinate space: `bottom` names the visible frame's bottom edge, not
/// its top. The case order is the tie-break order for the smallest-offset
/// anchor lookup.
enum OverlayAnchor: String, CaseIterable {
    case topLeading
    case top
    case topTrailing
    case leading
    case center
    case trailing
    case bottomLeading
    case bottom
    case bottomTrailing

    /// Picker label for the anchor, e.g. "Bottom Trailing".
    var accessibilityName: String {
        switch self {
        case .topLeading:
            "Top Leading"
        case .top:
            "Top"
        case .topTrailing:
            "Top Trailing"
        case .leading:
            "Leading"
        case .center:
            "Center"
        case .trailing:
            "Trailing"
        case .bottomLeading:
            "Bottom Leading"
        case .bottom:
            "Bottom"
        case .bottomTrailing:
            "Bottom Trailing"
        }
    }
}

/// Persisted placement and appearance for the two overlay panels: the HUD
/// strip and the translation panel. Each panel carries its own size,
/// anchor, offset from that anchor, and locked-by-default flag; the
/// translation panel adds an open-by-default flag, and both share the
/// panel and background opacities.
///
/// Sizes and opacities clamp to their ranges on every set and on load, so
/// a hand-edited defaults database can never yield an out-of-range or
/// invisible overlay. Non-finite values (NaN, infinity) fall back to the
/// property's default both on load and on set. Offsets persist unclamped —
/// frame clamping happens at placement time — except that a non-finite
/// offset falls back to its default. Anchors persist as raw-value strings;
/// an unknown or missing raw value loads as that panel's default anchor.
@Observable
@MainActor
final class OverlaySettings {
    var hudWidth: Double {
        didSet {
            guard hudWidth != oldValue else { return }
            let sanitized = persistClamped(
                hudWidth,
                key: Self.hudPlacement.widthKey,
                range: Self.hudPlacement.widthRange,
                fallback: Self.hudPlacement.widthDefault
            )
            if sanitized != hudWidth {
                hudWidth = sanitized
            }
        }
    }

    var hudAnchor: OverlayAnchor {
        didSet {
            guard hudAnchor != oldValue else { return }
            defaults.set(hudAnchor.rawValue, forKey: Self.hudPlacement.anchorKey)
        }
    }

    var hudOffsetX: Double {
        didSet {
            guard hudOffsetX != oldValue else { return }
            let resolved = persistOffset(
                hudOffsetX, key: Self.hudPlacement.offsetXKey,
                fallback: Self.hudPlacement.offsetXDefault
            )
            if resolved != hudOffsetX {
                hudOffsetX = resolved
            }
        }
    }

    var hudOffsetY: Double {
        didSet {
            guard hudOffsetY != oldValue else { return }
            let resolved = persistOffset(
                hudOffsetY, key: Self.hudPlacement.offsetYKey,
                fallback: Self.hudPlacement.offsetYDefault
            )
            if resolved != hudOffsetY {
                hudOffsetY = resolved
            }
        }
    }

    var hudLockedByDefault: Bool {
        didSet {
            guard hudLockedByDefault != oldValue else { return }
            defaults.set(hudLockedByDefault, forKey: Self.hudPlacement.lockedKey)
        }
    }

    var translationWidth: Double {
        didSet {
            guard translationWidth != oldValue else { return }
            let sanitized = persistClamped(
                translationWidth,
                key: Self.translationPlacement.widthKey,
                range: Self.translationPlacement.widthRange,
                fallback: Self.translationPlacement.widthDefault
            )
            if sanitized != translationWidth {
                translationWidth = sanitized
            }
        }
    }

    var translationHeight: Double {
        didSet {
            guard translationHeight != oldValue else { return }
            let sanitized = persistClamped(
                translationHeight,
                key: Self.translationHeightKey,
                range: Self.translationHeightRange,
                fallback: Self.translationHeightDefault
            )
            if sanitized != translationHeight {
                translationHeight = sanitized
            }
        }
    }

    var translationAnchor: OverlayAnchor {
        didSet {
            guard translationAnchor != oldValue else { return }
            defaults.set(translationAnchor.rawValue, forKey: Self.translationPlacement.anchorKey)
        }
    }

    var translationOffsetX: Double {
        didSet {
            guard translationOffsetX != oldValue else { return }
            let resolved = persistOffset(
                translationOffsetX, key: Self.translationPlacement.offsetXKey,
                fallback: Self.translationPlacement.offsetXDefault
            )
            if resolved != translationOffsetX {
                translationOffsetX = resolved
            }
        }
    }

    var translationOffsetY: Double {
        didSet {
            guard translationOffsetY != oldValue else { return }
            let resolved = persistOffset(
                translationOffsetY, key: Self.translationPlacement.offsetYKey,
                fallback: Self.translationPlacement.offsetYDefault
            )
            if resolved != translationOffsetY {
                translationOffsetY = resolved
            }
        }
    }

    var translationLockedByDefault: Bool {
        didSet {
            guard translationLockedByDefault != oldValue else { return }
            defaults.set(translationLockedByDefault, forKey: Self.translationPlacement.lockedKey)
        }
    }

    var translationOpenByDefault: Bool {
        didSet {
            guard translationOpenByDefault != oldValue else { return }
            defaults.set(translationOpenByDefault, forKey: Self.translationOpenByDefaultKey)
        }
    }

    var panelOpacity: Double {
        didSet {
            guard panelOpacity != oldValue else { return }
            let sanitized = Self.sanitizedValue(
                panelOpacity, range: Self.panelOpacityRange, fallback: Self.panelOpacityDefault
            )
            if sanitized != panelOpacity {
                panelOpacity = sanitized
            }
            defaults.set(panelOpacity, forKey: Self.panelOpacityKey)
        }
    }

    var backgroundOpacity: Double {
        didSet {
            guard backgroundOpacity != oldValue else { return }
            let sanitized = Self.sanitizedValue(
                backgroundOpacity,
                range: Self.backgroundOpacityRange,
                fallback: Self.backgroundOpacityDefault
            )
            if sanitized != backgroundOpacity {
                backgroundOpacity = sanitized
            }
            defaults.set(backgroundOpacity, forKey: Self.backgroundOpacityKey)
        }
    }

    private let defaults: UserDefaults

    private static let hudWidthKey = "overlay.hudWidth"
    private static let hudAnchorKey = "overlay.hudAnchor"
    private static let hudOffsetXKey = "overlay.hudOffsetX"
    private static let hudOffsetYKey = "overlay.hudOffsetY"
    private static let hudLockedByDefaultKey = "overlay.hudLockedByDefault"
    private static let translationWidthKey = "overlay.translationWidth"
    private static let translationHeightKey = "overlay.translationHeight"
    private static let translationAnchorKey = "overlay.translationAnchor"
    private static let translationOffsetXKey = "overlay.translationOffsetX"
    private static let translationOffsetYKey = "overlay.translationOffsetY"
    private static let translationLockedByDefaultKey = "overlay.translationLockedByDefault"
    private static let translationOpenByDefaultKey = "overlay.translationOpenByDefault"
    private static let panelOpacityKey = "overlay.panelOpacity"
    private static let backgroundOpacityKey = "overlay.backgroundOpacity"

    static let hudWidthRange: ClosedRange<Double> = 360 ... 1600
    static let hudWidthDefault = 800.0
    static let translationWidthRange: ClosedRange<Double> = 280 ... 1200
    static let translationWidthDefault = 360.0
    static let translationHeightRange: ClosedRange<Double> = 200 ... 1200
    static let translationHeightDefault = 480.0
    static let panelOpacityRange: ClosedRange<Double> = 0.30 ... 1.00
    static let panelOpacityDefault = 1.00
    static let backgroundOpacityRange: ClosedRange<Double> = 0.10 ... 1.00
    static let backgroundOpacityDefault = 0.62
    static let hudAnchorDefault: OverlayAnchor = .bottom
    static let hudOffsetXDefault = 0.0
    static let hudOffsetYDefault = 90.0
    static let translationAnchorDefault: OverlayAnchor = .bottomTrailing
    static let translationOffsetXDefault = -24.0
    static let translationOffsetYDefault = 90.0
    static let hudLockedDefault = false
    static let translationLockedDefault = false
    static let translationOpenDefault = false

    /// One panel's persisted-placement configuration: the UserDefaults
    /// keys, width range, and defaults its five placement properties
    /// load, sanitize, and persist through. The two panels are twins
    /// differing only in these constants (plus the translation panel's
    /// height, which keeps its own key/range pair below).
    private struct PanelPlacement {
        let widthKey: String
        let widthRange: ClosedRange<Double>
        let widthDefault: Double
        let anchorKey: String
        let anchorDefault: OverlayAnchor
        let offsetXKey: String
        let offsetXDefault: Double
        let offsetYKey: String
        let offsetYDefault: Double
        let lockedKey: String
        let lockedDefault: Bool
    }

    private static let hudPlacement = PanelPlacement(
        widthKey: hudWidthKey,
        widthRange: hudWidthRange,
        widthDefault: hudWidthDefault,
        anchorKey: hudAnchorKey,
        anchorDefault: hudAnchorDefault,
        offsetXKey: hudOffsetXKey,
        offsetXDefault: hudOffsetXDefault,
        offsetYKey: hudOffsetYKey,
        offsetYDefault: hudOffsetYDefault,
        lockedKey: hudLockedByDefaultKey,
        lockedDefault: hudLockedDefault
    )

    private static let translationPlacement = PanelPlacement(
        widthKey: translationWidthKey,
        widthRange: translationWidthRange,
        widthDefault: translationWidthDefault,
        anchorKey: translationAnchorKey,
        anchorDefault: translationAnchorDefault,
        offsetXKey: translationOffsetXKey,
        offsetXDefault: translationOffsetXDefault,
        offsetYKey: translationOffsetYKey,
        offsetYDefault: translationOffsetYDefault,
        lockedKey: translationLockedByDefaultKey,
        lockedDefault: translationLockedDefault
    )

    /// Margin subtracted from a display's visible dimension when capping
    /// slider ranges and dummy-panel sizes, so a capped panel stays a
    /// little inside the display edges.
    static let displaySizeMargin = 48.0

    /// Caps `range`'s upper bound at `displayDimension` less
    /// `displaySizeMargin`, leaving the lower bound untouched. A
    /// non-finite dimension returns the range unchanged; the upper bound
    /// is floored at the lower bound, so the result is always a valid
    /// range — `lowerBound ... lowerBound` on an absurdly small display.
    static func cappedRange(
        _ range: ClosedRange<Double>, displayDimension: Double
    ) -> ClosedRange<Double> {
        guard displayDimension.isFinite else { return range }
        let cappedUpper = min(range.upperBound, displayDimension - displaySizeMargin)
        return range.lowerBound ... max(cappedUpper, range.lowerBound)
    }

    /// - Parameter defaults: injectable for tests (unique suite per test).
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let hud = Self.loadedPlacement(Self.hudPlacement, defaults: defaults)
        hudWidth = hud.width
        hudAnchor = hud.anchor
        hudOffsetX = hud.offsetX
        hudOffsetY = hud.offsetY
        hudLockedByDefault = hud.locked

        let translation = Self.loadedPlacement(Self.translationPlacement, defaults: defaults)
        translationWidth = translation.width
        translationHeight = Self.loadedClampedValue(
            forKey: Self.translationHeightKey,
            defaults: defaults,
            range: Self.translationHeightRange,
            fallback: Self.translationHeightDefault
        )
        translationAnchor = translation.anchor
        translationOffsetX = translation.offsetX
        translationOffsetY = translation.offsetY
        translationLockedByDefault = translation.locked
        translationOpenByDefault =
            (defaults.object(forKey: Self.translationOpenByDefaultKey) as? Bool)
                ?? Self.translationOpenDefault

        panelOpacity = Self.loadedClampedValue(
            forKey: Self.panelOpacityKey,
            defaults: defaults,
            range: Self.panelOpacityRange,
            fallback: Self.panelOpacityDefault
        )
        backgroundOpacity = Self.loadedClampedValue(
            forKey: Self.backgroundOpacityKey,
            defaults: defaults,
            range: Self.backgroundOpacityRange,
            fallback: Self.backgroundOpacityDefault
        )
    }

    /// Restores every property to its default; each assignment persists
    /// through its `didSet` like any other set.
    func reset() {
        hudWidth = Self.hudPlacement.widthDefault
        hudAnchor = Self.hudPlacement.anchorDefault
        hudOffsetX = Self.hudPlacement.offsetXDefault
        hudOffsetY = Self.hudPlacement.offsetYDefault
        hudLockedByDefault = Self.hudPlacement.lockedDefault
        translationWidth = Self.translationPlacement.widthDefault
        translationHeight = Self.translationHeightDefault
        translationAnchor = Self.translationPlacement.anchorDefault
        translationOffsetX = Self.translationPlacement.offsetXDefault
        translationOffsetY = Self.translationPlacement.offsetYDefault
        translationLockedByDefault = Self.translationPlacement.lockedDefault
        translationOpenByDefault = Self.translationOpenDefault
        panelOpacity = Self.panelOpacityDefault
        backgroundOpacity = Self.backgroundOpacityDefault
    }

    /// Sanitizes a ranged value and persists the result, returning it so
    /// the caller's didSet can assign it back when it differs (the
    /// recursive assignment persists again, as the inline form did).
    private func persistClamped(
        _ value: Double, key: String, range: ClosedRange<Double>, fallback: Double
    ) -> Double {
        let sanitized = Self.sanitizedValue(value, range: range, fallback: fallback)
        defaults.set(sanitized, forKey: key)
        return sanitized
    }

    /// Resolves a non-finite offset to its fallback and persists the
    /// result, returning it for the same assign-back the clamped path
    /// uses.
    private func persistOffset(
        _ value: Double, key: String, fallback: Double
    ) -> Double {
        let resolved = value.isFinite ? value : fallback
        defaults.set(resolved, forKey: key)
        return resolved
    }

    /// Non-finite values fall back to `fallback`; finite values clamp into
    /// `range`.
    private static func sanitizedValue(
        _ value: Double, range: ClosedRange<Double>, fallback: Double
    ) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Reads a ranged double, distinguishing an absent key (the fallback)
    /// from a present value (sanitized into `range`).
    private static func loadedClampedValue(
        forKey key: String,
        defaults: UserDefaults,
        range: ClosedRange<Double>,
        fallback: Double
    ) -> Double {
        guard let stored = defaults.object(forKey: key) as? Double else {
            return fallback
        }
        return sanitizedValue(stored, range: range, fallback: fallback)
    }

    /// One panel's loaded persisted facts.
    private struct LoadedPlacement {
        let width: Double
        let anchor: OverlayAnchor
        let offsetX: Double
        let offsetY: Double
        let locked: Bool
    }

    /// Loads one panel's five persisted facts through `placement`'s
    /// keys, ranges, and defaults.
    private static func loadedPlacement(
        _ placement: PanelPlacement, defaults: UserDefaults
    ) -> LoadedPlacement {
        LoadedPlacement(
            width: loadedClampedValue(
                forKey: placement.widthKey, defaults: defaults,
                range: placement.widthRange, fallback: placement.widthDefault
            ),
            anchor: defaults.string(forKey: placement.anchorKey)
                .flatMap(OverlayAnchor.init(rawValue:)) ?? placement.anchorDefault,
            offsetX: loadedOffsetValue(
                forKey: placement.offsetXKey, defaults: defaults,
                fallback: placement.offsetXDefault
            ),
            offsetY: loadedOffsetValue(
                forKey: placement.offsetYKey, defaults: defaults,
                fallback: placement.offsetYDefault
            ),
            locked: (defaults.object(forKey: placement.lockedKey) as? Bool)
                ?? placement.lockedDefault
        )
    }

    /// Reads an unclamped offset; an absent key or a non-finite stored
    /// value loads as `fallback`.
    private static func loadedOffsetValue(
        forKey key: String, defaults: UserDefaults, fallback: Double
    ) -> Double {
        guard let stored = defaults.object(forKey: key) as? Double, stored.isFinite else {
            return fallback
        }
        return stored
    }
}

/// Pure placement math for overlay panels in AppKit coordinates: y-up,
/// origin at the visible frame's bottom-left. A panel is positioned by
/// pinning one of its own reference points to a visible-frame reference
/// point, shifted by an offset, then clamping the result fully inside
/// the visible frame.
enum OverlayPlacement {
    /// The anchor's reference point within `visibleFrame`.
    static func anchorPoint(in visibleFrame: CGRect, anchor: OverlayAnchor) -> CGPoint {
        switch anchor {
        case .topLeading:
            CGPoint(x: visibleFrame.minX, y: visibleFrame.maxY)
        case .top:
            CGPoint(x: visibleFrame.midX, y: visibleFrame.maxY)
        case .topTrailing:
            CGPoint(x: visibleFrame.maxX, y: visibleFrame.maxY)
        case .leading:
            CGPoint(x: visibleFrame.minX, y: visibleFrame.midY)
        case .center:
            CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)
        case .trailing:
            CGPoint(x: visibleFrame.maxX, y: visibleFrame.midY)
        case .bottomLeading:
            CGPoint(x: visibleFrame.minX, y: visibleFrame.minY)
        case .bottom:
            CGPoint(x: visibleFrame.midX, y: visibleFrame.minY)
        case .bottomTrailing:
            CGPoint(x: visibleFrame.maxX, y: visibleFrame.minY)
        }
    }

    /// The anchor's reference point within a panel of `size`, measured
    /// from the panel's own bottom-left corner.
    static func panelPoint(for size: CGSize, anchor: OverlayAnchor) -> CGPoint {
        switch anchor {
        case .topLeading:
            CGPoint(x: 0, y: size.height)
        case .top:
            CGPoint(x: size.width / 2, y: size.height)
        case .topTrailing:
            CGPoint(x: size.width, y: size.height)
        case .leading:
            CGPoint(x: 0, y: size.height / 2)
        case .center:
            CGPoint(x: size.width / 2, y: size.height / 2)
        case .trailing:
            CGPoint(x: size.width, y: size.height / 2)
        case .bottomLeading:
            CGPoint(x: 0, y: 0)
        case .bottom:
            CGPoint(x: size.width / 2, y: 0)
        case .bottomTrailing:
            CGPoint(x: size.width, y: 0)
        }
    }

    /// The panel frame pinning its `anchor` reference point to the visible
    /// frame's matching reference point plus `offset`, clamped so the
    /// panel stays fully inside `visibleFrame`. A panel larger than the
    /// visible frame pins to its minimum edge on that axis. The result
    /// always has the requested `size`.
    static func frame(
        visibleFrame: CGRect, size: CGSize, anchor: OverlayAnchor, offset: CGPoint
    ) -> CGRect {
        let screenReference = anchorPoint(in: visibleFrame, anchor: anchor)
        let panelReference = panelPoint(for: size, anchor: anchor)
        let rawOriginX = screenReference.x + offset.x - panelReference.x
        let rawOriginY = screenReference.y + offset.y - panelReference.y

        let originX: CGFloat = if size.width > visibleFrame.width {
            visibleFrame.minX
        } else {
            min(max(rawOriginX, visibleFrame.minX), visibleFrame.maxX - size.width)
        }

        let originY: CGFloat = if size.height > visibleFrame.height {
            visibleFrame.minY
        } else {
            min(max(rawOriginY, visibleFrame.minY), visibleFrame.maxY - size.height)
        }

        return CGRect(origin: CGPoint(x: originX, y: originY), size: size)
    }

    /// The inverse of `frame(visibleFrame:size:anchor:offset:)`, for a
    /// dragged panel coming to rest: the anchor whose implied offset is
    /// smallest — its panel reference point sits closest to the matching
    /// screen reference point — and that offset. Scoring by implied
    /// offset rather than by distance to the panel's center keeps a wide
    /// panel flush in a corner labelled with that corner, however far its
    /// center reaches toward the middle of the screen. Ties keep the
    /// earliest anchor in `OverlayAnchor.allCases` order.
    static func anchorAndOffset(
        frame: CGRect, visibleFrame: CGRect
    ) -> (anchor: OverlayAnchor, offset: CGPoint) {
        var bestAnchor: OverlayAnchor?
        var bestOffsetLengthSquared = Double.infinity
        for candidate in OverlayAnchor.allCases {
            let panelReference = panelPoint(for: frame.size, anchor: candidate)
            let screenReference = anchorPoint(in: visibleFrame, anchor: candidate)
            let offsetX = Double(frame.origin.x + panelReference.x - screenReference.x)
            let offsetY = Double(frame.origin.y + panelReference.y - screenReference.y)
            let offsetLengthSquared = offsetX * offsetX + offsetY * offsetY
            if offsetLengthSquared < bestOffsetLengthSquared {
                bestOffsetLengthSquared = offsetLengthSquared
                bestAnchor = candidate
            }
        }

        let anchor = bestAnchor ?? .center
        let panelReference = panelPoint(for: frame.size, anchor: anchor)
        let screenReference = anchorPoint(in: visibleFrame, anchor: anchor)
        let offset = CGPoint(
            x: frame.origin.x + panelReference.x - screenReference.x,
            y: frame.origin.y + panelReference.y - screenReference.y
        )
        return (anchor: anchor, offset: offset)
    }
}
