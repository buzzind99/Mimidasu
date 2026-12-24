import AppKit
import SwiftUI

/// Main sidebar: brand header, session capsule, annotation and cursor-mode
/// pickers, engine/audio cards (the dictionary card in dictionary mode), the
/// session card, and the toolbar row. Fixed 282pt, themed by `Theme`; the
/// transcript pane supplies the 1pt divider.
struct SidebarView: View {
    @Bindable var model: AppModel
    /// Raises the main window's un-star question for the dictionary card —
    /// forwarded straight from `ContentView`'s single slot, so the card never
    /// presents an alert of its own.
    let onFavoriteRemovalRequest: (String) -> Void
    /// The capsule's Stop path. The request, not the action: the window owns
    /// the stop confirmation slot, so the sidebar only files the intent.
    let onStopRequest: () -> Void
    /// The capsule's Start path (the archive-open close-and-start question
    /// lives in the window's slot).
    let onStartRequest: () -> Void
    /// The capsule's clear-transcript path. The request, not the action: the
    /// window owns the clear confirmation slot, so the sidebar only files the
    /// intent.
    let onClearTranscriptRequest: () -> Void
    @AppStorage(ReadingAnnotation.storageKey) private var readingAnnotation = AppStorageDefaults.readingAnnotation
    @AppStorage(CursorMode.storageKey) private var cursorMode = AppStorageDefaults.cursorMode
    @AppStorage(UIScale.storageKey) private var uiScale = AppStorageDefaults.uiScale

    @State private var isSettingsOpen = false
    /// When the Settings window last closed. A gear click is itself a click
    /// outside Settings — resign-key closes the window before this button's
    /// mouse-up action runs — so a fresh close means the click already did
    /// the toggle-off and must not re-open. Continuous clock: monotonic, so
    /// a system-time step can't stretch or skip the guard.
    @State private var settingsClosedAt: ContinuousClock.Instant?

    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brandHeader
                .padding(.bottom, 26)

            sessionRow

            sectionLabel("ANNOTATION")
            annotationPicker

            sectionLabel("CURSOR MODE")
            cursorPicker
                .padding(.bottom, 22)

            modeCards

            Spacer()

            // Archive mode hides the SESSION card: the archived stats live
            // in the transcript pane's banner instead. An import hides it
            // too: there is no live session behind its numbers while one
            // is staged or running.
            if model.pane.openSessionID == nil, model.importStaging == nil {
                SidebarSessionCard(model: model)
                    .padding(.bottom, 14)
            }

