import SwiftUI

/// The run shell inside the import surface: the centered state scene —
/// glyph, title, supporting line, and the steps timeline — in the pane,
/// with the progression strip pinned at the foot. No sentence rows appear
/// here; the transcript opens only at a terminal outcome.
struct FileImportRunView: View {
    var model: AppModel
    let staging: StagedImportState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isBarSliding = false

    private var progress: FileImportProgress? {
        staging.progress
    }

    /// The resolved display name of the artifact this run will use: the
    /// installed legacy name while v1.0 is resolved, otherwise the target.
    private var modelName: String {
        model.resolvedModelName(for: staging.picks.modelChoice)
    }

    private var brief: (title: String, body: String) {
        FileImportUICopy.runBrief(
            jobState: staging.jobState,
            fileName: staging.fileName,
            modelName: modelName,
            sentencesSaved: progress?.sentencesSaved
        )
    }

    private var readouts: FileImportUICopy.StripReadouts {
        FileImportUICopy.runStripReadouts(
            jobState: staging.jobState,
            progress: progress,
            modelName: modelName
        )
    }

    private var tone: FileImportUICopy.RunTone {
        FileImportUICopy.runStripTone(jobState: staging.jobState)
    }

    private var glyphKind: FileImportUICopy.RunGlyph {
        FileImportUICopy.runGlyphKind(
            jobState: staging.jobState,
            sentencesSaved: progress?.sentencesSaved
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            scene
            strip
        }
        .background(Theme.window)
    }

    // MARK: - Centered scene

