import AppKit
import SwiftUI

@main
struct MimidasuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        appDelegate.observeOverlayVisibility()
    }

    var body: some Scene {
        WindowGroup("Mimidasu") {
            ContentView(
                model: appDelegate.model,
                live: appDelegate.model.live,
                latency: appDelegate.model.latency
            )
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 700, height: 880)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Copy Transcript") {
                    appDelegate.model.copyTranscript()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!appDelegate.model.isExportable)
            }
        }

        Settings {
            SettingsView(model: appDelegate.model)
        }
        .windowStyle(.hiddenTitleBar)

        // The reference panel: a two-mode window over the same dictionary the
        // rest of the app reads, not a preferences modal — so unlike Settings
        // it does not dismiss on an outside click (see the resign-key observer
        // in `AppDelegate`). `.windowStyle(.hiddenTitleBar)` is
        // honored by this scene, and the view supplies its own header band in
        // place of a title bar. No `defaultSize`: the view fixes its own
        // frame, so `.contentSize` makes the window exactly that.
        Window(ReferenceWindow.title, id: ReferenceWindow.sceneID) {
            ReferenceWindowView(model: appDelegate.model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        // The archive window: a separate scene over the store's sessions, so
        // it can sit beside the transcript while a session runs. The view
        // fixes its own frame and supplies its own header band in place of
        // the hidden title bar.
        Window(ArchiveWindow.title, id: ArchiveWindow.sceneID) {
            ArchiveWindowView(model: appDelegate.model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}

/// Bridges AppKit (HUD panel) and the quit-time teardown handshake. Owns the
/// process-lifetime `AppModel`: a single instance by construction, so the
/// panels and scenes all observe the same model no matter how SwiftUI
/// re-initializes the `App` struct.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let hud = HUDWindowController.shared
    let translationOverlay = TranslationOverlayWindowController.shared
    let translationSessionPanel = TranslationSessionPanelController.shared

    private var hudVisibilityTask: Task<Void, Never>?
    private var overlayVisibilityTask: Task<Void, Never>?

    /// Drives the overlay panels from `hudVisible` and
    /// `translationOverlayVisible` for the whole process lifetime. The
    /// flags' panel-borne mutation sites (the HUD's close and translate
    /// buttons, the translation overlay's close and subtitle buttons) sit
    /// on panels that outlive the main window, so the wiring cannot live
    /// in a scene's SwiftUI content.
    func observeOverlayVisibility() {
        // Only this delegate's own model may drive the panels onto the
        // screen. Test instances post the same notifications; their
        // visibility toggles must stay observable state, not real windows.
        let ownModel = model
        hudVisibilityTask = Task { [hud, ownModel] in
            for await notification in NotificationCenter.default.notifications(
                named: .mimidasuHUDVisibilityDidChange
            ) {
                guard let model = notification.object as? AppModel, model === ownModel
                else { continue }
                if model.hudVisible {
                    hud.bind(model: model, live: model.live)
                }
                hud.setVisible(model.hudVisible)
            }
        }
        overlayVisibilityTask = Task { [translationOverlay, ownModel] in
            for await notification in NotificationCenter.default.notifications(
                named: .mimidasuTranslationOverlayVisibilityDidChange
            ) {
                guard let model = notification.object as? AppModel, model === ownModel
                else { continue }
                if model.translationOverlayVisible {
                    translationOverlay.bind(model: model)
                }
                translationOverlay.setVisible(model.translationOverlayVisible)
            }
        }
    }

    /// Upper bound on quit-time teardown: whichever arrives first — the
    /// teardown-complete notification or this watchdog — releases the quit.
    /// Sums the known drain budgets (the constants below — finish's job
    /// drain, the translation tail, and close's shorter grace) plus margin
    /// for the deliberately unbounded synchronous flush decode; a
    /// pathologically hung C call still trips the watchdog, and the user can
    /// always force-quit.
    private static let teardownWatchdogInterval: TimeInterval =
        CrispASREngine.drainTimeout + CrispASREngine.closeDrainTimeout
            + SessionController.translationDrainTimeout + 5

    private var repliedToTerminate = false
    private var teardownWatchdog: Timer?
    private var teardownCompleteObserver: NSObjectProtocol?
    private var keyWindowObserver: NSObjectProtocol?
    private var referenceWindowObserver: NSObjectProtocol?
    private var auxiliaryCloseObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    /// The live reference and archive windows by title — each tracks instance
    /// identity so a refocus never re-centers it, only a fresh window does.
    private var auxiliaryWindows: [String: NSWindow] = [:]
    /// The live Settings window, if any — same instance-identity tracking: a
    /// sheet present/dismiss cycle re-keys the cached window without it being
    /// a fresh open.
    private weak var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The session panel is ordered here rather than at init: window
        // ordering is only guaranteed to be honored after launch completes.
        // The panel must outlive every window — with the Apple translation
        // session host in the main window's tree, closing that window
        // cancelled the translation run and stranded the queue's pending
        // sentences.
        translationSessionPanel.bind(model: model)
        observeSettingsWindow()
        observeAuxiliaryWindows()
    }

    /// The Settings window's AppKit-level chrome and dismiss behavior. A
    /// fresh instance keys on open; a click outside (resign key) closes it.
    private func observeSettingsWindow() {
        keyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let window,
                      SettingsWindowController.isSettingsWindow(window)
                else { return }
                // SwiftUI's Settings scene ignores
                // `.windowStyle(.hiddenTitleBar)`, so the chrome is hidden at
                // the AppKit level when the lazily-created window becomes key
                // on open. The guard reads the post-hide state, so repeat
                // keys skip the redundant application.
                if window.titleVisibility != .hidden {
                    self.hideTitleChrome(of: window)
                }
                // Same placement contract as the auxiliary observers below:
                // the window belongs to the main window's Space — stationary
                // (exempt from Mission Control rearrangement — deliberate
                // here, so Settings does not tile alongside the transcript;
                // the reference window deliberately does tile), allowed to
                // coexist with the fullscreen main window's Space, and moved
                // to the active Space when activated (the opener lives in the
                // main window, so that is always the main window's Space)
                // instead of reopening where it was last closed — set at the
                // AppKit level because SwiftUI exposes no scene modifier for
                // collection behavior.
                window.collectionBehavior = [.stationary, .fullScreenAuxiliary, .moveToActiveSpace]
                // A fresh instance opens centered; rekeying an open one (a
                // sheet present/dismiss cycle) never moves it.
                if self.settingsWindow !== window {
                    self.settingsWindow = window
                    window.center()
                }
            }
        }
        // Settings dismisses on any click outside it: losing key status is
        // exactly that — the click landed on the main window, the desktop, or
        // another app — so resign-key closes the window. A window with an
        // attached sheet is exempt: the only sheets this path can see are
        // Settings' own — the cloud-provider disclosure and the
        // dictionary-English notice — and closing the window the instant a
        // question appeared would be its own bug.
        //
        // The reference and archive windows are deliberately NOT on this
        // path: they hold the user's words — starred lookups and stored
        // sessions — so they stay up until closed explicitly.
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let window, window.isVisible, window.attachedSheet == nil,
                      SettingsWindowController.isSettingsWindow(window)
                else { return }
                window.performClose(nil)
            }
        }
    }

    /// The reference and archive windows belong to the main window's Space:
    /// they float over it (including fullscreen) and cannot be dragged to
    /// another Space. SwiftUI exposes no scene modifier for collection
    /// behavior, so it is set at the AppKit level on first key — the same
    /// bridge as the settings chrome-hiding. Title-matched per scene; each
    /// keeps its own instance cache. Unlike Settings, they are NOT
    /// stationary: `.stationary` exempts a window from Mission Control
    /// entirely, which left it sitting full-size and opaque over the dimmed
    /// backdrop while every other window receded into a tile.
    /// `fullScreenAuxiliary` still lets the window coexist with the
    /// fullscreen main window's Space; `moveToActiveSpace` still moves it to
    /// the active Space when activated (the opener lives in the main window,
    /// so that is always the main window's Space) instead of reopening where
    /// it was last closed. A fresh instance also opens centered; refocusing
    /// the open window never moves it.
    private func observeAuxiliaryWindows() {
        referenceWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.adoptAuxiliaryWindow(window)
            }
        }
        // The scenes cache their windows, so a reopen would restore the last
        // dragged spot. Centering on close resets it — the close and the move
        // land in the same tick, so no jump is visible.
        auxiliaryCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let window, window.title == ReferenceWindow.title
                    || window.title == ArchiveWindow.title
                    || SettingsWindowController.isSettingsWindow(window)
                else { return }
                window.center()
            }
        }
    }

    /// Applies the auxiliary placement contract to a freshly keyed reference
    /// or archive window; a no-op for every other window.
    private func adoptAuxiliaryWindow(_ window: NSWindow) {
        guard window.title == ReferenceWindow.title || window.title == ArchiveWindow.title
        else { return }
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        if auxiliaryWindows[window.title] !== window {
            auxiliaryWindows[window.title] = window
            window.center()
        }
    }

    private func hideTitleChrome(of window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        repliedToTerminate = false
        // `.common` mode: termination can land while the user is mid-gesture
        // (tracking mode), where a `.default`-mode timer would never fire.
        let interval = Self.teardownWatchdogInterval
        let watchdog = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.replyToTerminate() }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        teardownWatchdog = watchdog
        teardownCompleteObserver = NotificationCenter.default.addObserver(
            forName: .mimidasuTerminationTeardownComplete, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.replyToTerminate() }
        }
        // AppModel winds the session down (flush + translation tail), then
        // releases the warm ASR engine, then posts …TeardownComplete.
        NotificationCenter.default.post(name: .mimidasuAppWillTerminate, object: nil)
        return .terminateLater
    }

    private func replyToTerminate() {
        guard !repliedToTerminate else { return }
        repliedToTerminate = true
        teardownWatchdog?.invalidate()
        teardownWatchdog = nil
        if let observer = teardownCompleteObserver {
            NotificationCenter.default.removeObserver(observer)
            teardownCompleteObserver = nil
        }
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}
