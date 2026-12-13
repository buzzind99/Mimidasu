import SwiftUI

/// Where a hover wash paints: over the content (the usual button
/// highlight) or behind it as a background fill. The background
/// placement keeps painted-over text crisp — an overlay wash would
/// soften the glyphs it covers — and lets a stroke drawn by the
/// composing view stay on top of the fill.
enum HoverPlacement {
    case overlay
    case background
}

/// Hover highlight for buttons: a faint wash of `tint` over `shape` while
/// the pointer is inside, suppressed while `isEnabled` is false.
struct HoverHighlight<S: Shape>: ViewModifier {
    let shape: S
    var isEnabled: Bool = true
    var tint: Color = Theme.primaryText
    var opacity: Double = 0.07
    var placement: HoverPlacement = .overlay

    @State private var hovering = false

    func body(content: Content) -> some View {
        if placement == .background {
            content
                .background {
                    shape.fill(tint.opacity(hovering && isEnabled ? opacity : 0))
                        .allowsHitTesting(false)
                }
                .onHover { isHovering in hovering = isHovering }
                .animation(.easeOut(duration: 0.12), value: hovering)
        } else {
            content
                .overlay {
                    shape.fill(tint.opacity(hovering && isEnabled ? opacity : 0))
                        .allowsHitTesting(false)
                }
                .onHover { isHovering in hovering = isHovering }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

extension View {
    func hoverHighlight(
        _ shape: some Shape, isEnabled: Bool = true, tint: Color = Theme.primaryText,
        opacity: Double = 0.07, placement: HoverPlacement = .overlay
    ) -> some View {
        modifier(HoverHighlight(
            shape: shape, isEnabled: isEnabled, tint: tint, opacity: opacity,
            placement: placement
        ))
    }
}
