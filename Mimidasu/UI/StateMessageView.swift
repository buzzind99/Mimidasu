import SwiftUI

/// The reference window's plain message line: centered secondary text
/// with a breath of vertical padding — the empty, degraded, hint, and
/// failure states of both dictionary modes and Favorites read through
/// this one card, so their copy carries the whole difference.
struct StateMessageCard: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 24)
    }
}

/// A full-window placeholder state: a large icon over a bold title and
/// a centered explanation, with optional actions under the copy. The
/// archive window's unavailable and empty states wear it; the body
/// copy's width cap (and its centered multiline alignment) is the
/// caller's to set.
struct StatePlaceholderView<Actions: View>: View {
    let icon: String
    let iconTint: Color
    let title: String
    let bodyText: String
    var bodyMaxWidth: CGFloat?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 22))
                .foregroundStyle(iconTint)
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Theme.primaryText)
            bodyCopy
            actions()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var bodyCopy: some View {
        if let bodyMaxWidth {
            Text(bodyText)
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: bodyMaxWidth)
        } else {
            Text(bodyText)
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
        }
    }
}
