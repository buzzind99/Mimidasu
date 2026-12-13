import SwiftUI

// The dictionary's small shared chrome, split out of
// `DictionaryLookupViews.swift`: the entry pager a host places on its header
// row and the badge chip every dictionary surface renders.

/// `◀ i/N ▶` walker over the entries a homograph candidate matched — shared
/// by the popover header row and the sidebar card's DICTIONARY label row.
struct DictionaryEntryPager: View {
    /// Row height the pager always occupies (the button circles); hosts
    /// reserve it so their header rows keep a constant height with and
    /// without the pager.
    static let height: CGFloat = 18

    let entryIndex: Int
    let entryCount: Int
    var onStep: (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            pagerButton("chevron.left", enabled: entryIndex > 0) {
                onStep(entryIndex - 1)
            }
            Text("\(entryIndex + 1)/\(entryCount)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.secondaryText)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            pagerButton("chevron.right", enabled: entryIndex < entryCount - 1) {
                onStep(entryIndex + 1)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func pagerButton(_ icon: String, enabled: Bool, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(enabled ? Theme.primaryText : Theme.secondaryText.opacity(0.4))
                .frame(width: Self.height, height: Self.height)
                .background(Theme.tileFill.clipShape(Circle()))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .pointerStyle(enabled ? .link : nil)
    }
}

/// The dictionary search field card both reference-window modes share:
/// a magnifying glass and a plain 13pt field on the shared card chrome,
/// with an optional trailing slot inside the card (the search mode's
/// spinner — a layout sibling, so its slot is real layout and the field
/// text can never cross it). The search mode's field also expands
/// (`expandsField`): single-line, tail-truncated, clipped, claiming the
/// remainder so the trailing slot keeps its own.
struct DictionarySearchFieldCard<Trailing: View>: View {
    let placeholder: String
    let text: Binding<String>
    let focus: FocusState<Bool>.Binding
    var expandsField = false
    var trailing: (() -> Trailing)?

    init(
        placeholder: String,
        text: Binding<String>,
        focus: FocusState<Bool>.Binding,
        expandsField: Bool = false,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.placeholder = placeholder
        self.text = text
        self.focus = focus
        self.expandsField = expandsField
        self.trailing = trailing
    }

    var body: some View {
        fieldRow
            .padding(9)
            .cardSurface(radius: 9)
    }

    @ViewBuilder
    private var fieldRow: some View {
        if let trailing {
            HStack(spacing: 8) {
                icon
                field
                trailing()
            }
        } else {
            HStack(spacing: 8) {
                icon
                field
            }
        }
    }

    private var icon: some View {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 13))
            .foregroundStyle(Theme.secondaryText)
    }

    @ViewBuilder
    private var field: some View {
        if expandsField {
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused(focus, equals: true)
                .lineLimit(1)
                .truncationMode(.tail)
                // Claims the remainder, so the trailing sibling keeps its
                // own slot: the stack lays children out sequentially, and
                // the 8pt spacing is a minimum gap the typed text cannot
                // cross. Clipped so a long query scrolls inside its own
                // box rather than drawing past it toward the spinner.
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
        } else {
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused(focus, equals: true)
        }
    }
}

extension DictionarySearchFieldCard where Trailing == EmptyView {
    /// The field card with no trailing slot — Favorites' plain field.
    init(
        placeholder: String,
        text: Binding<String>,
        focus: FocusState<Bool>.Binding,
        expandsField: Bool = false
    ) {
        self.placeholder = placeholder
        self.text = text
        self.focus = focus
        self.expandsField = expandsField
        trailing = nil
    }
}

/// One badge chip (COMMON, ≈N5, POS): outlined capsule with a tinted fill,
/// optionally led by a glyph. The icon marks the chips that say *why this row
/// is here* rather than *what this word is* — the dictionary search's
/// EXACT/PREFIX/GLOSS/LEMMA match badges — so the two kinds never read as the
/// same claim.
struct DictionaryBadgeView: View {
    let text: String
    let color: Color
    var compact = false
    var icon: String?

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: compact ? 8 : 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
        }
        .fixedSize()
        .padding(.horizontal, compact ? 5 : 7)
        .padding(.vertical, compact ? 2 : 3)
        .background(
            Capsule().fill(color.opacity(0.14))
                .overlay(Capsule().stroke(color.opacity(0.55)))
        )
        .foregroundStyle(color)
    }
}
