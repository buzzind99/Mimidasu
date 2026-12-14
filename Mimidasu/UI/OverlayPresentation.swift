import Foundation

/// Shared show-time presentation for the two overlay panels and their
/// settings-editor dummies: one snapshot of the settings store (or the
/// constant defaults while none is bound), one opacity conversion, and
/// one fallback frame, so the real panels, the dummies, and the settings
/// card cannot drift on those basics. Screen policy stays per-case and
/// is documented on each resolver below: the real panels resolve fresh
/// at show time, while the editor captures its screen at show and
/// preserves the panel's resting screen mid-edit — the policies are
/// deliberately not harmonized.
enum OverlayPresentation {
    /// The placement surface when no screen can be resolved at all.
    static let fallbackVisibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)

    /// The real panels' placement screen, resolved fresh at every show:
    /// the main screen first, then the panel's own screen, then the
    /// first screen there is, then the fixed fallback.
    static func resolveVisibleFrame(
        main: CGRect?, panelScreen: CGRect?, firstScreen: CGRect?
    ) -> CGRect {
        main ?? panelScreen ?? firstScreen ?? fallbackVisibleFrame
    }

    /// The editor's show-time capture — the dummy panels at show and the
    /// settings card's slider caps: the key window's screen first, then
    /// the main screen, then the first screen there is, then the fixed
    /// fallback.
    static func editorShowVisibleFrame(
        keyWindowScreen: CGRect?, main: CGRect?, firstScreen: CGRect?
    ) -> CGRect {
        keyWindowScreen ?? main ?? firstScreen ?? fallbackVisibleFrame
    }

    /// The editor's mid-edit surface: the screen the panel currently
    /// rests on, so a cross-display drag is not undone by a slider touch;
    /// the show-time capture stands in while the panel has no screen yet.
    static func editorVisibleFrame(panelScreen: CGRect?, captured: CGRect) -> CGRect {
        panelScreen ?? captured
    }

    /// The one panel-opacity conversion, shared by every `alphaValue`
    /// assignment so stored opacity and panel alpha stay in lockstep.
    static func alpha(_ panelOpacity: Double) -> CGFloat {
        CGFloat(panelOpacity)
    }

    /// The HUD's show-time values, read from a snapshot. The origin is
    /// not part of the plan because the HUD refits its height after the
    /// width lands — it must be computed from that post-refit size via
    /// `origin(forFittedSize:)`. The width is capped display-only at the
    /// same bound the settings dummy uses (the stored range capped
    /// against the visible frame less the display margin), so a stored
    /// width wider than the placement screen cannot push the trailing
    /// header cluster off-screen — except on a display narrower than
    /// the minimum width, where the range lower bound still wins. The
    /// snapshot is never written back.
    @MainActor
    static func hudPlan(
        snapshot: OverlaySettingsSnapshot, visibleFrame: CGRect
    ) -> HUDOverlayPlan {
        let widthCap = OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: Double(visibleFrame.width)
        ).upperBound
        return HUDOverlayPlan(
            alpha: alpha(snapshot.panelOpacity),
            locked: snapshot.hudLockedByDefault,
            width: CGFloat(min(snapshot.hudWidth, widthCap)),
            anchor: snapshot.hudAnchor,
            offset: CGPoint(
                x: CGFloat(snapshot.hudOffsetX),
                y: CGFloat(snapshot.hudOffsetY)
            ),
            visibleFrame: visibleFrame
        )
    }

    /// The translation overlay's show-time values, read from a snapshot;
    /// unlike the HUD its size is fully known up front, so the placed
    /// frame is computed here. Both size dimensions are capped
    /// display-only at the same bounds the settings dummy uses (the
    /// stored ranges capped against the visible frame less the display
    /// margin), so an oversized stored size cannot push the trailing
    /// header cluster off-screen — except on a display smaller than
    /// the minimum size, where the range lower bounds still win. The
    /// snapshot is never written back.
    @MainActor
    static func translationPlan(
        snapshot: OverlaySettingsSnapshot, visibleFrame: CGRect
    ) -> TranslationOverlayPlan {
        let widthCap = OverlaySettings.cappedRange(
            OverlaySettings.translationWidthRange,
            displayDimension: Double(visibleFrame.width)
        ).upperBound
        let heightCap = OverlaySettings.cappedRange(
            OverlaySettings.translationHeightRange,
            displayDimension: Double(visibleFrame.height)
        ).upperBound
        return TranslationOverlayPlan(
            alpha: alpha(snapshot.panelOpacity),
            locked: snapshot.translationLockedByDefault,
            size: CGSize(
                width: CGFloat(min(snapshot.translationWidth, widthCap)),
                height: CGFloat(min(snapshot.translationHeight, heightCap))
            ),
            anchor: snapshot.translationAnchor,
            offset: CGPoint(
                x: CGFloat(snapshot.translationOffsetX),
                y: CGFloat(snapshot.translationOffsetY)
            ),
            visibleFrame: visibleFrame
        )
    }
}

