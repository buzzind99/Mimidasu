import AppKit
import SwiftUI

/// Movable, resizable stand-in panels shown while the overlay settings
/// card is expanded. Both panels display decorative sample content only —
/// never live session entries — and dragging or resizing one writes its
/// size, anchor, and offset back into the overlay settings store, so the
/// card acts as a live placement editor for the real overlays.
///
/// The panels stay on the Settings window's Space: deliberately no
/// `canJoinAllSpaces`, unlike the real overlays which follow the user
/// everywhere. Hidden panels detach their hosting views (the same
/// order-out-and-clear dance the real controllers perform), so a hidden
/// dummy does no observation or layout work.
@MainActor
final class OverlayDummyWindowController {
    static let shared = OverlayDummyWindowController()

    private var hudPanel: NSPanel?
    private var translationPanel: NSPanel?
    private weak var model: AppModel?
    private var hudMeasureHost: NSHostingView<OverlayDummyHUDSampleView>?

    /// Whether the dummies are on screen; move/resize write-back only runs
    /// while shown, and the observers exist only while shown.
    private var isShowing = false
    private var observerTokens: [NSObjectProtocol] = []

    /// Visible frame of the screen the dummies were shown on, captured at
    /// show time from the key Settings window; the fallback for panels
    /// AppKit has not placed on a screen yet.
    private var showVisibleFrame = OverlayPresentation.fallbackVisibleFrame

    /// The last frame each panel was knowingly placed at — set by
    /// `applySettings` and refreshed by the write-back handlers after a
    /// user drag or resize lands. Move/resize notifications arrive
    /// asynchronously (the observers run on the main queue), so a flag
    /// around `setFrame` cannot suppress them; instead handlers skip any
    /// event whose live frame still matches the last handled one, which
    /// is how a programmatic placement's echo is recognized.
    private var lastHandledHUDFrame: CGRect?
    private var lastHandledTranslationFrame: CGRect?

    private init() {}

    // MARK: - Visibility

    /// Shows both dummies (creating them lazily and installing sample
    /// content), or hides both. Showing while already visible re-applies
    /// the current settings from the freshly captured show screen.
    func setVisible(_ visible: Bool, model: AppModel) {
        guard visible else {
            hide()
            return
        }
        self.model = model
        let settings = model.overlaySettings
        showVisibleFrame = OverlayPresentation.editorShowVisibleFrame(
            keyWindowScreen: NSApplication.shared.keyWindow?.screen?.visibleFrame,
            main: NSScreen.main?.visibleFrame,
            firstScreen: NSScreen.screens.first?.visibleFrame
        )

        let hudPanel = hudPanel ?? makeHUDPanel(settings: settings)
        let translationPanel = translationPanel ?? makeTranslationPanel(settings: settings)

        if !(hudPanel.contentView is OverlayDummyHostingView<OverlayDummyHUDSampleView>) {
            installHUDContent(in: hudPanel, settings: settings)
        }
        if !(translationPanel.contentView
            is OverlayDummyHostingView<OverlayDummyTranslationSampleView>)
        {
            installTranslationContent(in: translationPanel, settings: settings)
        }

        registerObserversIfNeeded()
        isShowing = true
        applySettings(model: model, fromShow: true, preserveHandlerFrames: false)
        hudPanel.orderFrontRegardless()
        translationPanel.orderFrontRegardless()
    }

    /// Hides both dummies and detaches their hosting views, without
    /// needing a model — the card calls this on toggle-off, when it
    /// disappears, and when the Settings window closes or reopens.
    func hide() {
        isShowing = false
        removeObservers()
        if let hudPanel {
            hudPanel.orderOut(nil)
            hudPanel.contentView = NSView()
        }
        if let translationPanel {
            translationPanel.orderOut(nil)
            translationPanel.contentView = NSView()
        }
    }

    // MARK: - Placement

    /// Recomputes both dummy frames from the store and applies the shared
    /// panel opacity. Called on reset, on anchor-picker changes, and live
    /// while size sliders drag. At show time `setVisible` uses the
    /// `fromShow` variant below instead.
    func applySettings(model: AppModel) {
        applySettings(model: model, fromShow: false, preserveHandlerFrames: false)
    }