            toolbar
        }
        .padding(.top, 16)
        .padding([.horizontal, .bottom], 20)
        .frame(width: 282, alignment: .topLeading)
        .frame(maxHeight: .infinity)
        .background(Theme.sidebar)
    }

    // MARK: - Brand header

    private var brandHeader: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(Theme.Gradients.brand)
                Text("耳")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text("Mimidasu")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Theme.primaryText)
                // Live translation route: the target tracks the language
                // picked in Settings (restart-only, so it flips at the next
                // session start).
                Text("Japanese → \(model.translationSettings.targetLanguage.displayName)")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondaryText)
            }

            Spacer()

            archiveButton
        }
    }

    /// The archive window opener — history icon, standard button chrome at
    /// the brand header's trailing edge. Always enabled: a degraded store
    /// still opens the window, which explains itself.
    private var archiveButton: some View {
        SidebarIconButton(
            icon: "clock.arrow.circlepath",
            tint: Theme.primaryText.opacity(0.7),
            help: "Open the session archive",
            accessibilityLabel: "Open the session archive",
            showsLinkCursor: true
        ) {
            openWindow(id: ArchiveWindow.sceneID)
        }
    }

    // MARK: - Session capsule

    /// Pure mapping (unit-tested): phase → capsule presentation + ASR dot.
    private var status: SidebarStatus {
        SidebarStatus.map(
            phase: model.phase, isCheckingModel: model.isCheckingModel,
            archiveOpen: model.pane.openSessionID != nil,
            importLocked: model.importLockActive,
            modelUpdateInFlight: model.hasActiveModelUpdate,
            isRuntimeQuarantined: model.isRuntimeQuarantined,
            updatingModelName: ASRModelChoice.haas.displayName
        )
    }

    /// The capsule plus its round companions: the pause/resume toggle while a
    /// session is live, the close (x) while an archived session is open, and
    /// the clear (x) while a stopped transcript can be cleared.
    private var sessionRow: some View {
        capsuleRow
    }

    private var capsuleRow: some View {
        HStack(spacing: 8) {
            sessionButton
            if status.showsPauseButton {
                CapsuleRoundButton(
                    systemImage: model.phase == .paused ? "play.fill" : "pause.fill",
                    help: model.phase == .paused ? "Resume capture" : "Pause capture"
                ) {
                    if model.phase == .running {
                        model.pause()
                    } else if model.phase == .paused {
                        model.resume()
                    }
                }
            }
            if status.showsCloseArchive {
                CapsuleRoundButton(systemImage: "xmark", help: "Close the archive") {
                    model.closeArchive()
                }
            }
            ClearTranscriptButton(model: model, onClearRequest: onClearTranscriptRequest)
        }
    }

    private var sessionButton: some View {
        Button {
            if status.isLiveSession {
                onStopRequest()
            } else {
                onStartRequest()
            }
        } label: {
            Label(status.sessionTitle, systemImage: status.sessionIcon)
                .font(.system(size: 14, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    Capsule().fill(status.isLiveSession ? Theme.Gradients.stop : Theme.Gradients.start)
                )
                .foregroundStyle(.white)
                .pointerStyle(.link)
        }
        .buttonStyle(.plain)
        .disabled(status.isSessionDisabled)
        .help(status.sessionDisabledHelp ?? "")
        .accessibilityHint(status.sessionDisabledHelp ?? "")
    }

    // MARK: - Annotation picker

    private var annotationPicker: some View {
        ModePicker(
            help: "Reading annotation for the Japanese text — romaji and furigana are mutually exclusive",
            modes: ReadingAnnotation.allCases, selection: $readingAnnotation,
            label: \.label
        )
    }

    private var cursorPicker: some View {
        ModePicker(
            help: "Click behavior for Japanese text — Copy places the clicked word on the pasteboard; Dictionary opens a lookup",
            modes: CursorMode.allCases, selection: $cursorMode,
            label: \.label
        )
    }
}

// MARK: - Export menu

/// Sidebar transcript export: the copy/export menu plus the save-panel
/// presentation. Its own view so the transcript-entry observation behind
/// the menu's enabled state stays out of `SidebarView.body`.
private struct SidebarExportMenu: View {
    let model: AppModel

    @State private var exportPresented = false
    @State private var exportFormat: SessionExporter.Format = .txt
    @State private var exportData: Data?

