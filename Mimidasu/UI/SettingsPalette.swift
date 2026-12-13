import SwiftUI

/// Settings-local adaptive palette: warm paper light appearance and sakura
/// dark appearance. Resolves through the drawing appearance,
/// which the Appearance setting drives via `.preferredColorScheme`.
enum Palette {
    // Surfaces
    static let window = SharedTokens.window
    static let headerBar = Theme.sidebar
    static let divider = SharedTokens.divider
    static let cardFill = SharedTokens.cardFill
    static let cardStroke = SharedTokens.cardStroke
    static let cardShadow = Color(
        light: NSColor(hex: 0x2A241E).withAlphaComponent(0.05), dark: .clear
    )
    static let fieldFill = Color(
        light: NSColor(hex: 0xF0EAE1), dark: NSColor.white.withAlphaComponent(0.05)
    )
    static let fieldStroke = Color(
        light: NSColor(hex: 0xE9E2D8), dark: NSColor.white.withAlphaComponent(0.09)
    )
    /// Settings tile fill. Dark density is deliberately stronger than
    /// `Theme.tileFill` (6% vs 4%): these tiles sit inside an elevated card,
    /// where a lighter wash would disappear.
    static let tileFill = Color(
        light: NSColor(hex: 0xF0EAE1), dark: NSColor.white.withAlphaComponent(0.06)
    )
    static let pillFill = Color(
        light: NSColor(hex: 0xF0EAE1), dark: NSColor.white.withAlphaComponent(0.08)
    )
    static let segmentTrack = Color(
        light: NSColor(hex: 0xF0EAE1), dark: NSColor.white.withAlphaComponent(0.07)
    )
    static let segmentFill = SharedTokens.accent

    /// Text
    static let primaryText = SharedTokens.primaryText
    /// Settings detail text. Dark density is deliberately stronger than
    /// `Theme.secondaryText` (60% vs 45%) for the settings hierarchy.
    static let secondaryText = Color(
        light: NSColor(hex: 0x8A8177), dark: NSColor.white.withAlphaComponent(0.6)
    )
    static let mutedText = Color(
        light: NSColor(hex: 0xB3A99C), dark: NSColor.white.withAlphaComponent(0.45)
    )
    static let label = Color(
        light: NSColor(hex: 0xB3A99C), dark: NSColor.white.withAlphaComponent(0.4)
    )

    // Accent
    static let accent = SharedTokens.accent
    static let accentViolet = SharedTokens.brandViolet
    static let engineText = Color(light: 0xFF6B5E, dark: 0x9FE8DF)
    static let statusGreen = SharedTokens.statusGreen
    static let statusRed = Color(light: 0xC21F30, dark: 0xFF8A93)
}

// MARK: - Shared card pieces

extension View {
    /// 1pt hairline between rows inside a settings card.
    func settingsDivider() -> some View {
        Rectangle().fill(Palette.divider).frame(height: 1)
    }

    /// Shared rounded field treatment for key/model text fields.
    func settingsFieldBackground() -> some View {
        background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Palette.fieldFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Palette.fieldStroke)
                )
        )
    }
}

/// Capsule action button used across the settings cards. The prominent
/// variant fills with the accent; hover highlights pink (a white wash on the
/// accent fill, a pink wash on neutral pills).
struct SettingsPill: View {
    let label: String
    var prominent = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : Palette.primaryText.opacity(0.75))
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(Capsule().fill(prominent ? Palette.accent : Palette.pillFill))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .hoverHighlight(
            Capsule(), isEnabled: isEnabled,
            tint: prominent ? .white : Palette.accent, opacity: prominent ? 0.15 : 0.12
        )
        .settingsLinkCursor(isEnabled: isEnabled)
    }
}

/// The link cursor for interactive settings controls, only while
/// `isEnabled`: a disabled control must never offer the pointing hand.
/// The no-op `onHover` activates `pointerStyle` on hover-tracking views
/// (bare plain-style buttons need it).
private struct SettingsLinkCursorModifier: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.onHover { _ in }.pointerStyle(.link)
        } else {
            content
        }
    }
}

extension View {
    /// Pointing-hand cursor for an interactive settings control while
    /// `isEnabled`; plain content (the normal cursor) when not.
    func settingsLinkCursor(isEnabled: Bool = true) -> some View {
        modifier(SettingsLinkCursorModifier(isEnabled: isEnabled))
    }
}

/// Checkbox toggle style in the settings palette: an accent-filled box
/// with a white checkmark when on, a card-fill box with a hairline stroke
/// when off. The whole row is the hit target. Call sites add
/// `settingsLinkCursor()` where the row gets a pointing hand.
struct AccentCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 8) {
                box(checked: configuration.isOn)
                configuration.label
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func box(checked: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(checked ? Palette.accent : Palette.cardFill)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(checked ? Palette.accent : Palette.cardStroke)
            if checked {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 15, height: 15)
    }
}