    /// The store-change echo entry point, for the card's size-change
    /// handlers: applies the store like `applySettings`, except a panel
    /// still resting exactly where a write-back handler left it (with the
    /// store's size unchanged since) keeps that frame — recomputing
    /// through the placement clamp would snap a partly off-screen panel
    /// back inside on its own echo. Direct edits through the card (its
    /// sliders write new sizes, its picker and reset call
    /// `applySettings`) never match that shape and always apply.
    func applySettingsAfterStoreWrite(model: AppModel) {
        applySettings(model: model, fromShow: false, preserveHandlerFrames: true)
    }

    /// - Parameter fromShow: when true (the show path), both panels are
    ///   placed on the Settings window's screen captured at show time — a
    ///   hidden panel's own screen is stale or nil then. When false (the
    ///   card is mid-edit), each panel keeps the screen it rests on, so a
    ///   cross-display drag is not undone by a slider touch.
    /// - Parameter preserveHandlerFrames: when true (the store-change
    ///   echo path), a panel resting where a write-back handler left it
    ///   keeps that frame instead of being recomputed through the clamp.
    private func applySettings(
        model: AppModel, fromShow: Bool, preserveHandlerFrames: Bool
    ) {
        self.model = model
        guard let hudPanel, let translationPanel else { return }
        let settings = model.overlaySettings
        let hudVisibleFrame = fromShow
            ? showVisibleFrame
            : OverlayPresentation.editorVisibleFrame(
                panelScreen: hudPanel.screen?.visibleFrame, captured: showVisibleFrame
            )
        let translationVisibleFrame = fromShow
            ? showVisibleFrame
            : OverlayPresentation.editorVisibleFrame(
                panelScreen: translationPanel.screen?.visibleFrame, captured: showVisibleFrame
            )

        // Effective sizes cap at the display dimension less the margin
        // before anything is measured or pinned; the stored values are
        // never written by this capping, so a panel sized for a larger
        // display keeps its stored size for the real overlays.
        let sizes = effectiveSizes(
            settings: settings,
            hudVisibleFrame: hudVisibleFrame,
            translationVisibleFrame: translationVisibleFrame
        )

        let fittedHeight = fittedHUDHeight(
            width: sizes.hudWidth,
            screenHeight: hudVisibleFrame.height,
            settings: settings,
            panel: hudPanel
        )
        pinHUDPanel(hudPanel, fittedHeight: fittedHeight, maxWidth: CGFloat(sizes.hudMaxWidth))
        pinTranslationPanel(translationPanel, maxWidth: CGFloat(sizes.translationMaxWidth),
                            maxHeight: CGFloat(sizes.translationMaxHeight))

        let hudFrame = OverlayPlacement.frame(
            visibleFrame: hudVisibleFrame,
            size: CGSize(width: CGFloat(sizes.hudWidth), height: fittedHeight),
            anchor: settings.hudAnchor,
            offset: CGPoint(x: CGFloat(settings.hudOffsetX), y: CGFloat(settings.hudOffsetY))
        )
        let translationFrame = OverlayPlacement.frame(
            visibleFrame: translationVisibleFrame,
            size: CGSize(
                width: CGFloat(sizes.translationWidth),
                height: CGFloat(sizes.translationHeight)
            ),
            anchor: settings.translationAnchor,
            offset: CGPoint(
                x: CGFloat(settings.translationOffsetX),
                y: CGFloat(settings.translationOffsetY)
            )
        )

        applyComputedFrames(
            hudPanel: hudPanel, hudFrame: hudFrame,
            translationPanel: translationPanel, translationFrame: translationFrame,
            preserveHandlerFrames: preserveHandlerFrames
        )

        let opacity = OverlayPresentation.alpha(settings.panelOpacity)
        hudPanel.alphaValue = opacity
        translationPanel.alphaValue = opacity
    }

    // MARK: - Panels