    var body: some View {
        Menu {
            Button("Copy transcript") {
                model.copyTranscript()
            }
            .disabled(!model.isExportable)

            Divider()

            ForEach(SessionExporter.Format.allCases) { format in
                Button("Export \(format.rawValue)…") {
                    runExport(format)
                }
                .disabled(!model.isExportable)
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .disabled(!model.isExportable)
        .frame(width: 34, height: 32)
        .cardSurface(radius: 9)
        .hoverHighlight(
            RoundedRectangle(cornerRadius: 9, style: .continuous),
            isEnabled: model.isExportable
        )
        .help("Copy or export the session transcript")
        .fileExporter(
            isPresented: $exportPresented,
            document: exportData.map { data in ExportDocument(data: data) },
            contentTypes: [exportFormat.contentType],
            // An opened archive's name (sanitized) when it has one; the
            // shared default otherwise.
            defaultFilename: "\(model.exportFilenameBase).\(exportFormat.fileExtension)"
        ) { result in
            if case let .failure(error) = result {
                postExportFailure(error)
            }
        }
    }

    /// The one export-failure toast: the exporter's own failure and the
    /// export build's failure report the same way.
    private func postExportFailure(_ error: Error) {
        model.toasts.post(
            key: ToastKey.exportFailed, style: .yellowAuto,
            title: "Export failed", body: error.localizedDescription
        )
    }

    private func runExport(_ format: SessionExporter.Format) {
        do {
            exportFormat = format
            exportData = try model.export(format: format)
            exportPresented = true
        } catch {
            postExportFailure(error)
        }
    }
}

// MARK: - Cards

extension SidebarView {

    /// Which cards the sidebar shows per cursor mode: `.dictionary` swaps
    /// ENGINES + AUDIO for the DICTIONARY card; SESSION shows in every mode
    /// (below the `Spacer`, outside this set). Pure for tests.
    struct CardVisibility: Equatable {
        let engines: Bool
        let audio: Bool
        let dictionary: Bool

        static let enginePair = CardVisibility(engines: true, audio: true, dictionary: false)
        static let dictionaryMode = CardVisibility(engines: false, audio: false, dictionary: true)
    }

    static func showsCards(for cursorMode: CursorMode) -> CardVisibility {
        switch cursorMode {
        case .dictionary: .dictionaryMode
        default: .enginePair
        }
    }

    @ViewBuilder
    private var modeCards: some View {
        let visibility = Self.showsCards(for: cursorMode)
        if visibility.dictionary {
            // The card's internal GeometryReader slot claims the free
            // sidebar space (its senses list scrolls within it); priority
            // keeps the trailing `Spacer` at its minimum.
            DictionaryCardView(
                model: model,
                onFavoriteRemovalRequest: onFavoriteRemovalRequest
            )
            .layoutPriority(1)
            .padding(.bottom, 12)
        } else {
            enginesCard
                .padding(.bottom, 12)
            audioCard
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        KickerLabel(text)
            .padding(.top, 24)
            .padding(.bottom, 8)
    }

    private var enginesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            KickerLabel("ENGINES")

            engineRow(
                title: "ASR · \(asrTitleName)",
                detail: asrDetail, detailColor: asrDetailColor, dotColor: dotColor(status.asrDot)
            )
            .help(asrDetailHelp)
            engineRow(
                title: "Translation · \(translationEngineName)",
                detail: translationDetail, detailColor: Theme.secondaryText,
                dotColor: translationDotColor
            )
        }
        .padding(14)
        .cardSurface()
    }

    /// While an import is staged or running, the ENGINES card summarizes
    /// the import's picks instead of the Settings selection, so the card
    /// never contradicts the staging panel.
    private var asrTitleName: String {
        if let staging = model.importStaging {
            return staging.picks.modelChoice.displayName
        }
        return model.asrModelSettings.selected.displayName
    }

    private var asrDetail: String {
        if let staging = model.importStaging {
            return model.resolvedModelName(for: staging.picks.modelChoice)
        }
        if let failure = model.asrEngineFailure {
            // A mock substitute must read as one: its transcripts are not the
            // native engine's output.
            return model.engineIsMock
                ? "\(failure.shortDescription) (mock transcripts)"
                : failure.shortDescription
        }
        return model.engineIsMock
            ? "Mock transcriber (no model)"
            : model.resolvedModelName(for: model.asrModelSettings.selected)
    }

    private var asrDetailColor: Color {
        // The staging row summarizes the import pick, never the live
        // engine's failure color.
        if model.importStaging != nil {
            return Theme.secondaryText
        }
        if model.asrEngineFailure != nil {
            return model.engineIsMock ? Theme.dotYellow : Theme.liveRed
        }
        return model.engineIsMock ? Theme.dotYellow : Theme.secondaryText
    }

    /// The full captured reason (for an unloadable runtime, the `dlerror`
    /// text) behind the row's short label; a mock substitute also names the
    /// placeholder text it produces.
    private var asrDetailHelp: String {
        if let staging = model.importStaging {
            return "CrispASR · \(model.resolvedModelName(for: staging.picks.modelChoice))"
        }
        if let failure = model.asrEngineFailure {
            let reason = failure.errorDescription ?? failure.localizedDescription
            return model.engineIsMock
                ? "\(reason) Transcripts are placeholder text in development builds."
                : reason
        }
        if model.engineIsMock {
            return "The mock transcriber generates placeholder text in development builds: no native ASR model is resolved."
        }
        return "CrispASR · \(model.resolvedModelName(for: model.asrModelSettings.selected))"
    }

    /// The coordinator's live translation runtime snapshot — the one source
    /// for engine, provider, worker attachment and the fallback latch. The
    /// queue's status is its own value (`translationStatus`), not a field of
    /// this snapshot.
    private var runtime: TranslationRuntime {
        model.translationSession.runtime
    }

    /// The latched Apple fallback stays visible after the fresh Apple run
    /// publishes `.ready` — otherwise "On-device (fallback)" would flash for
    /// under a second and the card would read as healthy green.
    private var translationFallbackLatched: Bool {
        runtime.isAppleFallbackLatched
    }

    /// The archive plan's displayed provider while an import holds the
    /// pane: the staging target and pick while translating, the live
    /// Settings target and selection while the toggle is off. A filtered
    /// Apple tier reads as the engine the import will actually use.
    private var stagingDisplayedProvider: RetranslateEngine? {
        guard let staging = model.importStaging else { return nil }
        return staging.displayedProvider(model: model)
    }

    /// Names the engine actually attached to the queue: an external run
    /// names `activeExternalProvider` (recorded at attachment time), never
    /// the picker — a mid-session selection change must not relabel an
    /// engine the queue isn't using. While an import holds the pane, the
    /// archive plan's displayed provider for the staging picks instead.
    private var translationEngineName: String {
        if let provider = stagingDisplayedProvider {
            return FileImportUICopy.providerName(provider)
        }
        return SidebarStatus.translationEngineName(
            activeEngine: runtime.engine,
            externalProvider: runtime.externalProvider,
            selectedProvider: model.translationSettings.selectedProvider,
            appleHighFidelity: model.translationSession.appleHighFidelity
        )
    }

    private var translationDetail: String {
        if let provider = stagingDisplayedProvider {
            return FileImportUICopy.isExternal(provider) ? "External" : "On-device"
        }
        return SidebarStatus.translationDetail(
            status: model.translationSession.translationStatus,
            activeEngine: runtime.engine,
            fallbackActive: translationFallbackLatched
        )
    }

    private var translationDotColor: Color {
        dotColor(TranslationPill.map(
            status: model.translationSession.translationStatus,
            activeEngine: runtime.engine,
            fallbackActive: translationFallbackLatched
        ).tone)
    }

    private func dotColor(_ tone: SidebarStatus.DotTone) -> Color {
        switch tone {
        case .green: Theme.dotGreen
        case .yellow: Theme.dotYellow
        case .red: Theme.liveRed
        case .neutral: Theme.secondaryText
        }
    }

    private func engineRow(
        title: String, detail: String, detailColor: Color, dotColor: Color
    ) -> some View {
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(detailColor)
            }
            Spacer()
        }
    }

    private var audioCard: some View {
        AudioCardView(state: model.audioLevel)
    }

    // The SESSION card is its own `SidebarSessionCard` view so the latency
    // and transcript reads behind its stats stay local to the card.
}

