import SwiftUI

/// One trailing button in an overlay header cluster: its icon, glyph
/// weight, tint, help, and action. The close button is the first entry
/// at every real site; the second entry is the companion-overlay toggle.
struct OverlayHeaderButton {
    let icon: String
    var weight: Font.Weight?
    let tint: Color
    let help: String
    let action: () -> Void
}

/// The floating overlays' top-trailing header cluster: the padlock
/// beside a trailing column of buttons, 6pt spacing and padding. The
/// hosting views' unlock region mirrors this cluster so every button
/// stays clickable while locked. The padlock's locked-state help names
/// the surface ("HUD is click-through" vs "overlay is click-through");
/// the unlocked help is shared. With `interactive = false` the cluster
/// renders bare glyphs — the settings editor's dummy samples, which
/// draw the header but never hit-test it, so drags pass through to the
/// card.
struct OverlayHeaderButtons: View {
    let locked: Bool
    let onToggleLock: () -> Void
    /// The padlock's help while locked.
    let lockedHelp: String
    let trailing: [OverlayHeaderButton]
    var interactive = true

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            padlockButton
            VStack(spacing: 6) {
                ForEach(trailing.indices, id: \.self) { index in
                    trailingButton(trailing[index])
                }
            }
        }
        .padding(6)
    }

    @ViewBuilder
    private var padlockButton: some View {
        if interactive {
            Button {
                onToggleLock()
            } label: {
                Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // pointerStyle only applies on hover-tracking views; bare
            // plain-style buttons need this no-op onHover to activate it.
            .onHover { _ in }
            .pointerStyle(.link)
            .accessibilityLabel(locked ? lockedHelp : "Lock (click-through)")
            .help(locked ? lockedHelp : "Lock (click-through)")
        } else {
            Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func trailingButton(_ button: OverlayHeaderButton) -> some View {
        if interactive {
            Button {
                button.action()
            } label: {
                Image(systemName: button.icon)
                    .font(.system(size: 10, weight: button.weight ?? .regular))
                    .foregroundStyle(button.tint)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // pointerStyle needs hover tracking (see padlock button above).
            .onHover { _ in }
            .pointerStyle(.link)
            .accessibilityLabel(button.help)
            .help(button.help)
        } else {
            Image(systemName: button.icon)
                .font(.system(size: 10, weight: button.weight ?? .regular))
                .foregroundStyle(button.tint)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// The floating overlays' card surface: a translucent black fill at
    /// the background opacity, stroked faintly while locked (the panel
    /// is click-through, so the chrome recedes) and stronger while
    /// interactive. The panel-opacity change applies the panel alpha,
    /// so an opacity slider tick lands live on a shown panel.
    func overlayCardSurface(
        locked: Bool,
        backgroundOpacity: Double,
        panelOpacity: Double,
        onPanelOpacityChange: @escaping (Double) -> Void
    ) -> some View {
        cardSurface(
            radius: 12,
            fill: Color.black.opacity(backgroundOpacity),
            stroke: Color.white.opacity(locked ? 0.08 : 0.35)
        )
        .onChange(of: panelOpacity) { _, newValue in
            onPanelOpacityChange(newValue)
        }
    }

    /// The pinned scrolling lists' row chrome: no insets (or the
    /// caller's), no separator, clear background — every row of the
    /// transcript and the translation overlay wears it.
    func pinnedListRow(insets: EdgeInsets = EdgeInsets()) -> some View {
        listRowInsets(insets)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// The 1pt clear anchor row a pinned list scrolls to: identified by
/// `id`, with the caller's top/bottom padding breathing room around it.
struct PinnedListAnchorRow: View {
    let id: String
    var topPadding: CGFloat = 0
    var bottomPadding: CGFloat = 0

    var body: some View {
        Color.clear
            .frame(height: 1)
            .padding(.top, topPadding)
            .padding(.bottom, bottomPadding)
            .id(id)
            .pinnedListRow()
    }
}