    private func makeHUDPanel(settings: OverlaySettings) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 240),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        configure(panel)
        hudPanel = panel
        installHUDContent(in: panel, settings: settings)
        return panel
    }

    private func makeTranslationPanel(settings: OverlaySettings) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        configure(panel)
        // AppKit enforces the store ranges (capped at the show screen's
        // dimensions), so a resize cannot leave the store clamping the
        // frame back afterward. `showVisibleFrame` is captured in
        // `setVisible` before this panel is created.
        panel.minSize = NSSize(
            width: CGFloat(OverlaySettings.translationWidthRange.lowerBound),
            height: CGFloat(OverlaySettings.translationHeightRange.lowerBound)
        )
        pinTranslationPanel(
            panel,
            maxWidth: CGFloat(
                OverlaySettings.cappedRange(
                    OverlaySettings.translationWidthRange,
                    displayDimension: Double(showVisibleFrame.width)
                ).upperBound
            ),
            maxHeight: CGFloat(
                OverlaySettings.cappedRange(
                    OverlaySettings.translationHeightRange,
                    displayDimension: Double(showVisibleFrame.height)
                ).upperBound
            )
        )
        translationPanel = panel
        installTranslationContent(in: panel, settings: settings)
        return panel
    }

    /// Shared dummy configuration: floating and non-activating like the
    /// real overlays, but pinned to the Settings Space and always
    /// movable/resizable (there is no lock state to honor).
    private func configure(_ panel: NSPanel) {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false
    }

    private func installHUDContent(in panel: NSPanel, settings: OverlaySettings) {
        panel.contentView = OverlayDummyHostingView(
            rootView: OverlayDummyHUDSampleView(settings: settings, panel: panel)
        )
    }

    private func installTranslationContent(in panel: NSPanel, settings: OverlaySettings) {
        panel.contentView = OverlayDummyHostingView(
            rootView: OverlayDummyTranslationSampleView(settings: settings, panel: panel)
        )
    }

    // MARK: - Write-back observers

    /// Move/resize observers for the two panels, registered only while
    /// shown (removed on hide) so a hidden dummy never writes the store.
    private func registerObserversIfNeeded() {
        guard observerTokens.isEmpty, let hudPanel, let translationPanel else { return }
        let center = NotificationCenter.default
        observerTokens.append(center.addObserver(
            forName: NSWindow.didMoveNotification, object: hudPanel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMove(isHUD: true)
            }
        })
        observerTokens.append(center.addObserver(
            forName: NSWindow.didResizeNotification, object: hudPanel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleResize(isHUD: true)
            }
        })
        observerTokens.append(center.addObserver(
            forName: NSWindow.didMoveNotification, object: translationPanel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMove(isHUD: false)
            }
        })
        observerTokens.append(center.addObserver(
            forName: NSWindow.didResizeNotification, object: translationPanel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleResize(isHUD: false)
            }
        })
    }

    private func removeObservers() {
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        observerTokens.removeAll()
    }

    /// A user drag coming to rest: the panel's new anchor is the one
    /// whose implied offset is smallest, with that offset stored. The
    /// size is written too, not just the anchor:
    /// on an origin-moving resize AppKit may deliver the move before the
    /// paired resize, and refreshing the handled frame here would then
    /// swallow the resize handler's size write. Writing the full frame
    /// state from either handler makes delivery order irrelevant (a pure
    /// move writes the unchanged size back) — except a panel resting at
    /// its display-capped size while the stored size sits above the cap:
    /// that live size is the cap's doing, not the user's, so the size
    /// write is skipped and the stored size survives the drag. A genuine
    /// resize departs from the cap and still writes, here or in the
    /// resize handler. The cap is read on the panel's post-drag screen,
    /// so a cross-display drag of a capped panel can still adopt the
    /// previous screen's cap — bounded to that effective size, and the
    /// size-change echo re-pins on the new screen.
    private func handleMove(isHUD: Bool) {
        guard isShowing, let model else { return }
        let settings = model.overlaySettings
        if isHUD {
            guard let hudPanel, !framesMatch(hudPanel.frame, lastHandledHUDFrame) else { return }
            let visibleFrame = hudPanel.screen?.visibleFrame ?? showVisibleFrame
            writeBackAnchorAndOffset(
                frame: hudPanel.frame, visibleFrame: visibleFrame,
                isHUD: true, settings: settings
            )
            let cap = cappedUpperBound(
                OverlaySettings.hudWidthRange, dimension: Double(visibleFrame.width)
            )
            if shouldWriteSize(stored: settings.hudWidth, live: Double(hudPanel.frame.width), cap: cap) {
                settings.hudWidth = Double(hudPanel.frame.width)
            }
            lastHandledHUDFrame = hudPanel.frame
        } else {
            guard let translationPanel,
                  !framesMatch(translationPanel.frame, lastHandledTranslationFrame)
            else { return }
            let visibleFrame = translationPanel.screen?.visibleFrame ?? showVisibleFrame
            writeBackAnchorAndOffset(
                frame: translationPanel.frame, visibleFrame: visibleFrame,
                isHUD: false, settings: settings
            )
            let cappedWidth = cappedUpperBound(
                OverlaySettings.translationWidthRange, dimension: Double(visibleFrame.width)
            )
            let cappedHeight = cappedUpperBound(
                OverlaySettings.translationHeightRange, dimension: Double(visibleFrame.height)
            )
            if shouldWriteSize(
                stored: settings.translationWidth,
                live: Double(translationPanel.frame.width), cap: cappedWidth
            ) {
                settings.translationWidth = Double(translationPanel.frame.width)
            }
            if shouldWriteSize(
                stored: settings.translationHeight,
                live: Double(translationPanel.frame.height), cap: cappedHeight
            ) {
                settings.translationHeight = Double(translationPanel.frame.height)
            }
            lastHandledTranslationFrame = translationPanel.frame
        }
    }

    /// A user resize: write the new size (the HUD only its width — its
    /// height stays pinned), then re-pin the HUD height for the new width.
    /// The frame itself is left alone here; the size write reaches the
    /// card's change handler, whose `applySettings` recomputes placement
    /// from the store — landing back on this live frame because the
    /// anchor was just written from it (modulo clamping) — and leaves
    /// any panel whose frame is unchanged untouched. The translation
    /// size writes use the same per-axis capped-resting skip as the
    /// move handler, so a single-edge resize cannot clobber the
    /// untouched axis's above-cap stored size.
    private func handleResize(isHUD: Bool) {
        guard isShowing, let model else { return }
        let settings = model.overlaySettings
        if isHUD {
            guard let hudPanel, !framesMatch(hudPanel.frame, lastHandledHUDFrame) else { return }
            let visibleFrame = hudPanel.screen?.visibleFrame ?? showVisibleFrame
            writeBackAnchorAndOffset(
                frame: hudPanel.frame, visibleFrame: visibleFrame,
                isHUD: true, settings: settings
            )
            settings.hudWidth = Double(hudPanel.frame.width)
            let fittedHeight = fittedHUDHeight(
                width: settings.hudWidth,
                screenHeight: visibleFrame.height,
                settings: settings,
                panel: hudPanel
            )
            let cappedWidth = cappedUpperBound(
                OverlaySettings.hudWidthRange, dimension: Double(visibleFrame.width)
            )
            pinHUDPanel(hudPanel, fittedHeight: fittedHeight, maxWidth: CGFloat(cappedWidth))
            lastHandledHUDFrame = hudPanel.frame
        } else {
            guard let translationPanel,
                  !framesMatch(translationPanel.frame, lastHandledTranslationFrame)
            else { return }
            let visibleFrame = translationPanel.screen?.visibleFrame ?? showVisibleFrame
            writeBackAnchorAndOffset(
                frame: translationPanel.frame,
                visibleFrame: visibleFrame,
                isHUD: false,
                settings: settings
            )
            let cappedWidth = cappedUpperBound(
                OverlaySettings.translationWidthRange, dimension: Double(visibleFrame.width)
            )
            let cappedHeight = cappedUpperBound(
                OverlaySettings.translationHeightRange, dimension: Double(visibleFrame.height)
            )
            if shouldWriteSize(
                stored: settings.translationWidth,
                live: Double(translationPanel.frame.width), cap: cappedWidth
            ) {
                settings.translationWidth = Double(translationPanel.frame.width)
            }
            if shouldWriteSize(
                stored: settings.translationHeight,
                live: Double(translationPanel.frame.height), cap: cappedHeight
            ) {
                settings.translationHeight = Double(translationPanel.frame.height)
            }
            pinTranslationPanel(
                translationPanel, maxWidth: CGFloat(cappedWidth), maxHeight: CGFloat(cappedHeight)
            )
            lastHandledTranslationFrame = translationPanel.frame
        }
    }

    /// Stores the smallest-implied-offset anchor and offset for a resting
    /// frame. Resize writes the anchor too, not just moves: the size write
    /// triggers an `applySettings` that recomputes the frame from the
    /// store, and a stale offset would snap the origin back against the
    /// user's drag.
    private func writeBackAnchorAndOffset(
        frame: CGRect, visibleFrame: CGRect, isHUD: Bool, settings: OverlaySettings
    ) {
        let result = OverlayPlacement.anchorAndOffset(frame: frame, visibleFrame: visibleFrame)
        if isHUD {
            settings.hudAnchor = result.anchor
            settings.hudOffsetX = Double(result.offset.x)
            settings.hudOffsetY = Double(result.offset.y)
        } else {
            settings.translationAnchor = result.anchor
            settings.translationOffsetX = Double(result.offset.x)
            settings.translationOffsetY = Double(result.offset.y)
        }
    }
}