// MARK: - Toolbar

extension SidebarView {

    private var toolbar: some View {
        HStack(spacing: 8) {
            SidebarExportMenu(model: model)
            overlayToggleButton
            Spacer()
            scaleStepper
            settingsButton
        }
    }

    /// The floating overlays are live-session chrome: forced hidden and
    /// untogglable while an archived session fills the pane.
    private var overlayToggleButton: some View {
        SidebarIconButton(
            icon: "rectangle.on.rectangle",
            tint: model.anyOverlayVisible ? Theme.accentPink : Theme.primaryText.opacity(0.7),
            help: model.pane.openSessionID != nil
                ? "Unavailable in archive mode"
                : "Show or hide the floating overlays (subtitle + translations)",
            disabled: model.pane.openSessionID != nil
        ) {
            model.toggleOverlays()
        }
    }

    private var settingsButton: some View {
        SidebarIconButton(
            icon: "gearshape",
            tint: isSettingsOpen ? Theme.accentPink : Theme.primaryText.opacity(0.7),
            help: "Settings"
        ) {
            toggleSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if SettingsWindowController.isSettingsWindow(note.object) {
                isSettingsOpen = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if SettingsWindowController.isSettingsWindow(note.object) {
                isSettingsOpen = false
                settingsClosedAt = .now
            }
        }
    }

    private func toggleSettings() {
        if let settingsClosedAt,
           settingsClosedAt.duration(to: .now) < .milliseconds(500)
        {
            return
        }
        isSettingsOpen = true
        openSettings()
    }

    private var scaleStepper: some View {
        HStack(spacing: 0) {
            stepButton("minus", isLeading: true, isEnabled: uiScale != .percent75) {
                uiScale = uiScale.step(-1)
            }
            .accessibilityLabel("Decrease text size")

            Text(uiScale.label)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 40, height: 32)
                .background(Theme.tileFill)
                .help("Text size for the transcript pane, live strip and floating overlays")

            stepButton("plus", isLeading: false, isEnabled: uiScale != .percent200) {
                uiScale = uiScale.step(1)
            }
            .accessibilityLabel("Increase text size")
        }
    }

