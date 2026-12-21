import SwiftUI
import UniformTypeIdentifiers

/// The file picker's content types: the core audio and movie families the
/// probe accepts, plus the common audio containers by extension. Drops
/// are ungated — the probe refuses unsupported files after selection.
enum FileImportTypes {
    static let pickerContentTypes: [UTType] = {
        let core: [UTType] = [.audio, .movie, .mp3, .mpeg4Audio, .mpeg4Movie, .quickTimeMovie]
        let byExtension = ["wav", "aiff", "caf"].compactMap { ext in
            UTType(filenameExtension: ext)
        }
        return core + byExtension
    }()
}

/// The import surfaces' soft tints: pale fills, their hairline borders,
/// and the ink that sits on them, for the glyph tile, the selected
/// model's Default tag, the notices, and the consent block.
enum FileImportPalette {
    static let coralInk = Color(light: 0xB83A30, dark: 0xFFB5AE)
    static let coralSoft = Color(light: 0xFFF0ED, dark: 0x361F24)
    static let coralLine = Color(light: 0xF6D0CA, dark: 0x5B2D2E)
    static let tealSoft = Color(light: 0xEAF6F3, dark: 0x18272C)
    static let tealLine = Color(light: 0xC5E6E0, dark: 0x1B4142)
    static let amberInk = Color(light: 0x7E4E08, dark: 0xF6CE92)
    static let ink3 = Color(light: 0x998E82, dark: 0x737176)
    /// The run strip's progress track: a step darker than the strip
    /// ground in both modes (the shared tile fill matches the strip
    /// ground on light, which made the empty track invisible).
    static let stripTrack = Color(light: 0xEDE6DC, dark: 0x2E2735)
}

/// The glyph tile marking an audio file: a soft coral rounded square
/// carrying the waveform in coral ink.
struct FileImportGlyphTile: View {
    var size: CGFloat = 42
    var systemImage: String = "waveform"

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(FileImportPalette.coralInk)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(FileImportPalette.coralSoft)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(FileImportPalette.coralLine, lineWidth: 1)
            }
    }

    /// The tile corner: 12pt at the 42pt header size, 11pt at the
    /// 38pt drop-tile size.
    private var cornerRadius: CGFloat {
        (size * 0.286).rounded()
    }
}

/// The brief header shared by the staging panel, the probe-error variant,
/// and the run shell: the glyph tile, the eyebrow caption, the file name,
/// and the facts line when the probe produced one. The staging panel
/// renders the facts grid below the header instead, so it passes no
/// facts line.
struct FileImportBriefHeader: View {
    let eyebrow: String
    let fileName: String
    var factsLine: String?
    var systemImage: String = "waveform"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                FileImportGlyphTile(systemImage: systemImage)
                VStack(alignment: .leading, spacing: 4) {
                    KickerLabel(eyebrow, size: 8.7)
                    Text(breakableFileName)
                        .font(.system(size: 26, weight: .bold))
                        .tracking(-0.8)
                        .foregroundStyle(Theme.primaryText)
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(fileName)
                }
                Spacer(minLength: 0)
            }
            if let factsLine {
                Text(factsLine)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }

    /// The file name with zero-width break hints after separators:
    /// a long downloaded name is one segment between hyphens wider
    /// than a narrow pane, and the text layout will not break at
    /// underscores or dots on its own — it overflows instead. The
    /// hints are invisible and only shorten the unbreakable run.
    private var breakableFileName: String {
        var result = ""
        result.reserveCapacity(fileName.count + 4)
        for character in fileName {
            result.append(character)
            if character == "_" || character == "." {
                result.append("\u{200B}")
            }
        }
        return result
    }
}

/// The shared drop-to-choose tile: a dashed card whose click opens the
/// file picker. Used by the empty pane's entry and by the probe-error
/// variant; in both trees an ancestor registers the surface's drop, so
/// the tile itself is click-to-pick only.
struct FileImportDropTile: View {
    let title: String
    let detail: String
    let onPick: (URL) -> Void

    @State private var isImporterPresented = false

    var body: some View {
        Button {
            isImporterPresented = true
        } label: {
            HStack(spacing: 11) {
                FileImportGlyphTile(size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                    Text(detail)
                        .font(.system(size: 10.6))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.cardFill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    Theme.dividerStrong,
                    style: StrokeStyle(lineWidth: 1, dash: [6, 4])
                )
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: FileImportTypes.pickerContentTypes
        ) { result in
            if case let .success(url) = result {
                onPick(url)
            }
        }
        .accessibilityLabel("\(title). \(detail)")
    }
}

/// The two import prompts, attached once to the transcript column: the
/// keep-or-discard question over the persisted sentences, and the
/// second-import confirmation over a still-running translation. Keep
/// carries the cancel role on the first, so Escape keeps; Keep
/// translating carries it on the second, so Escape declines.
struct FileImportPrompts: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .alert(discardPrompt?.title ?? "", isPresented: discardPresented) {
                Button("Discard", role: .destructive) {
                    model.respondImportPrompt(keep: false)
                }
                Button(discardPrompt?.keepTitle ?? "Keep sentences", role: .cancel) {
                    model.respondImportPrompt(keep: true)
                }
            } message: {
                Text(discardPrompt?.body ?? "")
            }
            .alert(
                FileImportUICopy.phase2Title(fileName: model.importStaging?.fileName ?? ""),
                isPresented: phase2Presented
            ) {
                Button("Keep translating", role: .cancel) {
                    model.declineImportPhase2Cancellation()
                }
                Button("Stop translation and continue") {
                    Task { await model.confirmImportPhase2Cancellation() }
                }
            } message: {
                Text(FileImportUICopy.phase2Body)
            }
    }

    /// The discard prompt's three strings for the persisted count.
    private struct DiscardPromptText {
        let title: String
        let body: String
        let keepTitle: String
    }

    private var discardPrompt: DiscardPromptText? {
        guard let count = model.pendingImportDiscardPromptCount else { return nil }
        return DiscardPromptText(
            title: FileImportUICopy.discardTitle(count: count),
            body: FileImportUICopy.discardBody(count: count),
            keepTitle: FileImportUICopy.keepButtonTitle(count: count)
        )
    }

    private var discardPresented: Binding<Bool> {
        Binding(
            get: { model.pendingImportDiscardPromptCount != nil },
            set: { _ in }
        )
    }

    private var phase2Presented: Binding<Bool> {
        Binding(
            get: { model.pendingImportPhase2Confirmation },
            set: { _ in }
        )
    }
}

extension View {
    /// Attaches the import prompts at the transcript column.
    func fileImportPrompts(_ model: AppModel) -> some View {
        modifier(FileImportPrompts(model: model))
    }
}