/// Display-capped effective sizes for one dummy placement pass: the HUD
/// width plus both panels' capped maximums and the translation panel's
/// effective size.
private struct OverlayDummyEffectiveSizes {
    let hudWidth: Double
    let hudMaxWidth: Double
    let translationWidth: Double
    let translationMaxWidth: Double
    let translationHeight: Double
    let translationMaxHeight: Double
}

// MARK: - Panel size pinning and frame matching

private extension OverlayDummyWindowController {
    /// The store sizes capped at each panel's visible-frame dimension
    /// less the margin, with the capped maximums alongside for pinning.
    func effectiveSizes(
        settings: OverlaySettings, hudVisibleFrame: CGRect, translationVisibleFrame: CGRect
    ) -> OverlayDummyEffectiveSizes {
        let hudMaxWidth = OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: Double(hudVisibleFrame.width)
        ).upperBound
        let translationMaxWidth = OverlaySettings.cappedRange(
            OverlaySettings.translationWidthRange,
            displayDimension: Double(translationVisibleFrame.width)
        ).upperBound
        let translationMaxHeight = OverlaySettings.cappedRange(
            OverlaySettings.translationHeightRange,
            displayDimension: Double(translationVisibleFrame.height)
        ).upperBound
        return OverlayDummyEffectiveSizes(
            hudWidth: min(settings.hudWidth, hudMaxWidth),
            hudMaxWidth: hudMaxWidth,
            translationWidth: min(settings.translationWidth, translationMaxWidth),
            translationMaxWidth: translationMaxWidth,
            translationHeight: min(settings.translationHeight, translationMaxHeight),
            translationMaxHeight: translationMaxHeight
        )
    }

    /// The display-capped upper bound of `range` for one dimension.
    func cappedUpperBound(_ range: ClosedRange<Double>, dimension: Double) -> Double {
        OverlaySettings.cappedRange(range, displayDimension: dimension).upperBound
    }

    /// Whether a live panel dimension may be written back to the store:
    /// false only when the dimension rests at its display cap while the
    /// stored value sits above the cap — that dimension is the cap's
    /// rendering, not a user resize, so the stored value survives. The
    /// cap is evaluated on the panel's current screen; a cross-display
    /// drag can still adopt the previous screen's cap (bounded, and the
    /// size-change echo re-pins on the new screen).
    func shouldWriteSize(stored: Double, live: Double, cap: Double) -> Bool {
        !(stored > cap && abs(live - cap) <= 0.5)
    }

    /// The HUD dummy's height is not user-editable, so the panel pins its
    /// height to the sample's fitted height at the current width (min and
    /// max both): AppKit then allows the horizontal resize that drives
    /// the width write-back but blocks any vertical resize. The width
    /// maximum is the display-capped upper bound; the minimum stays at
    /// the range's lower bound.
    func pinHUDPanel(_ panel: NSPanel, fittedHeight: CGFloat, maxWidth: CGFloat) {
        panel.minSize = NSSize(
            width: CGFloat(OverlaySettings.hudWidthRange.lowerBound), height: fittedHeight
        )
        panel.maxSize = NSSize(width: maxWidth, height: fittedHeight)
    }

    /// Caps the translation dummy's resize at the display-capped
    /// maximums. Only the maximum changes here; the minimum stays at the
    /// ranges' lower bounds, set at panel creation.
    func pinTranslationPanel(_ panel: NSPanel, maxWidth: CGFloat, maxHeight: CGFloat) {
        panel.maxSize = NSSize(width: maxWidth, height: maxHeight)
    }

    /// Offscreen fitted height for the HUD sample at `width`, capped at
    /// the screen height — the same measure-host approach the real HUD
    /// uses to grow its window around wrapped text.
    func fittedHUDHeight(
        width: Double, screenHeight: CGFloat, settings: OverlaySettings, panel: NSPanel
    ) -> CGFloat {
        let targetWidth = CGFloat(width)
        let host: NSHostingView<OverlayDummyHUDSampleView>
        if let existing = hudMeasureHost, existing.rootView.fixedWidth == targetWidth {
            host = existing
        } else {
            let sample = OverlayDummyHUDSampleView(
                settings: settings, panel: panel, fixedWidth: targetWidth
            )
            if let existing = hudMeasureHost {
                existing.rootView = sample
                host = existing
            } else {
                host = NSHostingView(rootView: sample)
                hudMeasureHost = host
            }
        }
        let ideal = host.fittingSize.height
        guard ideal.isFinite, ideal > 0 else { return min(240, screenHeight) }
        return min(ideal, screenHeight)
    }

    /// Whether two sizes agree within half a point on both components —
    /// the size half of recognizing a store echo (a slider tick changes
    /// the computed size, a handler echo does not).
    func sizesMatch(_ size: CGSize, _ other: CGSize) -> Bool {
        let epsilon: CGFloat = 0.5
        return abs(size.width - other.width) <= epsilon
            && abs(size.height - other.height) <= epsilon
    }

    /// Whether two frames agree within half a point on every component —
    /// the epsilon for recognizing the last handled frame: a programmatic
    /// placement's echo, or a panel `applySettings` would not move.
    func framesMatch(_ frame: CGRect, _ applied: CGRect?) -> Bool {
        guard let applied else { return false }
        let epsilon: CGFloat = 0.5
        return abs(frame.origin.x - applied.origin.x) <= epsilon
            && abs(frame.origin.y - applied.origin.y) <= epsilon
            && abs(frame.width - applied.width) <= epsilon
            && abs(frame.height - applied.height) <= epsilon
    }
}

