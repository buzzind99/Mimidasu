import SwiftUI

/// Floating HUD content: the in-flight JP partial in `HUDLiveSection` above
/// the divider, the displayed translated entry (JP + target language) in
/// `HUDCompletedSection` below. Each section follows only the state it
/// renders: a live partial tick re-renders the partial section alone, an
/// entries or pin change re-renders the completed section alone, and a
/// cursor-mode change refreshes the completed section; annotation and scale
/// changes refresh both. Hosted by `HUDHostingView` (HUDWindow.swift)
/// inside `HUDPanel` (OverlayPanel.swift).
struct HUDView: View {
    var model: AppModel
    var live: LivePartialState
    @ObservedObject var panel: HUDPanel
    @AppStorage(UIScale.storageKey) private var uiScale = AppStorageDefaults.uiScale

    /// Set on offscreen measurement copies: fixes the layout width so the
    /// measured ideal height reflects text wrapped at the real HUD width.
    var fixedWidth: CGFloat?

    var body: some View {
        if let fixedWidth {
            hudContent.frame(width: fixedWidth, alignment: .topLeading)
        } else {
            hudContent
        }
    }

    private var hudContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            // While a file import runs, the HUD summarizes its progress
            // rail instead of the live-session surfaces: no partial is
            // being captured and no sentence is landing on the pane.
            if let staging = model.importStaging,
               let summary = FileImportUICopy.hudSummary(
                   jobState: staging.jobState,
                   progress: staging.progress,
                   isProbing: staging.isProbing,
                   probeFailed: stagingProbeFailed(staging),
                   phase2Pending: model.pendingImportPhase2Confirmation
               )
            {
                Text(summary)
                    .font(.system(size: 13 * uiScale.factor))
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .topLeading)
            } else {
                HUDLiveSection(model: model, live: live)
                    .padding(.bottom, 8)
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 1)
                    .padding(.bottom, 8)
                HUDCompletedSection(model: model)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlayCardSurface(
            locked: panel.locked,
            backgroundOpacity: model.overlaySettings.backgroundOpacity,
            panelOpacity: model.overlaySettings.panelOpacity
        ) { newPanelOpacity in
            panel.alphaValue = OverlayPresentation.alpha(newPanelOpacity)
        }
        .frame(minWidth: 360, minHeight: 170)
        .overlay(alignment: .topTrailing) { headerButtons }
    }

    /// Whether the staged import's probe was refused, either by the
    /// staging probe itself or by a failure the job recorded on staging.
    private func stagingProbeFailed(_ staging: FileImportStaging) -> Bool {
        if staging.failureReason != nil {
            return true
        }
        if case .failed = staging.probeOutcome {
            return true
        }
        return false
    }

    /// Top-trailing cluster: padlock beside a trailing column of the close
    /// button (hides the subtitle overlay; the translation overlay stays
    /// up) over the translation-overlay toggle (tinted with the
    /// translation color while the overlay is on screen). The hosting
    /// view's unlock region mirrors this cluster so all three stay
    /// clickable while locked.
    private var headerButtons: some View {
        OverlayHeaderButtons(
            locked: panel.locked,
            onToggleLock: { panel.locked.toggle() },
            lockedHelp: "Unlock to move/resize (HUD is click-through when locked)",
            trailing: [
                OverlayHeaderButton(
                    icon: "xmark", weight: .semibold, tint: .secondary,
                    help: "Hide subtitle overlay",
                    action: { model.hideHUD() }
                ),
                OverlayHeaderButton(
                    icon: "translate", weight: nil,
                    tint: model.translationOverlayVisible ? Theme.translationTeal : .secondary,
                    help: "Show or hide the translation-only overlay",
                    action: { model.toggleTranslationOverlay() }
                )
            ]
        )
    }
}

/// In-flight JP partial: the only section that follows the live partial
/// state, so partial ticks re-render this leaf alone.
private struct HUDLiveSection: View {
    let model: AppModel
    let live: LivePartialState
    @AppStorage(ReadingAnnotation.storageKey) private var readingAnnotation = AppStorageDefaults.readingAnnotation
    @AppStorage(UIScale.storageKey) private var uiScale = AppStorageDefaults.uiScale

    var body: some View {
        // The matcher handed to `RubyTextView` resolves membership when a
        // surface renders; this read keeps the section's dependence on
        // favorite state explicit. The HUD passes no `onLookup`, so it never
        // reaches the segmented path, and in None annotation the surface
        // stays on the plain fallback.
        _ = model.favorites.snapshot
        return Group {
            if !live.partial.isEmpty {
                // RubyTextView renders .none as plain text, so one call
                // covers every annotation mode.
                RubyTextView(
                    text: live.partial,
                    annotation: readingAnnotation,
                    surfaceFont: .system(size: 22 * uiScale.factor, weight: .medium),
                    annotationFont: .system(size: 13 * uiScale.factor, design: .monospaced),
                    furiganaFont: .system(size: 15 * uiScale.factor, design: .monospaced),
                    annotationColor: Theme.hudAnnotation,
                    reservesAnnotationLine: true,
                    // Growing partial revisions never repeat — don't churn
                    // the annotator cache with them.
                    cachesSegments: false,
                    annotationEpoch: model.dictionaryRevision,
                    isFavoriteSegment: model.favoriteSegmentMatcher
                )
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Listening…")
                    .font(.system(size: 13 * uiScale.factor))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .topLeading)
    }
}

/// Latest (or history-pinned) translated entry: owns the entries filter and
/// the history controls, so entries, pin, and cursor-mode writes refresh this
/// section without re-running the partial section (annotation and scale
/// refresh both sections).
private struct HUDCompletedSection: View {
    let model: AppModel
    @AppStorage(ReadingAnnotation.storageKey) private var readingAnnotation = AppStorageDefaults.readingAnnotation
    @AppStorage(CursorMode.storageKey) private var cursorMode = AppStorageDefaults.cursorMode
    @AppStorage(UIScale.storageKey) private var uiScale = AppStorageDefaults.uiScale

