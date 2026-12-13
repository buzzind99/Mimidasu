import AppKit
import SwiftUI

/// Floating translation-only overlay: always-on-top sibling of the
/// subtitle HUD (independently shown/hidden), listing every finalized
/// translation in a scrollable, bottom-pinned view. Click-through when
/// locked; unlock (padlock button) to move/resize. Visibility, panel
/// configuration, and lock handling live in `OverlayPanelController` /
/// `LockableHostingView`; unlike the HUD this panel is user-sized — its
/// height is the scroll viewport — so no refit hook runs on a lock flip.
@MainActor
final class TranslationOverlayWindowController: OverlayPanelController {
    static let shared = TranslationOverlayWindowController()

    override private init() {}

    func bind(model: AppModel) {
        self.model = model
        // A hidden panel has no content installed on purpose; reattaching it
        // here would restart the observation and layout work the hide
        // detached. The next show installs it from the current model.
        if let panel, panel.isVisible {
            installContent(in: panel)
        }
    }

    /// Applies the saved translation-overlay defaults (opacity, lock, size,
    /// anchored origin) to the panel before it appears. Reads only — a
    /// live panel's later moves and resizes never write back to the
    /// settings. Falls back to the constant defaults while no model is
    /// bound. The origin is computed from the final size set here.
    override func applySavedDefaults(to panel: LockablePanel) {
        guard let panel = panel as? TranslationOverlayPanel else { return }
        let snapshot = OverlaySettingsSnapshot(settings: model?.overlaySettings)
        let plan = OverlayPresentation.translationPlan(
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
        frame.size = plan.size
        panel.setFrame(frame, display: true, animate: false)

        panel.setFrameOrigin(plan.frame.origin)
    }

    override func makePanel() -> LockablePanel {
        let panel = TranslationOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        configurePanel(panel)
        installContent(in: panel)
        self.panel = panel
        return panel
    }

    override func installContent(in panel: LockablePanel) {
        guard let panel = panel as? TranslationOverlayPanel, let model else { return }
        panel.contentView = TranslationOverlayHostingView(
            rootView: TranslationOverlayView(model: model, panel: panel)
        )
    }
}

/// Hosts the overlay content: the inherited `LockableHostingView`
/// hit-test gates clicks to the header cluster while locked, and the
/// inherited background drag moves the unlocked panel.
final class TranslationOverlayHostingView: LockableHostingView<TranslationOverlayView> {}