/// Hosting view for a dummy panel: background clicks drag the window,
/// clicks within 5pt of an edge stay with AppKit so the borders keep
/// resizing. Dummies have no lock state and no click-through, so there is
/// no locked guard — the drag is unconditional, minus the resize border.
private final class OverlayDummyHostingView<Content: View>: NSHostingView<Content> {
    override func mouseDown(with event: NSEvent) {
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

// MARK: - Sample content

/// Decorative stand-in for the subtitle HUD: one Japanese line over one
/// English line behind the same card chrome the real HUD wears, with a
/// non-interactive header cluster so the whole card drags. The padlock
/// and stroke follow the HUD's locked-by-default setting live, so the
/// toggle's effect is visible before the real HUD ever shows.
private struct OverlayDummyHUDSampleView: View {
    let settings: OverlaySettings
    let panel: NSPanel

    /// Set on offscreen measurement copies: fixes the layout width so the
    /// fitted height reflects the sample wrapped at the real panel width.
    var fixedWidth: CGFloat?

    private var simulatedLocked: Bool {
        settings.hudLockedByDefault
    }

    var body: some View {
        if let fixedWidth {
            sampleContent.frame(width: fixedWidth, alignment: .topLeading)
        } else {
            sampleContent
        }
    }

    private var sampleContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("こんにちは、世界。")
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Text("Hello, world.")
                .font(.system(size: 13))
                .foregroundStyle(.teal)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .cardSurface(
            radius: 12,
            fill: .black.opacity(settings.backgroundOpacity),
            stroke: .white.opacity(simulatedLocked ? 0.08 : 0.35)
        )
        .frame(minWidth: 360, minHeight: 170)
        .overlay(alignment: .topTrailing) { headerCluster }
        .onChange(of: settings.panelOpacity) { _, newValue in
            panel.alphaValue = OverlayPresentation.alpha(newValue)
        }
    }

    /// Top-trailing cluster mirroring the real HUD's header (24pt buttons,
    /// 6pt spacing and padding), drawn but never hit-tested so drags pass
    /// through to the card.
    private var headerCluster: some View {
        HStack(alignment: .top, spacing: 6) {
            headerGlyph(simulatedLocked ? "lock.fill" : "lock.open.fill")
            VStack(spacing: 6) {
                headerGlyph("xmark")
                headerGlyph("translate")
            }
        }
        .padding(6)
        .allowsHitTesting(false)
    }

    private func headerGlyph(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
    }
}

/// Decorative stand-in for the translation overlay: three timestamped
/// Japanese/English pairs behind the same card chrome the real overlay
/// wears. Same contract as the HUD sample — the padlock and stroke follow
/// the translation panel's locked-by-default setting live.
private struct OverlayDummyTranslationSampleView: View {
    let settings: OverlaySettings
    let panel: NSPanel

