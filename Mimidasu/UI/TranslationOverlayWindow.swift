import AppKit
import SwiftUI

/// Floating translation-only overlay: always-on-top sibling of the
/// subtitle HUD (independently shown/hidden), listing every finalized
/// translation in a scrollable, bottom-pinned view. Click-through when
/// locked; unlock (padlock button) to move/resize.
@MainActor
final class TranslationOverlayWindowController {
    static let shared = TranslationOverlayWindowController()

    private var panel: TranslationOverlayPanel?
    private var model: AppModel?

    private init() {}

    func bind(model: AppModel) {
        self.model = model
        // A hidden panel has no content installed on purpose; reattaching it
        // here would restart the observation and layout work the hide
        // detached. The next show installs it from the current model.
        if let panel, panel.isVisible {
            installContent(in: panel)
        }
    }

    func setVisible(_ visible: Bool) {
        guard visible else {
            guard let panel else { return }
            panel.orderOut(nil)
            // A hidden hosting view keeps evaluating its SwiftUI bodies (the
            // List's translated-entry filter and every row) even while
            // ordered out. Detach it so the hidden overlay does no
            // observation or layout work; the next show rebuilds it from
            // current state, so it starts pinned at the newest translation
            // again, as on its first show.
            if panel.contentView is TranslationOverlayHostingView {
                panel.contentView = NSView()
            }
            return
        }
        let panel: TranslationOverlayPanel = panel ?? makePanel()
        // A prior hide detached the content, so rebuild it from current
        // state before ordering in (a fresh bind skips hidden panels too).
        if !(panel.contentView is TranslationOverlayHostingView) {
            installContent(in: panel)
        }
        applySavedDefaults(to: panel)
        panel.orderFrontRegardless()
    }

    /// Applies the saved translation-overlay defaults (opacity, lock, size,
    /// anchored origin) to the panel before it appears. Reads only — a
    /// live panel's later moves and resizes never write back to the
    /// settings. Falls back to the constant defaults while no model is
    /// bound. The origin is computed from the final size set here.
    private func applySavedDefaults(to panel: TranslationOverlayPanel) {
        let overlay = model?.overlaySettings
        panel.alphaValue = CGFloat(overlay?.panelOpacity ?? OverlaySettings.panelOpacityDefault)
        panel.locked = overlay?.translationLockedByDefault ?? OverlaySettings.translationLockedDefault

        var frame = panel.frame
        frame.size = CGSize(
            width: CGFloat(overlay?.translationWidth ?? OverlaySettings.translationWidthDefault),
            height: CGFloat(overlay?.translationHeight ?? OverlaySettings.translationHeightDefault)
        )
        panel.setFrame(frame, display: true, animate: false)

        let anchor = overlay?.translationAnchor ?? OverlaySettings.translationAnchorDefault
        let offset = CGPoint(
            x: CGFloat(overlay?.translationOffsetX ?? OverlaySettings.translationOffsetXDefault),
            y: CGFloat(overlay?.translationOffsetY ?? OverlaySettings.translationOffsetYDefault)
        )
        let placed = OverlayPlacement.frame(
            visibleFrame: Self.visibleFrame(for: panel),
            size: panel.frame.size,
            anchor: anchor,
            offset: offset
        )
        panel.setFrameOrigin(placed.origin)
    }

    /// The placement surface: the main screen's visible frame, then the
    /// panel's own screen, then the first screen, then a fixed fallback.
    private static func visibleFrame(for panel: TranslationOverlayPanel) -> CGRect {
        NSScreen.main?.visibleFrame
            ?? panel.screen?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    // MARK: - Panel

    private func makePanel() -> TranslationOverlayPanel {
        let panel = TranslationOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false
        // No placement here: the panel is positioned at show time from the
        // saved overlay defaults (see `applySavedDefaults`).
        installContent(in: panel)
        self.panel = panel
        return panel
    }

    private func installContent(in panel: TranslationOverlayPanel) {
        guard let model else { return }
        panel.contentView = TranslationOverlayHostingView(
            rootView: TranslationOverlayView(model: model, panel: panel)
        )
    }
}

/// Non-activating panel that owns the overlay's lock state (click-through
/// vs interactive). Mirrors `HUDPanel` minus the auto-fit refit: this
/// panel's height is the scroll viewport, sized by the user.
final class TranslationOverlayPanel: NSPanel, ObservableObject {
    @Published var locked = false {
        didSet {
            guard oldValue != locked else { return }
            // `isMovable` gates AppKit's own move paths while locked; the
            // unlocked drag is performed explicitly by
            // `TranslationOverlayHostingView.mouseDown`.
            isMovable = !locked
            if locked {
                styleMask.remove(.resizable)
            } else {
                styleMask.insert(.resizable)
            }
        }
    }
}

/// Hosts the overlay content and implements click-through via
/// hit-testing: while locked, only the top-trailing button cluster accepts
/// mouse events; every other point returns nil so clicks land on the
/// window underneath.
final class TranslationOverlayHostingView: NSHostingView<TranslationOverlayView> {
    /// Must mirror `TranslationOverlayView.headerButtons`' cluster: a 24×24
    /// padlock beside a trailing column (24×24 buttons, 6pt spacing) of the
    /// close button over the subtitle-overlay toggle, 6pt row padding,
    /// expanded by a 4pt margin for a comfortable hit target.
    private var buttonRegion: CGRect {
        let size: CGFloat = 24
        let pad: CGFloat = 6
        let margin: CGFloat = 4
        let gap: CGFloat = 6
        let row: CGFloat = 2 * size + gap
        let topRow = CGRect(
            x: bounds.width - pad - row - margin,
            y: pad - margin,
            width: row + 2 * margin,
            height: size + 2 * margin
        )
        let toggle = CGRect(
            x: bounds.width - pad - size - margin,
            y: pad + size + gap - margin,
            width: size + 2 * margin,
            height: size + 2 * margin
        )
        return topRow.union(toggle)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panel = window as? TranslationOverlayPanel, panel.locked else {
            return super.hitTest(point)
        }
        let local = convert(point, from: superview)
        return buttonRegion.contains(local) ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel = window as? TranslationOverlayPanel, !panel.locked, let window else {
            return super.mouseDown(with: event)
        }
        // Resize borders stay with AppKit: only background clicks start a
        // drag, so the unlocked panel's edges keep resizing.
        let point = convert(event.locationInWindow, from: nil)
        let border: CGFloat = 5
        if point.x < border || point.x > bounds.width - border
            || point.y < border || point.y > bounds.height - border
        {
            return super.mouseDown(with: event)
        }
        // AppKit's background drag (isMovableByWindowBackground) doesn't
        // fire for SwiftUI-hosted borderless panels, so unlocked drags
        // start explicitly here.
        window.performDrag(with: event)
    }
}
