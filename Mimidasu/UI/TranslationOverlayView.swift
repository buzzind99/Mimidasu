import SwiftUI

/// Translation-only overlay content: a scrollable, bottom-pinned list of
/// every finalized translation (timestamp + EN text), hosted by
/// `TranslationOverlayHostingView` inside `TranslationOverlayPanel`
/// (TranslationOverlayWindow.swift). Scroll behavior mirrors
/// `TranscriptView` via the shared `PinnedScrollModel`.
struct TranslationOverlayView: View {
    var model: AppModel
    @ObservedObject var panel: TranslationOverlayPanel
    @AppStorage(UIScale.storageKey) private var uiScale = UIScale.default

    static let topAnchorID = "translation-overlay-top-anchor"
    static let bottomAnchorID = "translation-overlay-bottom-anchor"

    /// Scroll state held out of the body, same split as the transcript:
    /// per-tick geometry writes land on the model, never on this view's
    /// graph.
    @State private var scroll = PinnedScrollModel(
        topAnchorID: TranslationOverlayView.topAnchorID,
        bottomAnchorID: TranslationOverlayView.bottomAnchorID
    )

    var body: some View {
        // One filter per body pass: the empty state and the list read the
        // same snapshot, and every landing re-runs this body while visible.
        let entries = translatedEntries
        return ScrollViewReader { proxy in
            List {
                Color.clear
                    .frame(height: 1)
                    .id(Self.topAnchorID)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                if entries.isEmpty {
                    emptyState
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                ForEach(entries) { entry in
                    row(for: entry)
                        .id(entry.id)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                Color.clear
                    .frame(height: 1)
                    .padding(.bottom, 2)
                    .id(Self.bottomAnchorID)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .padding(.top, 20)
            // The bottom marker row is 1pt tall; without this List
            // enforces a minimum row height that would keep it from
            // sitting flush.
            .environment(\.defaultMinListRowHeight, 1)
            .onScrollGeometryChange(for: TranscriptScrollPin.Snapshot.self) { geometry in
                TranscriptScrollPin.Snapshot(
                    offsetY: geometry.contentOffset.y,
                    contentHeight: geometry.contentSize.height,
                    containerHeight: geometry.containerSize.height,
                    insetTop: geometry.contentInsets.top,
                    insetBottom: geometry.contentInsets.bottom
                )
            } action: { old, new in
                scroll.handle(old: old, new: new, proxy: proxy)
            }
            .onChange(of: model.pane.entriesRevision) { _, _ in
                // A new sentence finalized.
                scroll.reAnchor(proxy)
            }
            .onChange(of: model.pane.landingRevision) { _, _ in
                // A translation landed: the row joins the list, so the
                // content grew under the viewport.
                scroll.reAnchor(proxy)
            }
            .onChange(of: uiScale) { _, _ in
                // Scaling resizes every row; re-anchor if pinned.
                scroll.reAnchor(proxy)
            }
            .onAppear {
                // List has no `.initialOffset` anchor (ScrollView-only);
                // start pinned at the newest translation.
                scroll.reAnchor(proxy)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .cardSurface(
                radius: 12,
                fill: .black.opacity(model.overlaySettings.backgroundOpacity),
                stroke: .white.opacity(panel.locked ? 0.08 : 0.35)
            )
            .frame(minWidth: 280, minHeight: 200)
            .overlay(alignment: .topTrailing) { headerButtons }
            .overlay(alignment: .trailing) {
                jumpButtons(proxy: proxy)
                    .padding(.trailing, 10)
            }
            .onChange(of: model.overlaySettings.panelOpacity) { _, newPanelOpacity in
                panel.alphaValue = OverlayPresentation.alpha(newPanelOpacity)
            }
        }
    }

    /// Translated entries only; finalized-but-untranslated sentences never
    /// enter the list (each row's text lands with its translation). Reads the
    /// landing-inclusive rows: a landing adds a row here without changing the
    /// transcript's structure.
    private var translatedEntries: [SessionEntry] {
        model.pane.entriesIncludingLandings.filter { entry in entry.joinedTranslations != nil }
    }

    private var emptyState: some View {
        Text("Waiting for the first translation…")
            .font(.system(size: 13 * uiScale.factor))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    /// End-of-scroll jump buttons, styled like the HUD's history chevrons:
    /// bare bold double-chevron glyphs, trailing edge, vertically centered.
    /// Visibility rides the same `PinnedScrollModel` signals the
    /// transcript's floating buttons use.
    private func jumpButtons(proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 2) {
            jumpButton(
                icon: "chevron.up.2",
                visible: scroll.showUpButton,
                help: "Jump to oldest"
            ) {
                scroll.unpinAndScrollToTop(proxy)
            }
            jumpButton(
                icon: "chevron.down.2",
                visible: scroll.showDownButton,
                help: "Jump to newest"
            ) {
                scroll.repinAndChase(proxy)
            }
        }
    }

    private func jumpButton(
        icon: String, visible: Bool, help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .animation(.easeOut(duration: 0.18), value: visible)
        .help(help)
    }

    private func row(for entry: SessionEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.startTimestamp)
                .font(ScaledFont.caption(uiScale.factor).monospacedDigit())
                .foregroundStyle(Theme.hudTimestamp)
            if let en = entry.joinedTranslations {
                Text(en)
                    .font(.system(size: 13 * uiScale.factor))
                    .foregroundStyle(.teal)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.top, 12)
    }

    /// Top-trailing cluster: padlock beside a trailing column of the close
    /// button over the subtitle-overlay toggle.
    /// `TranslationOverlayHostingView.buttonRegion` mirrors this cluster so
    /// all three stay clickable while locked.
    private var headerButtons: some View {
        HStack(alignment: .top, spacing: 6) {
            padlockButton
            VStack(spacing: 6) {
                closeButton
                subtitleOverlayButton
            }
        }
        .padding(6)
    }

    /// Shows/hides the floating subtitle overlay; tinted with the accent
    /// color while the HUD is on screen.
    private var subtitleOverlayButton: some View {
        Button {
            model.toggleHUD()
        } label: {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 10))
                .foregroundStyle(model.hudVisible ? Theme.accentPink : .secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show or hide the subtitle overlay")
    }

    private var padlockButton: some View {
        Button {
            panel.locked.toggle()
        } label: {
            Image(systemName: panel.locked ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
            panel.locked
                ? "Unlock to move/resize (overlay is click-through when locked)"
                : "Lock (click-through)"
        )
    }

    private var closeButton: some View {
        Button {
            model.hideTranslationOverlay()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Hide translation overlay")
    }
}