    /// One sample row: timestamp, Japanese source, English translation.
    private struct SampleRow {
        let timestamp: String
        let japanese: String
        let english: String
    }

    private static let rows: [SampleRow] = [
        SampleRow(timestamp: "9:00", japanese: "おはようございます。", english: "Good morning."),
        SampleRow(
            timestamp: "9:01", japanese: "今日は良い天気ですね。",
            english: "It's nice weather today."
        ),
        SampleRow(
            timestamp: "9:02", japanese: "ありがとうございます。",
            english: "Thank you very much."
        )
    ]

    private var simulatedLocked: Bool {
        settings.translationLockedByDefault
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.rows.indices, id: \.self) { index in
                sampleRow(Self.rows[index])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .cardSurface(
            radius: 12,
            fill: .black.opacity(settings.backgroundOpacity),
            stroke: .white.opacity(simulatedLocked ? 0.08 : 0.35)
        )
        .frame(minWidth: 280, minHeight: 200)
        .overlay(alignment: .topTrailing) { headerCluster }
        .onChange(of: settings.panelOpacity) { _, newValue in
            panel.alphaValue = OverlayPresentation.alpha(newValue)
        }
    }

    private func sampleRow(_ row: SampleRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.timestamp)
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.45))
            Text(row.japanese)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Text(row.english)
                .font(.system(size: 13))
                .foregroundStyle(.teal)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Top-trailing cluster mirroring the real overlay's header (24pt
    /// buttons, 6pt spacing and padding), drawn but never hit-tested.
    private var headerCluster: some View {
        HStack(alignment: .top, spacing: 6) {
            headerGlyph(simulatedLocked ? "lock.fill" : "lock.open.fill")
            headerGlyph("xmark")
        }
        .padding(6)
        .allowsHitTesting(false)
    }

    private func headerGlyph(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
    }
}