    private func stepButton(
        _ systemImage: String, isLeading: Bool, isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.primaryText.opacity(0.7))
                .frame(width: 26, height: 32)
                .background(
                    Theme.cardFill.clipShape(stepShape(isLeading: isLeading))
                )
                .overlay(alignment: isLeading ? .trailing : .leading) {
                    Rectangle().fill(Theme.divider).frame(width: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .hoverHighlight(stepShape(isLeading: isLeading), isEnabled: isEnabled)
    }

    private func stepShape(isLeading: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isLeading ? 9 : 0,
            bottomLeadingRadius: isLeading ? 9 : 0,
            bottomTrailingRadius: isLeading ? 0 : 9,
            topTrailingRadius: isLeading ? 0 : 9,
            style: .continuous
        )
    }
}

/// One sidebar toolbar icon button: a 34×32 card-surface glyph with the
/// shared hover wash. Sites differ only in icon, tint, help, and the
/// optional accessibility label, link cursor, and disabled state (a
/// disabled button also loses its hover wash).
private struct SidebarIconButton: View {
    let icon: String
    let tint: Color
    let help: String
    var accessibilityLabel: String?
    var showsLinkCursor = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        if let accessibilityLabel {
            button.accessibilityLabel(accessibilityLabel)
        } else {
            button
        }
    }

    private var button: some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 34, height: 32)
                .cardSurface(radius: 9)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(
            RoundedRectangle(cornerRadius: 9, style: .continuous),
            isEnabled: !disabled
        )
        .disabled(disabled)
        .pointerStyle(showsLinkCursor ? .link : nil)
        .help(help)
    }
}

/// The capsule row's clear-transcript x. Its own view so the transcript
/// read behind its visibility stays local to the button instead of
/// re-running the whole sidebar on every appended sentence — the
/// `SidebarSessionCard` precedent. It reads the model's one predicate
/// (`canClearTranscript`), so sidebar visibility and the action can no
/// longer drift.
private struct ClearTranscriptButton: View {
    let model: AppModel
    let onClearRequest: () -> Void

    var body: some View {
        if model.canClearTranscript {
            CapsuleRoundButton(systemImage: "xmark", help: "Clear transcript") {
                onClearRequest()
            }
        }
    }
}

/// Round companion chrome (pause/resume, close archive, clear transcript):
/// card fill with a hairline stroke, sized to the capsule row.
private struct CapsuleRoundButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
                .frame(width: 40, height: 40)
                .background(
                    Circle()
                        .fill(Theme.cardFill)
                        .overlay(Circle().stroke(Theme.cardStroke))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(Circle())
        .pointerStyle(.link)
        .help(help)
        .accessibilityLabel(help)
    }
}
