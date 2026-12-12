import AppKit
import SwiftUI

/// Floating HUD window: always-on-top semi-transparent subtitle overlay.
/// Click-through when locked; unlock (padlock button) to move/resize.
@MainActor
final class HUDWindowController {
    static let shared = HUDWindowController()

    private var panel: HUDPanel?
    private var model: AppModel?
    private var live: LivePartialState?

    private init() {}

    func bind(model: AppModel, live: LivePartialState) {
        self.model = model
        self.live = live
        if let panel {
            installContent(in: panel)
        }
    }

    func setVisible(_ visible: Bool) {
        guard visible else {
            guard let panel else { return }
            panel.orderOut(nil)
            // A hidden hosting view keeps evaluating its SwiftUI bodies (live
            // partial, entries filter) even while ordered out. Detach it so
            // the hidden HUD does no observation or layout work; the next
            // show rebuilds it from current state.
            if panel.contentView is HUDHostingView {
                panel.contentView = NSView()
            }
            return
        }
        let panel: HUDPanel = panel ?? makePanel()
        // `bind` normally reinstalls fresh content before every show; this
        // guard covers a show that follows a hide without a re-bind.
        if !(panel.contentView is HUDHostingView) {
            installContent(in: panel)
        }
        applySavedDefaults(to: panel)
        panel.orderFrontRegardless()
    }

    /// Applies the saved HUD defaults (opacity, lock, width, anchored
    /// origin) to the panel before it appears. Reads only — a live panel's
    /// later moves and resizes never write back to the settings. Falls
    /// back to the constant defaults while no model is bound. The origin
    /// is computed from the final size, after the width-driven refit
    /// settles the height.
    private func applySavedDefaults(to panel: HUDPanel) {
        let overlay = model?.overlaySettings
        panel.alphaValue = CGFloat(overlay?.panelOpacity ?? OverlaySettings.panelOpacityDefault)
        panel.locked = overlay?.hudLockedByDefault ?? OverlaySettings.hudLockedDefault

        var frame = panel.frame
        frame.size.width = CGFloat(overlay?.hudWidth ?? OverlaySettings.hudWidthDefault)
        panel.setFrame(frame, display: true, animate: false)
        // Cap the refit against the placement screen, not the panel's own
        // screen: while ordered out the panel may have no screen yet, or
        // a stale one from a since-disconnected display.
        let visibleFrame = Self.visibleFrame(for: panel)
        let hostingView = panel.contentView as? HUDHostingView
        hostingView?.placementHeightCap = visibleFrame.height
        hostingView?.refitHeight()
        hostingView?.placementHeightCap = nil

        let anchor = overlay?.hudAnchor ?? OverlaySettings.hudAnchorDefault
        let offset = CGPoint(
            x: CGFloat(overlay?.hudOffsetX ?? OverlaySettings.hudOffsetXDefault),
            y: CGFloat(overlay?.hudOffsetY ?? OverlaySettings.hudOffsetYDefault)
        )
        let placed = OverlayPlacement.frame(
            visibleFrame: visibleFrame,
            size: panel.frame.size,
            anchor: anchor,
            offset: offset
        )
        panel.setFrameOrigin(placed.origin)
    }

    /// The placement surface: the main screen's visible frame, then the
    /// panel's own screen, then the first screen, then a fixed fallback.
    private static func visibleFrame(for panel: HUDPanel) -> CGRect {
        NSScreen.main?.visibleFrame
            ?? panel.screen?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    // MARK: - Panel

    private func makePanel() -> HUDPanel {
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 240),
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

    private func installContent(in panel: HUDPanel) {
        guard let model, let live else { return }
        let hosting = HUDHostingView(rootView: HUDView(model: model, live: live, panel: panel))
        hosting.makeMeasureRoot = { width in
            HUDView(model: model, live: live, panel: panel, fixedWidth: width)
        }
        panel.contentView = hosting
    }
}

/// Non-activating panel that owns the HUD lock state (click-through vs
/// interactive). Click-through is enforced by `HUDHostingView.hitTest`,
/// not by `ignoresMouseEvents`, so the padlock stays clickable.
final class HUDPanel: NSPanel, ObservableObject {
    @Published var locked = false {
        didSet {
            guard oldValue != locked else { return }
            // `isMovable` gates AppKit's own move paths while locked; the
            // unlocked drag is performed explicitly by
            // `HUDHostingView.mouseDown`.
            isMovable = !locked
            if locked {
                styleMask.remove(.resizable)
            } else {
                styleMask.insert(.resizable)
            }
            guard let content = contentView as? HUDHostingView else { return }
            content.needsLayout = true
            content.refitHeight()
        }
    }
}

/// Hosts the HUD content and implements click-through via hit-testing:
/// while locked, only the top-trailing button cluster accepts mouse
/// events; every other point returns nil so clicks land on the window
/// underneath. Also grows the window vertically to fit its content (top
/// edge anchored).
final class HUDHostingView: NSHostingView<HUDView> {
    /// Builds a fixed-width measurement copy of the HUD content so the
    /// fully-wrapped ideal height can be computed offscreen.
    var makeMeasureRoot: ((CGFloat) -> HUDView)?

    /// One-shot height cap for the apply-at-show refit: the placement
    /// screen's height, which the panel's own screen may not reflect
    /// while ordered out. Nil (the steady state) caps against the
    /// panel's live screen instead.
    var placementHeightCap: CGFloat?

    private var measureHost: NSHostingView<HUDView>?

    private var panel: HUDPanel? {
        window as? HUDPanel
    }

    /// Must mirror `HUDView.headerButtons`' cluster: a 24×24 padlock beside
    /// a trailing column (24×24 buttons, 6pt spacing) of the close button
    /// over the translation-overlay toggle, 6pt row padding, expanded by a
    /// 4pt margin for a comfortable hit target.
    private var unlockRegion: CGRect {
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

    override func layout() {
        super.layout()
        fitWindowHeight()
    }

    /// Re-fits the window height to the content; exposed for
    /// `HUDPanel.locked` didSet, where unlocking changes the border and may
    /// change the wrapped ideal height.
    func refitHeight() {
        fitWindowHeight()
    }

    private func fitWindowHeight() {
        guard let makeMeasureRoot, let panel else { return }
        let width = bounds.width
        if let measureHost {
            if measureHost.rootView.fixedWidth != width {
                measureHost.rootView = makeMeasureRoot(width)
            }
        } else {
            measureHost = NSHostingView(rootView: makeMeasureRoot(width))
        }
        guard let measureHost else { return }
        var ideal = measureHost.fittingSize.height
        if let capHeight = placementHeightCap ?? panel.screen?.visibleFrame.height {
            ideal = min(ideal, capHeight)
        }
        guard abs(panel.frame.height - ideal) > 1 else { return }
        var frame = panel.frame
        let top = frame.maxY
        frame.size.height = ideal
        frame.origin.y = top - ideal
        panel.setFrame(frame, display: true, animate: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panel, panel.locked else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return unlockRegion.contains(local) ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel, !panel.locked, let window else { return super.mouseDown(with: event) }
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
