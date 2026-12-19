import SwiftUI

/// The import surface that replaces the transcript pane while a file is
/// staged, probing, or running: the probe-error variant, the staging
/// panel, or the run shell, by job state. A drop on the surface swaps the
/// staged file while staged; Escape cancels staging before the press and
/// the run during it.
struct FileImportSurfaceView: View {
    var model: AppModel
    let staging: FileImportStaging

    @State private var isDropTargeted = false

    var body: some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                guard staging.jobState == .staged, let first = urls.first else { return false }
                model.swapStagedFile(url: first, securityScoped: true)
                return true
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .overlay {
                if isDropTargeted, staging.jobState == .staged {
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
        if case .failed = staging.probeOutcome {
            FileImportProbeErrorView(model: model, staging: staging)
        } else if staging.jobState == .staged || staging.jobState == .preflight {
            FileImportStagingView(model: model, staging: staging)
        } else {
            FileImportRunView(model: model, staging: staging)
        }
    }

    private func handleEscape() {
        switch staging.jobState {
        case .staged, .preflight:
            model.cancelStaging()
        case .checkingOut, .preparing, .transcribing, .cancelling:
            model.cancelImportRun()
        case .prompting, .finalizing:
            break
        }
    }
}

/// The probe-refusal variant: the file header, the reason, the drop tile
/// to choose another file, and Cancel — no settings inspector, no steps.
struct FileImportProbeErrorView: View {
    var model: AppModel
    let staging: FileImportStaging

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                FileImportBriefHeader(
                    eyebrow: FileImportUICopy.probeErrorEyebrow,
                    fileName: staging.fileName,
                    factsLine: nil
                )
                .padding(.horizontal, 28)
                .padding(.top, 28)

                if let failure = Self.failure(for: staging) {
                    let copy = FileImportUICopy.failureCopy(for: failure)
                    FileImportNoticeCard(title: copy.title, message: copy.body)
                        .padding(.horizontal, 28)
                        .padding(.top, 16)
                }

                FileImportDropTile(
                    title: "Choose a supported file",
                    detail: FileImportUICopy.dropTileDetail
                ) { url in
                    model.swapStagedFile(url: url, securityScoped: true)
                }
                .frame(maxWidth: 360)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                .padding(.top, 24)

                cancelButton
                    .frame(maxWidth: .infinity)
                    .padding(.top, 16)
            }
            .padding(.bottom, 24)
        }
        .background(Theme.window)
    }

    /// The visible exit from the refusal: discards the rejected file and
    /// returns to the empty pane. Escape reaches it through the cancel
    /// shortcut regardless of which control holds focus.
    private var cancelButton: some View {
        Button("Cancel") {
            model.cancelStaging()
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Theme.secondaryText)
        .accessibilityLabel("Cancel import")
        .keyboardShortcut(.cancelAction)
    }

    /// The refusal to show: a swap rejection when the latest swap was
    /// refused, else the failure the job recorded, else the probe
    /// outcome's own failure.
    static func failure(for staging: FileImportStaging) -> FileProbeFailure? {
        if let failure = staging.swapRejection {
            return failure
        }
        if let failure = staging.failureReason {
            return failure
        }
        if case let .failed(failure) = staging.probeOutcome {
            return failure
        }
        return nil
    }
}

/// One notice card in the right rail: a title over its body on the shared
/// card surface.
struct FileImportNoticeCard: View {
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
            }
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 10)
    }
}

/// A small rounded tag beside a picker value.
struct FileImportTagChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Theme.tileFill))
    }
}

/// The staging panel: the file brief and import settings in the light
/// left column, the steps timeline in the darker right rail, and
/// Cancel / Transcribe at the rail's foot.
struct FileImportStagingView: View {
    var model: AppModel
    let staging: FileImportStaging

    var picks: FileImportPicks {
        staging.picks
    }

    /// Pick edits freeze while a probe is in flight or the press is in
    /// preflight: the model drops them, so the controls stand disabled
    /// rather than looking dead.
    var picksDisabled: Bool {
        staging.isProbing || staging.jobState != .staged
    }

    var body: some View {
        HStack(spacing: 0) {
            leftColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            rail
                .frame(width: 300)
                .background(Theme.liveStrip)
        }
        .background(Theme.window)
        .task { await model.appleTranslationAvailability.refreshIfNeeded() }
    }

    // MARK: - Left column

    private var leftColumn: some View {
        ScrollView {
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
                .padding(.bottom, 20)
                inspector
            }
            .padding(.horizontal, 28)
            .padding(.top, 28)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Right rail

    private var rail: some View {
        VStack(alignment: .leading, spacing: 0) {
            FileImportStepsView(
                states: FileImportStepsView.states(
                    jobState: staging.jobState,
                    translateAfter: picks.translateAfter
                ),
                subtitles: stepSubtitles
            )
            .padding(.top, 28)
            railNotices
                .padding(.top, 20)
            Spacer(minLength: 16)
            railFoot
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var stepSubtitles: [String] {
        [
            FileImportUICopy.stepOneSubtitle(model: picks.modelChoice),
            FileImportUICopy.stepTwoSubtitle,
            FileImportUICopy.stepThreeSubtitle(
                translateAfter: picks.translateAfter,
                provider: shownProvider,
                targetName: FileImportUICopy.targetName(code: picks.targetLang)
            )
        ]
    }

    private var railNotices: some View {
        VStack(alignment: .leading, spacing: 10) {
            if staging.phase2Running, model.archiveTranslationRunning {
                FileImportNoticeCard(title: "", message: FileImportUICopy.phase2RunningNotice)
            }
            if staging.swapRejection == nil,
               let noticeTitle = staging.noticeTitle, let noticeBody = staging.noticeBody
            {
                FileImportNoticeCard(title: noticeTitle, message: noticeBody)
            }
            if let rejection = staging.swapRejection {
                let copy = FileImportUICopy.failureCopy(for: rejection)
                FileImportNoticeCard(title: copy.title, message: copy.body)
            }
        }
    }

    private var railFoot: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)
            Button("Cancel") {
                model.cancelStaging()
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.secondaryText)
            .accessibilityLabel("Cancel import")
            transcribeButton
        }
    }

    private var transcribeButton: some View {
        Button {
            Task { await model.pressTranscribe() }
        } label: {
            HStack(spacing: 7) {
                Text("Transcribe")
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .bold))
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 9)
            .background(
                Capsule().fill(transcribeDisabled ? Theme.secondaryText.opacity(0.45) : Theme.accentPink)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(transcribeDisabled)
        .opacity(transcribeDisabled ? 0.55 : 1)
        .accessibilityLabel("Transcribe")
    }

    /// Transcribe waits for the probe, the target catalog, and an on-disk
    /// model for the pick — and the press is one-shot once it lands.
    private var transcribeDisabled: Bool {
        staging.jobState != .staged
            || staging.isProbing
            || staging.probeOutcome == nil
            || targetCatalogLoading
            || model.resolvedModelURL(for: picks.modelChoice) == nil
    }
}
