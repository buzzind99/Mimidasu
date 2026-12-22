import SwiftUI

/// The import surface that replaces the transcript pane while a file is
/// staged, probing, or running: the probe-error variant, the staging
/// panel, or the run shell, by job state. A drop on the surface swaps the
/// staged file while staged; Escape cancels staging before the press and
/// the run during it.
struct FileImportSurfaceView: View {
    var model: AppModel
    let staging: StagedImportState

    @State private var isDropTargeted = false

    var body: some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                guard staging.canSwapFile, let first = urls.first else { return false }
                model.swapStagedFile(url: first, securityScoped: true)
                return true
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .overlay {
                if isDropTargeted, staging.canSwapFile {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.accentPink, lineWidth: 2)
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .onExitCommand {
                handleEscape()
            }
    }

    @ViewBuilder
    private var content: some View {
        switch staging.panel {
        case .probeError:
            FileImportProbeErrorView(model: model, staging: staging)
        case .staging:
            FileImportStagingView(model: model, staging: staging)
        case .run:
            FileImportRunView(model: model, staging: staging)
        }
    }

    private func handleEscape() {
        switch staging.escapeAction {
        case .cancelStaging:
            model.cancelStaging()
        case .cancelRun:
            model.cancelImportRun()
        case .none:
            break
        }
    }
}

/// The amber notice tints: the pale fill and hairline behind the warning
/// notice and the external nature tag.
private enum FileImportAmberTint {
    static let fill = Color(light: 0xFFF6E8, dark: 0x2B2019)
    static let line = Color(light: 0xF0D9B7, dark: 0x4D3516)
}

/// The probe-refusal variant: the brief header with the warning glyph,
/// the reason centered over the drop tile to choose another file, and
/// the footer with Cancel and a disabled Transcribe — no settings
/// columns, no facts.
struct FileImportProbeErrorView: View {
    var model: AppModel
    let staging: StagedImportState

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    FileImportBriefHeader(
                        eyebrow: FileImportUICopy.probeErrorEyebrow,
                        fileName: staging.fileName,
                        systemImage: "exclamationmark.triangle"
                    )
                    .padding(.top, 27)
                    refusalBlock
                }
                .padding(.horizontal, 30)
                .padding(.top, 7)
                .padding(.bottom, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            FileImportWorkspaceFooter(
                note: "No transcript was saved.",
                transcribeDisabled: true,
                showsTranscribeArrow: false,
                usesCancelShortcut: true,
                onCancel: { model.cancelStaging() },
                onTranscribe: {}
            )
        }
        .background(Theme.window)
    }

    /// The refusal centered under the header: its title and body over
    /// the tile that chooses a supported file instead.
    private var refusalBlock: some View {
        VStack(alignment: .center, spacing: 0) {
            if let failure = Self.failure(for: staging) {
                let copy = FileImportUICopy.failureCopy(for: failure)
                Text(copy.title)
                    .font(.system(size: 23, weight: .bold))
                    .tracking(-0.6)
                    .foregroundStyle(Theme.primaryText)
                    .multilineTextAlignment(.center)
                Text(copy.body)
                    .font(.system(size: 12.5))
                    .lineSpacing(7)
                    .foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 470)
                    .padding(.top, 7)
            }
            FileImportDropTile(
                title: "Choose a supported file",
                detail: FileImportUICopy.dropTileDetail
            ) { url in
                model.swapStagedFile(url: url, securityScoped: true)
            }
            .frame(maxWidth: 392)
            .padding(.top, failureCopyPresent ? 18 : 0)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
        .padding(.horizontal, 40)
        .padding(.top, 10)
        .padding(.bottom, 30)
    }

    private var failureCopyPresent: Bool {
        Self.failure(for: staging) != nil
    }

    /// The refusal to show, read from the owner's published answer.
    static func failure(for staging: StagedImportState) -> FileProbeFailure? {
        staging.probeFailure
    }
}

