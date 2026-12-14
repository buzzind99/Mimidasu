import AppKit
import SwiftUI

/// Floating HUD window: always-on-top semi-transparent subtitle overlay.
/// Click-through when locked; unlock (padlock button) to move/resize.
/// Visibility, panel configuration, and lock handling live in
/// `OverlayPanelController` / `LockableHostingView`; this controller
/// keeps only the HUD's own divergences — the height auto-fit refit at
/// show time and in the panel's lock flip.
@MainActor
final class HUDWindowController: OverlayPanelController {
    static let shared = HUDWindowController()

    private var live: LivePartialState?

    override private init() {}

    func bind(model: AppModel, live: LivePartialState) {
        self.model = model
        self.live = live
        // A hidden panel has no content installed on purpose; reattaching it
        // here would restart the observation and layout work the hide
        // detached. The next show installs it from the current model.
        if let panel, panel.isVisible {
            installContent(in: panel)
        }
    }

    /// Applies the saved HUD defaults (opacity, lock, width, anchored
    /// origin) to the panel before it appears. Reads only — a live panel's
    /// later moves and resizes never write back to the settings. Falls
    /// back to the constant defaults while no model is bound. The origin
    /// is computed from the final size, after the width-driven refit
    /// settles the height.
    override func applySavedDefaults(to panel: LockablePanel) {
        guard let panel = panel as? HUDPanel else { return }
        let snapshot = OverlaySettingsSnapshot(settings: model?.overlaySettings)
        let plan = OverlayPresentation.hudPlan(
            snapshot: snapshot,
            visibleFrame: OverlayPresentation.resolveVisibleFrame(
                main: NSScreen.main?.visibleFrame,
                panelScreen: panel.screen?.visibleFrame,
                firstScreen: NSScreen.screens.first?.visibleFrame
            )
        )
        panel.alphaValue = plan.alpha
        panel.locked = plan.locked

        var frame = panel.frame
        frame.size.width = plan.width
        panel.setFrame(frame, display: true, animate: false)
        // Cap the refit against the placement screen, not the panel's own
        // screen: while ordered out the panel may have no screen yet, or
        // a stale one from a since-disconnected display.
        let hostingView = panel.contentView as? HUDHostingView
        hostingView?.placementHeightCap = plan.visibleFrame.height
        hostingView?.refitHeight()
        hostingView?.placementHeightCap = nil

        panel.setFrameOrigin(plan.origin(forFittedSize: panel.frame.size))
    }

    override func makePanel() -> LockablePanel {
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 240),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        configurePanel(panel)
        installContent(in: panel)
        self.panel = panel
        return panel
    }

    override func installContent(in panel: LockablePanel) {
        guard let panel = panel as? HUDPanel, let model, let live else { return }
        let hosting = HUDHostingView(rootView: HUDView(model: model, live: live, panel: panel))
        hosting.makeMeasureRoot = { width in
            HUDView(model: model, live: live, panel: panel, fixedWidth: width)
        }
        panel.contentView = hosting
    }
}

/// Hosts the HUD content. Click-through hit-testing, the unlock region,
/// and the background drag are inherited from `LockableHostingView`;
/// this subclass adds only the height auto-fit: the window grows
/// vertically to fit its content, top edge anchored.
final class HUDHostingView: LockableHostingView<HUDView> {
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
}
