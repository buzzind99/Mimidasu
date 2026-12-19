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

/// The ink-jet glyph tile marking an audio file: a rounded accent square
/// carrying the waveform.
struct FileImportGlyphTile: View {
    var size: CGFloat = 42

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(Theme.accentPink)
            )
    }
}

/// The brief header shared by the staging panel, the probe-error variant,
/// and the run shell: the glyph tile, the eyebrow caption, the file name,
/// and the facts line when the probe produced one.
struct FileImportBriefHeader: View {
    let eyebrow: String
    let fileName: String
    var factsLine: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                FileImportGlyphTile()
                VStack(alignment: .leading, spacing: 3) {
                    KickerLabel(eyebrow)
                    Text(fileName)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(2)
                        .truncationMode(.middle)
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
}

/// The shared drop-to-choose tile: a dashed card whose click opens the
/// file picker and which accepts a file drop; the first dropped file
/// wins. Used by the empty pane's entry and by the probe-error variant.
struct FileImportDropTile: View {
    let title: String
    let detail: String
    let onPick: (URL) -> Void

    @State private var isImporterPresented = false
    @State private var isDropTargeted = false

    var body: some View {
        Button {
            isImporterPresented = true
        } label: {
            HStack(spacing: 12) {
                FileImportGlyphTile(size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDropTargeted ? Theme.accentPink.opacity(0.08) : Theme.cardFill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Theme.accentPink : Theme.dividerStrong,
                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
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
        .dropDestination(for: URL.self) { urls, _ in
            guard let first = urls.first else { return false }
            onPick(first)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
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
