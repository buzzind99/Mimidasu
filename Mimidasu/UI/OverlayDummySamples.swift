import AppKit
import SwiftUI

/// Hosting view for a dummy panel: background clicks drag the window,
/// clicks within 5pt of an edge stay with AppKit so the borders keep
/// resizing. Dummies have no lock state and no click-through, so there
/// is no locked guard — the drag is unconditional, minus the resize
/// border. That is exactly the shared `LockableHostingView` behavior
/// for a window that is not a `LockablePanel`.
final class OverlayDummyHostingView<Content: View>: LockableHostingView<Content> {}

/// Decorative stand-in for the subtitle HUD: one Japanese line over one
/// English line behind the same card chrome the real HUD wears, with a
/// non-interactive header cluster so the whole card drags. The padlock
/// and stroke follow the HUD's locked-by-default setting live, so the
/// toggle's effect is visible before the real HUD ever shows.
struct OverlayDummyHUDSampleView: View {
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
        .overlayCardSurface(
            locked: simulatedLocked,
            backgroundOpacity: settings.backgroundOpacity,
            panelOpacity: settings.panelOpacity
        ) { newValue in
            panel.alphaValue = OverlayPresentation.alpha(newValue)
        }
        .frame(minWidth: 360, minHeight: 170)
        .overlay(alignment: .topTrailing) { headerCluster }
    }

    /// Top-trailing cluster mirroring the real HUD's header (24pt buttons,
    /// 6pt spacing and padding), drawn but never hit-tested so drags pass
    /// through to the card.
    private var headerCluster: some View {
        OverlayHeaderButtons(
            locked: simulatedLocked,
            onToggleLock: {},
            lockedHelp: "",
            trailing: [
                OverlayHeaderButton(
                    icon: "xmark", weight: nil, tint: .secondary, help: "", action: {}
                ),
                OverlayHeaderButton(
                    icon: "translate", weight: nil, tint: .secondary, help: "", action: {}
                )
            ],
            interactive: false
        )
        .allowsHitTesting(false)
    }
}

/// Decorative stand-in for the translation overlay: three timestamped
/// Japanese/English pairs behind the same card chrome the real overlay
/// wears. Same contract as the HUD sample — the padlock and stroke follow
/// the translation panel's locked-by-default setting live.
struct OverlayDummyTranslationSampleView: View {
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
        .overlayCardSurface(
            locked: simulatedLocked,
            backgroundOpacity: settings.backgroundOpacity,
            panelOpacity: settings.panelOpacity
        ) { newValue in
            panel.alphaValue = OverlayPresentation.alpha(newValue)
        }
        .frame(minWidth: 280, minHeight: 200)
        .overlay(alignment: .topTrailing) { headerCluster }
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
        OverlayHeaderButtons(
            locked: simulatedLocked,
            onToggleLock: {},
            lockedHelp: "",
            trailing: [
                OverlayHeaderButton(
                    icon: "xmark", weight: nil, tint: .secondary, help: "", action: {}
                )
            ],
            interactive: false
        )
        .allowsHitTesting(false)
    }
}