extension OverlayDummyWindowController {
    /// Only touch panels whose placement actually changes: a resize
    /// echo recomputes the panel being dragged back to (near-)its live
    /// frame and must leave the other panel's frame alone. On the echo
    /// path a panel still resting at its handler-written frame (store
    /// size unchanged since, so a slider tick — which changes the size
    /// — never matches this shape) keeps that frame even when the
    /// clamped recompute would move it.
    func applyComputedFrames(
        hudPanel: NSPanel, hudFrame: CGRect,
        translationPanel: NSPanel, translationFrame: CGRect,
        preserveHandlerFrames: Bool
    ) {
        let preserveHUD = preserveHandlerFrames
            && framesMatch(hudPanel.frame, lastHandledHUDFrame)
            && sizesMatch(hudPanel.frame.size, hudFrame.size)
        if !preserveHUD {
            if !framesMatch(hudPanel.frame, hudFrame) {
                hudPanel.setFrame(hudFrame, display: true, animate: false)
            }
            lastHandledHUDFrame = hudFrame
        }
        let preserveTranslation = preserveHandlerFrames
            && framesMatch(translationPanel.frame, lastHandledTranslationFrame)
            && sizesMatch(translationPanel.frame.size, translationFrame.size)
        if !preserveTranslation {
            if !framesMatch(translationPanel.frame, translationFrame) {
                translationPanel.setFrame(translationFrame, display: true, animate: false)
            }
            lastHandledTranslationFrame = translationFrame
        }
    }
}