/// A value copy of the overlay settings the show-time plans read, so
/// applying a plan never reaches back into the live store mid-apply.
/// A nil store reads as the constant defaults, field by field.
struct OverlaySettingsSnapshot: Equatable, Sendable {
    let panelOpacity: Double
    let hudLockedByDefault: Bool
    let hudWidth: Double
    let hudAnchor: OverlayAnchor
    let hudOffsetX: Double
    let hudOffsetY: Double
    let translationLockedByDefault: Bool
    let translationWidth: Double
    let translationHeight: Double
    let translationAnchor: OverlayAnchor
    let translationOffsetX: Double
    let translationOffsetY: Double
}

@MainActor
extension OverlaySettingsSnapshot {
    /// Reads each property from the store, or its constant default while
    /// no store is bound — the fallbacks the show-time appliers used to
    /// spell out inline at every read.
    init(settings: OverlaySettings?) {
        panelOpacity = settings?.panelOpacity ?? OverlaySettings.panelOpacityDefault
        hudLockedByDefault = settings?.hudLockedByDefault ?? OverlaySettings.hudLockedDefault
        hudWidth = settings?.hudWidth ?? OverlaySettings.hudWidthDefault
        hudAnchor = settings?.hudAnchor ?? OverlaySettings.hudAnchorDefault
        hudOffsetX = settings?.hudOffsetX ?? OverlaySettings.hudOffsetXDefault
        hudOffsetY = settings?.hudOffsetY ?? OverlaySettings.hudOffsetYDefault
        translationLockedByDefault = settings?.translationLockedByDefault
            ?? OverlaySettings.translationLockedDefault
        translationWidth = settings?.translationWidth ?? OverlaySettings.translationWidthDefault
        translationHeight = settings?.translationHeight
            ?? OverlaySettings.translationHeightDefault
        translationAnchor = settings?.translationAnchor ?? OverlaySettings.translationAnchorDefault
        translationOffsetX = settings?.translationOffsetX
            ?? OverlaySettings.translationOffsetXDefault
        translationOffsetY = settings?.translationOffsetY
            ?? OverlaySettings.translationOffsetYDefault
    }
}

/// The HUD's show-time values. `origin(forFittedSize:)` places a panel
/// of the given (post-refit) size at the plan's anchor and offset.
struct HUDOverlayPlan {
    let alpha: CGFloat
    let locked: Bool
    let width: CGFloat
    let anchor: OverlayAnchor
    let offset: CGPoint
    let visibleFrame: CGRect

    /// The origin for a panel of `size` — the caller passes the size the
    /// panel settled at after its height refit, not a size from the plan.
    func origin(forFittedSize size: CGSize) -> CGPoint {
        OverlayPlacement.frame(
            visibleFrame: visibleFrame, size: size, anchor: anchor, offset: offset
        ).origin
    }
}

/// The translation overlay's show-time values, including its placed
/// frame: the size is set here, so the origin derives from it directly.
struct TranslationOverlayPlan {
    let alpha: CGFloat
    let locked: Bool
    let size: CGSize
    let anchor: OverlayAnchor
    let offset: CGPoint
    let visibleFrame: CGRect

    /// The panel frame at the plan's size, anchor, and offset.
    var frame: CGRect {
        OverlayPlacement.frame(
            visibleFrame: visibleFrame, size: size, anchor: anchor, offset: offset
        )
    }
}
