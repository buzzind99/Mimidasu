import AppKit
import SwiftUI

/// A hosting view a panel controller detaches on hide, so the hidden
/// panel does no observation or layout work while ordered out.
protocol OverlayLockableHostingView: AnyObject {}

/// Non-activating panel that owns an overlay's lock state (click-through
/// vs interactive). The lock flip gates AppKit's own move paths and the
/// resizable style; the unlocked background drag is performed explicitly
/// by the hosting view's `mouseDown`, and click-through while locked is
/// enforced by its `hitTest` — not by `ignoresMouseEvents`, so the
/// padlock stays clickable. Panels whose height follows their content
/// override `lockedDidChange()` to refit after the flip.
class LockablePanel: NSPanel, ObservableObject {
    @Published var locked = false {
        didSet {
            guard oldValue != locked else { return }
            isMovable = !locked
            if locked {
                styleMask.remove(.resizable)
            } else {
                styleMask.insert(.resizable)
            }
            lockedDidChange()
        }
    }

    /// Runs after the lock flip above, still inside the setter — so a
    /// refit lands between the alpha/lock writes and the size/origin
    /// writes a show-time applier makes around it.
    func lockedDidChange() {}
}

/// The HUD panel: locked flips refit the height, because unlocking
/// changes the border and may change the wrapped ideal height.
final class HUDPanel: LockablePanel {
    override func lockedDidChange() {
        guard let content = contentView as? HUDHostingView else { return }
        content.needsLayout = true
        content.refitHeight()
    }
}

/// The translation panel: its height is the scroll viewport, sized by
/// the user, so a lock flip never refits it.
final class TranslationOverlayPanel: LockablePanel {}

/// Shared base for the floating overlay controllers: the panel
/// configuration, the hide-detach/show-rebuild visibility dance, and
/// the lock-region hit-testing and background-drag mouse handling the
/// hosting views share. Subclasses supply only what genuinely differs:
/// the panel size and type (`makePanel`), the content
/// (`installContent`), and the show-time defaults (`applySavedDefaults`).
@MainActor
class OverlayPanelController {
    var panel: LockablePanel?
    var model: AppModel?

    init() {}

    func setVisible(_ visible: Bool) {
        guard visible else {
            guard let panel else { return }
            panel.orderOut(nil)
            // A hidden hosting view keeps evaluating its SwiftUI bodies
            // even while ordered out. Detach it so the hidden panel does
            // no observation or layout work; the next show rebuilds it
            // from current state.
            if panel.contentView is any OverlayLockableHostingView {
                panel.contentView = NSView()
            }
            return
        }
        let panel = panel ?? makePanel()
        // Rebuild after a hide detached the content, before ordering in
        // (a subclass `bind` may already have reinstalled it).
        if !(panel.contentView is any OverlayLockableHostingView) {
            installContent(in: panel)
        }
        // Show-before-bind must not present a content-less panel: when
        // install above bailed (no model/live bound yet), stay hidden and
        // let the next show after bind install the content. The order-out
        // also covers a hypothetically visible content-less panel.
        guard panel.contentView is any OverlayLockableHostingView else {
            panel.orderOut(nil)
            return
        }
        applySavedDefaults(to: panel)
        panel.orderFrontRegardless()
    }

    /// Subclasses create their typed panel, run `configurePanel` on it,
    /// install its content, store it in `panel`, and return it.
    func makePanel() -> LockablePanel {
        preconditionFailure("OverlayPanelController subclasses must override makePanel()")
    }

    func installContent(in panel: LockablePanel) {}

    func applySavedDefaults(to panel: LockablePanel) {}

    /// The shared floating-panel configuration: non-activating,
    /// click-through never enabled at the window level (the hosting
    /// view's hit-test owns that), following the user across Spaces.
    /// No placement here: panels are positioned at show time from the
    /// saved overlay defaults (see the subclass appliers).
    func configurePanel(_ panel: LockablePanel) {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false
    }
}

/// Hosting view for a lockable panel: while locked, only the
/// top-trailing button cluster accepts mouse events and every other
/// point returns nil, so clicks land on the window underneath. An
/// unlocked background click starts a window drag (AppKit's own
/// background drag does not fire for SwiftUI-hosted borderless panels);
/// clicks within 5pt of an edge stay with AppKit so the borders keep
/// resizing. A window that is not a `LockablePanel` (the settings
/// editor's dummy panels, which have no lock state) drags
/// unconditionally, minus the resize border.
class LockableHostingView<Content: View>: NSHostingView<Content>, OverlayLockableHostingView {
    private var lockablePanel: LockablePanel? {
        window as? LockablePanel
    }

    /// The header cluster's region: a 24×24 padlock beside a trailing
    /// column (24×24 buttons, 6pt spacing) of the close button over a
    /// second toggle, 6pt row padding, expanded by a 4pt margin for a
    /// comfortable hit target.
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

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panel = lockablePanel, panel.locked else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return unlockRegion.contains(local) ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) {
        if let panel = lockablePanel, panel.locked {
            return super.mouseDown(with: event)
        }
        guard let window else { return super.mouseDown(with: event) }
        // Resize borders stay with AppKit: only background clicks start a
        // drag, so the panel's edges keep resizing.
        let point = convert(event.locationInWindow, from: nil)
        let border: CGFloat = 5
        if point.x < border || point.x > bounds.width - border
            || point.y < border || point.y > bounds.height - border
        {
            return super.mouseDown(with: event)
        }
        window.performDrag(with: event)
    }
}
