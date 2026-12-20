import SwiftUI

/// Translation-only overlay content: a scrollable, bottom-pinned list of
/// every finalized translation (timestamp + EN text), hosted by
/// `TranslationOverlayHostingView` (TranslationOverlayWindow.swift)
/// inside `TranslationOverlayPanel` (OverlayPanel.swift). Scroll behavior mirrors
/// `TranscriptView` via the shared `PinnedScrollModel`.
struct TranslationOverlayView: View {
    var model: AppModel
    @ObservedObject var panel: TranslationOverlayPanel
    @AppStorage(UIScale.storageKey) private var uiScale = AppStorageDefaults.uiScale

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
        let entries = model.translatedEntries
        return ScrollViewReader { proxy in
            List {
                PinnedListAnchorRow(id: Self.topAnchorID)
                if entries.isEmpty {
                    emptyState
                        .pinnedListRow()
                }
                ForEach(entries) { entry in
                    row(for: entry)
                        .id(entry.id)
                        .pinnedListRow()
                }
                PinnedListAnchorRow(id: Self.bottomAnchorID, bottomPadding: 2)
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
            .overlayCardSurface(
                locked: panel.locked,
                backgroundOpacity: model.overlaySettings.backgroundOpacity,
                panelOpacity: model.overlaySettings.panelOpacity
            ) { newPanelOpacity in
                panel.alphaValue = OverlayPresentation.alpha(newPanelOpacity)
            }
            .frame(minWidth: 280, minHeight: 200)
            .overlay(alignment: .topTrailing) { headerButtons }
            .overlay(alignment: .trailing) {
                jumpButtons(proxy: proxy)
                    .padding(.trailing, 10)
            }
        }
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
        .onHover { _ in }
        .pointerStyle(visible ? .link : nil)
        // Ghosting does not remove a button from the accessibility tree or
        // Tab focus; a hidden control must not be announced or activatable.
        .disabled(!visible)
        .accessibilityHidden(!visible)
        .accessibilityLabel(help)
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
    /// button over the subtitle-overlay toggle (tinted with the accent
    /// color while the HUD is on screen). The hosting view's unlock
    /// region mirrors this cluster so all three stay clickable while
    /// locked.
    private var headerButtons: some View {
        OverlayHeaderButtons(
            locked: panel.locked,
            onToggleLock: { panel.locked.toggle() },
            lockedHelp: "Unlock to move/resize (overlay is click-through when locked)",
            trailing: [
                OverlayHeaderButton(
                    icon: "xmark", weight: .semibold, tint: .secondary,
                    help: "Hide translation overlay",
                    action: { model.hideTranslationOverlay() }
                ),
                OverlayHeaderButton(
                    icon: "rectangle.on.rectangle", weight: nil,
                    tint: model.hudVisible ? Theme.accentPink : .secondary,
                    help: "Show or hide the subtitle overlay",
                    action: { model.toggleHUD() }
                )
            ]
        )
    }
}