/// One staging notice under the brief header: an icon over a bold title
/// and body on a tinted ground — teal for the running-translation note,
/// amber for a warning. The title may be empty for a body-only note.
struct FileImportStagingNotice: View {
    /// The notice's tone: the teal info tone or the amber warning tone.
    enum Tone {
        case info
        case warn
    }

    let tone: Tone
    let icon: String
    let title: String
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                if !title.isEmpty {
                    Text(title)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(tint)
                }
                Text(message)
                    .font(.system(size: 11.5))
                    .lineSpacing(3.5)
                    .foregroundStyle(tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(fill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(line, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        title.isEmpty ? message : "\(title). \(message)"
    }

    private var tint: Color {
        switch tone {
        case .info: Theme.translationTeal
        case .warn: FileImportPalette.amberInk
        }
    }

    private var fill: Color {
        switch tone {
        case .info: FileImportPalette.tealSoft
        case .warn: FileImportAmberTint.fill
        }
    }

    private var line: Color {
        switch tone {
        case .info: FileImportPalette.tealLine
        case .warn: FileImportAmberTint.line
        }
    }
}

/// A small rounded tag beside a picker value. The external nature tag
/// wears the amber warning tone; every other tag is a quiet tile pill.
struct FileImportTagChip: View {
    let text: String
    var isExternal: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(isExternal ? FileImportPalette.amberInk : Theme.secondaryText)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule().fill(isExternal ? FileImportAmberTint.fill : Theme.tileFill))
            .overlay {
                if isExternal {
                    Capsule().strokeBorder(FileImportAmberTint.line, lineWidth: 1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// The brief header's facts grid: four equal columns of kicker label
/// over a semibold tabular value.
struct FileImportFactsGrid: View {
    let facts: [FileImportUICopy.FileFact]

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(facts) { fact in
                factCell(fact)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func factCell(_ fact: FileImportUICopy.FileFact) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            KickerLabel(fact.label.uppercased(), size: 8.5)
            Text(fact.value)
                .font(.system(size: 12.3, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The workspace footer shared by staging and the probe-error variant:
/// the optional note at the left, then the ghost Cancel pill and the
/// coral gradient Transcribe pill at the right, on the strip ground
/// under a top divider.
struct FileImportWorkspaceFooter: View {
    var note: String?
    var transcribeDisabled: Bool
    var showsTranscribeArrow: Bool = true
    var usesCancelShortcut: Bool = false
    let onCancel: () -> Void
    let onTranscribe: () -> Void

    @State private var cancelHovered = false

    var body: some View {
        HStack(spacing: 16) {
            if let note {
                Text(note)
                    .font(.system(size: 10.3))
                    .lineSpacing(3)
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
            HStack(spacing: 5) {
                cancelButton
                transcribeButton
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 12)
        .background(Theme.liveStrip)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    /// The ghost pill that discards the staging. The probe-error
    /// variant arms the cancel shortcut so Escape reaches it through
    /// the surface's exit command regardless of focus.
    @ViewBuilder
    private var cancelButton: some View {
        let button = Button("Cancel") {
            onCancel()
        }
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(Theme.secondaryText)
        .padding(.horizontal, 13)
        .frame(height: 38)
        .background(Capsule().fill(cancelHovered ? Theme.tileFill : Color.clear))
        .contentShape(Capsule())
        .pointerStyle(.link)
        .onHover { hovering in cancelHovered = hovering }
        .accessibilityLabel("Cancel import")
        if usesCancelShortcut {
            button.buttonStyle(.plain).keyboardShortcut(.cancelAction)
        } else {
            button.buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var transcribeButton: some View {
        let button = Button {
            onTranscribe()
        } label: {
            HStack(spacing: 7) {
                Text("Transcribe")
                if showsTranscribeArrow {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .bold))
                }
            }
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(transcribeDisabled ? Theme.secondaryText : transcribeText)
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Capsule().fill(transcribeBackground))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(transcribeDisabled)
        .accessibilityLabel("Transcribe")
        if transcribeDisabled {
            button
        } else {
            button.pointerStyle(.link)
        }
    }

    private var transcribeText: Color {
        Color(light: 0xFFFFFF, dark: 0x2B1210)
    }

    private var transcribeBackground: AnyShapeStyle {
        if transcribeDisabled {
            return AnyShapeStyle(Theme.tileFill)
        }
        let gradient = LinearGradient(
            colors: [
                Color(light: 0xFF6B5E, dark: 0xFF8A7E),
                Color(light: 0xE84A3D, dark: 0xFF5D6E)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
        return AnyShapeStyle(gradient)
    }
}

/// The staging workspace: the brief header and facts, the notices, and
/// the two pick columns over a shared footer — transcription models on
/// the left, translation on the right.
struct FileImportStagingView: View {
    var model: AppModel
    let staging: StagedImportState

    /// The target and provider pickers' popover presentation, driven
    /// from the columns extension.
    @State var showsTargetMenu = false
    @State var showsProviderMenu = false

    var picks: FileImportPicks {
        staging.picks
    }

    /// Pick edits are legal only on the owner's settled staged panel; the
    /// controls stand disabled whenever an edit would be dropped.
    var picksDisabled: Bool {
        !staging.canEditPicks
    }

    var body: some View {
        let answer = readiness
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    FileImportBriefHeader(
                        eyebrow: FileImportUICopy.stagingEyebrow,
                        fileName: staging.fileName
                    )
                    .padding(.top, 27)
                    factsGrid
                        .padding(.top, 16)
                    if showsNotices {
                        notices
                            .padding(.top, 12)
                    }
                    workspaceColumns
                }
                .padding(.horizontal, 30)
                .padding(.top, 7)
                .padding(.bottom, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            FileImportWorkspaceFooter(
                note: answer.providerUnavailableNote,
                transcribeDisabled: !answer.canPress,
                onCancel: { model.cancelStaging() },
                onTranscribe: { Task { await model.pressTranscribe() } }
            )
        }
        .background(Theme.window)
        .task { await model.appleTranslationAvailability.refreshIfNeeded() }
    }

    private var factsGrid: some View {
        FileImportFactsGrid(
            facts: FileImportUICopy.facts(
                durationMS: staging.durationMS,
                format: staging.formatReadout,
                fileSizeBytes: staging.fileSizeBytes,
                track: staging.trackReadout
            )
        )
        .frame(maxWidth: 450, alignment: .leading)
    }

    /// The owner's press-readiness answer for this staged file, with the
    /// environment facts outside the import folded in by the app model.
    private var readiness: FileImportTranscribeReadiness {
        model.importPressReadiness(for: staging)
    }

    /// Whether any notice stands under the header: the running
    /// translation info note, or the warning slot below.
    private var showsNotices: Bool {
        showsPhase2RunningNotice || staging.warning != nil
    }

    private var showsPhase2RunningNotice: Bool {
        staging.showsPhase2RunningNotice(
            bulkTranslationRunning: model.archiveTranslationRunning
        )
    }

    /// The notices under the header, in the established precedence:
    /// the running-translation info note first, then the warning — a
    /// swap rejection suppresses the recorded notice.
    private var notices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsPhase2RunningNotice {
                FileImportStagingNotice(
                    tone: .info,
                    icon: "globe",
                    title: "",
                    message: FileImportUICopy.phase2RunningNotice
                )
            }
            warningNotice
        }
    }

    @ViewBuilder
    private var warningNotice: some View {
        switch staging.warning {
        case let .swapRejected(rejection):
            let copy = FileImportUICopy.failureCopy(for: rejection)
            FileImportStagingNotice(
                tone: .warn,
                icon: "info.circle",
                title: copy.title,
                message: copy.body
            )
        case let .notice(title, body):
            FileImportStagingNotice(
                tone: .warn,
                icon: "info.circle",
                title: title,
                message: body
            )
        case nil:
            EmptyView()
        }
    }
}