    private var scene: some View {
        let currentBrief = brief
        return VStack(spacing: 0) {
            glyphTile
            Text(currentBrief.title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560)
                .padding(.top, 16)
            Text(currentBrief.body)
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440)
                .padding(.top, 6)
            FileImportStepsView(
                states: FileImportStepsView.states(
                    jobState: staging.jobState,
                    translateAfter: staging.picks.translateAfter
                ),
                subtitles: stepSubtitles
            )
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.top, 24)
        }
        .padding(.horizontal, 42)
        .frame(maxHeight: .infinity)
    }

    private var glyphTile: some View {
        let kind = glyphKind
        let fill: Color = switch kind {
        case .calm: Theme.tileFill
        case .coral: FileImportPalette.coralSoft
        case .amber: FileImportPalette.amberInk.opacity(0.12)
        case .green: Theme.dotGreen.opacity(0.12)
        }
        let border: Color = switch kind {
        case .calm: Theme.divider
        case .coral: FileImportPalette.coralLine
        case .amber: FileImportPalette.amberInk.opacity(0.3)
        case .green: Theme.dotGreen.opacity(0.12)
        }
        let iconColor: Color = switch kind {
        case .calm: Theme.secondaryText
        case .coral: FileImportPalette.coralInk
        case .amber: FileImportPalette.amberInk
        case .green: Theme.dotGreen
        }
        return Image(systemName: FileImportUICopy.runGlyphIcon(jobState: staging.jobState))
            .font(.system(size: 21, weight: .semibold))
            .foregroundStyle(iconColor)
            .frame(width: 46, height: 46)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(border, lineWidth: 1)
            )
            .accessibilityHidden(true)
    }

    private var stepSubtitles: [String] {
        [
            FileImportUICopy.stepOneSubtitle(
                model: staging.picks.modelChoice, modelName: modelName
            ),
            FileImportUICopy.stepTwoSubtitle,
            FileImportUICopy.stepThreeSubtitle(
                translateAfter: staging.picks.translateAfter,
                provider: shownProvider,
                targetName: FileImportUICopy.targetName(code: staging.picks.targetLang)
            )
        ]
    }

    /// The engine the run's steps name: the staging archive plan's
    /// displayed provider so a filtered Apple tier reads as the engine
    /// the run actually uses.
    private var shownProvider: RetranslateEngine {
        staging.displayedProvider(model: model)
    }

    // MARK: - Progression strip

    /// The strip's width reserved for its right-end control, which the
    /// top row leaves clear so the clock never runs under it.
    private var controlWidth: CGFloat {
        switch staging.control {
        case .checkingOut, .preparing, .transcribing:
            26
        case .cancelling, .finalizing:
            18
        case .prompting, .staging, .awaitingConfirmation, .preflight:
            0
        }
    }

    private var strip: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                stripTopRow
                progressBar
                    .padding(.top, 12)
                stripMeta
                    .padding(.top, 10)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(stripAccessibilityLabel)
            stripControl
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(Theme.liveStrip)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    private var stripTopRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(toneColor)
                Text(FileImportUICopy.runTag(for: staging.jobState))
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.3)
                    .foregroundStyle(Theme.secondaryText)
            }
            Text(staging.fileName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
                .lineLimit(1)
            Spacer(minLength: 10)
            if let time = readouts.time {
                Text(time)
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.trailing, controlWidth > 0 ? controlWidth + 10 : 0)
        .frame(height: controlWidth > 0 ? controlWidth : nil)
    }

    private var toneColor: Color {
        switch tone {
        case .calm: Theme.secondaryText
        case .coral: Theme.accentPink
        case .amber: FileImportPalette.amberInk
        case .green: Theme.dotGreen
        }
    }

    /// The strip's right-end control: the circular cancel button while
    /// the run can still be cancelled, the spinner while it drains, and
    /// nothing once the prompt takes over.
    @ViewBuilder
    private var stripControl: some View {
        switch staging.control {
        case .checkingOut, .preparing, .transcribing:
            Button {
                model.cancelImportRun()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Theme.cardFill))
                    .overlay(Circle().stroke(Theme.dividerStrong))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .accessibilityLabel("Cancel transcription")
            .help("Cancel transcription")
        case .cancelling, .finalizing:
            ProgressView()
                .controlSize(.small)
                .tint(toneColor)
                .frame(width: 18, height: 18)
                .accessibilityLabel(spinnerLabel)
        case .prompting, .staging, .awaitingConfirmation, .preflight:
            EmptyView()
        }
    }

    private var spinnerLabel: String {
        staging.jobState == .finalizing ? "Finishing up" : "Cancelling transcription"
    }

    /// The custom progress bar: the determinate gradient fill, or the
    /// sliding marker while the run has no total to measure against.
    private var progressBar: some View {
        let indeterminate = FileImportUICopy.showsIndeterminate(
            jobState: staging.jobState, progress: progress
        )
        return GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(FileImportPalette.stripTrack)
                if indeterminate {
                    Capsule()
                        .fill(Theme.translationTeal)
                        .frame(width: width * 0.34)
                        .offset(x: indeterminateOffset(width: width))
                        .animation(
                            reduceMotion
                                ? nil
                                : .easeInOut(duration: 1.9).repeatForever(autoreverses: false),
                            value: isBarSliding
                        )
                } else {
                    Capsule()
                        .fill(Theme.Gradients.translationBar)
                        .frame(width: width * fraction)
                }
            }
            .frame(height: 5)
            .clipShape(Capsule())
        }
        .frame(height: 5)
        .onAppear {
            isBarSliding = !reduceMotion
        }
        .onChange(of: reduceMotion) { _, reduce in
            isBarSliding = !reduce
        }
    }

    /// The indeterminate marker's offset: sweeping across the bar, or
    /// parked mid-bar when reduced motion holds the run to a static bar.
    private func indeterminateOffset(width: CGFloat) -> CGFloat {
        if reduceMotion {
            return width * 0.33
        }
        return isBarSliding ? width * 1.02 : -width * 0.374
    }

    private var stripMeta: some View {
        let current = readouts
        return HStack(alignment: .top, spacing: 8) {
            Text(current.leading)
                .font(.system(
                    size: 10,
                    weight: current.leadingEmphasized ? .bold : .regular,
                    design: .monospaced
                ))
                .foregroundStyle(
                    current.leadingEmphasized ? Theme.primaryText : Theme.secondaryText
                )
            Spacer(minLength: 8)
            if let trailing = current.trailing {
                Text(trailing)
                    .multilineTextAlignment(.trailing)
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(Theme.secondaryText)
    }

    /// The strip's combined spoken label: tag, file, clock, and both
    /// readouts. The right-end control stays separately actionable.
    private var stripAccessibilityLabel: String {
        let current = readouts
        var parts = [
            FileImportUICopy.runTag(for: staging.jobState),
            staging.fileName
        ]
        if let time = current.time {
            parts.append(time)
        }
        parts.append(current.leading)
        if let trailing = current.trailing {
            parts.append(trailing)
        }
        return parts.joined(separator: ", ")
    }

    private var fraction: Double {
        guard let progress else { return 0 }
        if staging.control == .prompting, progress.totalMS == 0 {
            return 1
        }
        return FileImportUICopy.progressFraction(
            processedMS: progress.processedMS,
            totalMS: progress.totalMS
        )
    }
}