    var body: some View {
        // This section hands the favorite matcher to the JP text surface
        // below, so it reads the snapshot itself to keep favorite changes
        // refreshing this section's JP text; the partial section's read does
        // not cover this section.
        _ = model.favorites.snapshot
        return Group {
            let entries = model.translatedEntries
            if entries.isEmpty {
                Text("Waiting for the first sentence…")
                    .font(.system(size: 13 * uiScale.factor))
                    .foregroundStyle(.tertiary)
            } else {
                HStack(alignment: .center, spacing: 6) {
                    entryView(displayedEntry(in: entries))
                    historyButtons(entries: entries)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The pinned entry while browsing history; otherwise (nil pin, or a pin
    /// that no longer resolves) the latest translated entry. Scans
    /// newest-first: sentence indexes grow monotonically, so the match —
    /// the newest entry in the common no-pin case — sits at the tail.
    private func displayedEntry(in entries: [SessionEntry]) -> SessionEntry {
        guard let index = HUDHistory.displayedIndex(in: entries, pinned: model.hudPinnedIndex) else {
            return entries[entries.count - 1]
        }
        return entries.last(where: { entry in entry.sentence.index == index })
            ?? entries[entries.count - 1]
    }

    private func entryView(_ entry: SessionEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if readingAnnotation != .none {
                Text(entry.startTimestamp)
                    .font(ScaledFont.caption(uiScale.factor).monospacedDigit())
                    .foregroundStyle(Theme.hudTimestamp)
                jpText(of: entry)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.startTimestamp)
                        .font(ScaledFont.caption(uiScale.factor).monospacedDigit())
                        .foregroundStyle(Theme.hudTimestamp)
                    jpText(of: entry)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let en = entry.joinedTranslations {
                Text(en)
                    .font(.system(size: 13 * uiScale.factor))
                    .foregroundStyle(.teal)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Shared JP text call (RubyTextView renders .none as plain text). The
    /// section body reads the favorite snapshot, so this surface refreshes
    /// with favorite changes without a read of its own.
    private func jpText(of entry: SessionEntry) -> some View {
        RubyTextView(
            text: entry.sentence.text,
            annotation: readingAnnotation,
            surfaceFont: .system(size: 14 * uiScale.factor),
            annotationFont: .system(size: 11 * uiScale.factor, design: .monospaced),
            furiganaFont: .system(size: 11 * uiScale.factor, design: .monospaced),
            annotationColor: Theme.hudAnnotation,
            cursorMode: cursorMode,
            onCopy: { text in model.copySnippet(text) },
            annotationEpoch: model.dictionaryRevision,
            isFavoriteSegment: model.favoriteSegmentMatcher
        )
        .foregroundStyle(.white)
    }

    /// Right-side history stack, vertically centered against the entry.
    /// Down = newer (disabled at latest, so the cursor follows new
    /// translations); up = older (pins to that exact sentence, so new
    /// translations never move the view). Double chevrons jump to the ends:
    /// oldest (pins the first entry) and newest (clears the pin, re-follows
    /// latest).
    private func historyButtons(entries: [SessionEntry]) -> some View {
        VStack(spacing: 2) {
            historyButton(
                icon: "chevron.up.2",
                help: "Oldest translation",
                disabled: !HUDHistory.canJumpToOldest(entries: entries, pinned: model.hudPinnedIndex)
            ) {
                model.hudPinnedIndex = entries.first?.sentence.index
            }
            historyButton(
                icon: "chevron.up",
                help: "Older translation",
                disabled: !HUDHistory.canStepOlder(entries: entries, pinned: model.hudPinnedIndex)
            ) {
                cycleHistory(entries: entries, step: -1)
            }
            historyButton(
                icon: "chevron.down",
                help: "Newer translation",
                disabled: !HUDHistory.canStepNewer(entries: entries, pinned: model.hudPinnedIndex)
            ) {
                cycleHistory(entries: entries, step: 1)
            }
            historyButton(
                icon: "chevron.down.2",
                help: "Newest translation",
                disabled: !HUDHistory.canJumpToNewest(entries: entries, pinned: model.hudPinnedIndex)
            ) {
                model.hudPinnedIndex = nil
            }
        }
    }

    /// Steps the pin one translated entry up/down. Stepping onto the newest
    /// entry clears the pin (re-follows latest, re-disabling up).
    private func cycleHistory(entries: [SessionEntry], step: Int) {
        model.hudPinnedIndex = HUDHistory.cycle(
            entries: entries, pinned: model.hudPinnedIndex, step: step
        )
    }

    private func historyButton(
        icon: String, help: String, disabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(disabled ? .tertiary : .secondary)
                .frame(width: 16, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { _ in }
        .pointerStyle(disabled ? nil : .link)
        .disabled(disabled)
        .accessibilityLabel(help)
        .help(help)
    }
}
