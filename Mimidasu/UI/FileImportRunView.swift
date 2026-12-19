import SwiftUI

/// The run shell inside the import surface: the file brief and the state
/// line in the light left column, the steps timeline and the progress
/// rail in the darker right column. No sentence rows appear here; the
/// transcript opens only at a terminal outcome.
struct FileImportRunView: View {
    var model: AppModel
    let staging: FileImportStaging

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var progress: FileImportProgress? {
        staging.progress
    }

    private var brief: (title: String, body: String) {
        FileImportUICopy.runBrief(
            jobState: staging.jobState,
            fileName: staging.fileName,
            modelName: staging.picks.modelChoice.modelName,
            sentencesSaved: progress?.sentencesSaved
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            leftColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            rightRail
                .frame(width: 300)
                .background(Theme.liveStrip)
        }
        .background(Theme.window)
    }

    // MARK: - Left column

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            FileImportBriefHeader(
                eyebrow: FileImportUICopy.stagingEyebrow,
                fileName: staging.fileName,
                factsLine: FileImportUICopy.factsLine(
                    durationMS: staging.durationMS,
                    format: staging.formatReadout,
                    fileSizeBytes: staging.fileSizeBytes,
                    track: staging.trackReadout
                )
            )
            .padding(.horizontal, 28)
            .padding(.top, 28)
            Spacer(minLength: 16)
            stateBlock
                .frame(maxWidth: .infinity)
            Spacer(minLength: 16)
        }
    }

    private var stateBlock: some View {
        VStack(spacing: 12) {
            FileImportGlyphTile(size: 56)
                .opacity(reduceMotion || staging.jobState == .prompting ? 1 : 0.85)
            Text(brief.title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(Theme.primaryText)
                .multilineTextAlignment(.center)
            Text(brief.body)
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 360)
        }
        .padding(.horizontal, 28)
    }

    // MARK: - Right rail

    private var rightRail: some View {
        VStack(alignment: .leading, spacing: 0) {
            FileImportStepsView(
                states: FileImportStepsView.states(
                    jobState: staging.jobState,
                    translateAfter: staging.picks.translateAfter
                ),
                subtitles: stepSubtitles
            )
            .padding(.top, 28)
            progressBlock
                .padding(.top, 28)
            Spacer(minLength: 16)
            railFoot
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var stepSubtitles: [String] {
        [
            FileImportUICopy.stepOneSubtitle(model: staging.picks.modelChoice),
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

    private var readouts: (left: String, right: String) {
        FileImportUICopy.runReadouts(
            jobState: staging.jobState,
            progress: progress,
            modelName: staging.picks.modelChoice.modelName
        )
    }

    private var progressBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(staging.jobState == .finalizing ? Theme.dotGreen : Theme.accentPink)
                    .frame(width: 7, height: 7)
                Text(FileImportUICopy.runTag(for: staging.jobState))
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(Theme.primaryText)
                Text("· \(staging.fileName)")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            progressBar
            HStack(alignment: .top, spacing: 8) {
                Text(readouts.left)
                Spacer(minLength: 8)
                Text(readouts.right)
                    .multilineTextAlignment(.trailing)
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.secondaryText)
        }
    }

    @ViewBuilder
    private var progressBar: some View {
        if FileImportUICopy.showsIndeterminate(jobState: staging.jobState, progress: progress) {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(Theme.translationTeal)
        } else {
            ProgressView(value: fraction, total: 1)
                .progressViewStyle(.linear)
                .tint(Theme.translationTeal)
        }
    }

    private var fraction: Double {
        guard let progress else { return 0 }
        if staging.jobState == .prompting, progress.totalMS == 0 {
            return 1
        }
        return FileImportUICopy.progressFraction(
            processedMS: progress.processedMS,
            totalMS: progress.totalMS
        )
    }

    // MARK: - Rail foot

    @ViewBuilder
    private var railFoot: some View {
        switch staging.jobState {
        case .checkingOut, .preparing, .transcribing:
            Button("Cancel transcription") {
                model.cancelImportRun()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.primaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.cardFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Theme.cardStroke)
                    )
            )
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel transcription")
        case .cancelling:
            spinner(label: "Cancelling transcription")
        case .finalizing:
            spinner(label: "Finishing up")
        case .prompting, .staged, .preflight:
            EmptyView()
        }
    }

    private func spinner(label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}
