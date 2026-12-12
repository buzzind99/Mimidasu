import AppKit
import SwiftUI

/// OVERLAY settings card: placement and appearance for the subtitle HUD
/// and the translation overlay. Collapsed it is only the kicker and the
/// show/hide toggle; expanded it edits the overlay settings store directly
/// (every binding writes through, clamping and persisting in the store)
/// while two movable dummy panels mirror the sizes, anchors, and
/// opacities on screen. Dragging or resizing a dummy writes its frame
/// back into the same store, so the card is a live placement editor.
struct SettingsOverlayCard: View {
    let model: AppModel
    @Bindable private var overlay: OverlaySettings
    /// Ephemeral expansion state: never persisted, and reset on every
    /// Settings visit by the becoming-key receiver below.
    @State private var expanded = false
    /// Whether the next Settings becoming-key is a reopen (the window was
    /// closed since the last key) rather than a sheet present/dismiss
    /// cycle re-keying the still-open window. Set on window close below;
    /// only a reopen collapses the card, so dismissing a sheet from
    /// another card never folds an in-progress edit.
    @State private var collapsePending = true

    init(model: AppModel) {
        self.model = model
        _overlay = Bindable(wrappedValue: model.overlaySettings)
    }

    /// The visible frame the size slider ranges cap against, resolved
    /// through the shared editor capture: the key window's screen, else
    /// the main screen, else the first screen there is, else the fixed
    /// fallback — the same capture the dummy controller takes at show.
    private var displayVisibleFrame: CGRect {
        OverlayPresentation.editorShowVisibleFrame(
            keyWindowScreen: NSApplication.shared.keyWindow?.screen?.visibleFrame,
            main: NSScreen.main?.visibleFrame,
            firstScreen: NSScreen.screens.first?.visibleFrame
        )
    }

    /// The size ranges capped against this display, shared by each
    /// slider's range and its readout: the readout shows the effective
    /// (capped) size the dummy renders, which differs from the stored
    /// size only when the stored size exceeds this display's cap.
    private var cappedHUDWidthRange: ClosedRange<Double> {
        OverlaySettings.cappedRange(
            OverlaySettings.hudWidthRange, displayDimension: Double(displayVisibleFrame.width)
        )
    }

    private var cappedTranslationWidthRange: ClosedRange<Double> {
        OverlaySettings.cappedRange(
            OverlaySettings.translationWidthRange,
            displayDimension: Double(displayVisibleFrame.width)
        )
    }

    private var cappedTranslationHeightRange: ClosedRange<Double> {
        OverlaySettings.cappedRange(
            OverlaySettings.translationHeightRange,
            displayDimension: Double(displayVisibleFrame.height)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                KickerLabel("OVERLAY", color: Palette.label)
                Spacer()
                toggleButton
            }
            if expanded {
                expandedSections
            }
        }
        .padding(16)
        .cardSurface(shadow: Palette.cardShadow)
        // The Settings scene keeps its window — and this card's @State —
        // cached after close, so becoming key after a real close is the
        // reopen signal that collapses the card back to its resting state
        // and hides the dummies with it. A sheet present/dismiss cycle
        // also re-keys the still-open window, so only a close-armed
        // becoming-key collapses (the same pending-reset shape the
        // Settings carousel uses). Appearing alone cannot own the
        // collapse either: this view also appears when it merely scrolls
        // into view, which must not fold an in-progress edit.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow,
                  SettingsWindowController.isSettingsWindow(window)
            else { return }
            if collapsePending {
                expanded = false
                collapsePending = false
                OverlayDummyWindowController.shared.hide()
            }
        }
        // Closing Settings hides the dummies with the window: the cached
        // scene keeps this view mounted, so disappearance alone cannot be
        // trusted to fire on close. Arming the collapse here also makes
        // the next becoming-key a reopen.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let window = note.object as? NSWindow,
                  SettingsWindowController.isSettingsWindow(window)
            else { return }
            collapsePending = true
            // Fold now, not just on reopen: the cached card stays
            // expanded across the close, and its on-appear re-show would
            // otherwise race the reopen collapse and flash the dummies.
            expanded = false
            OverlayDummyWindowController.shared.hide()
        }
        // Belt-and-braces for hierarchy teardown. Scrolling does not
        // detach this card (the Settings column is an eager stack), so
        // the dummies simply stay up while the card is scrolled away.
        .onDisappear {
            OverlayDummyWindowController.shared.hide()
        }
        .onAppear {
            if expanded {
                OverlayDummyWindowController.shared.setVisible(true, model: model)
            }
        }
    }

    /// The collapsed card's one action: expands the editor (and brings up
    /// the dummies) or folds it away (and dismisses them).
    private var toggleButton: some View {
        Button {
            toggleExpanded()
        } label: {
            HStack(spacing: 4) {
                Text(expanded ? "Hide overlay settings" : "Show overlay settings")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.secondaryText)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.secondaryText)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
        }
        .buttonStyle(.plain)
        .settingsLinkCursor()
        .accessibilityLabel(expanded ? "Hide overlay settings" : "Show overlay settings")
    }

    private func toggleExpanded() {
        expanded.toggle()
        if expanded {
            // Expanding by hand is live editing, not a reopen: the next
            // sheet-cycle re-key must not collapse it.
            collapsePending = false
            OverlayDummyWindowController.shared.setVisible(true, model: model)
        } else {
            OverlayDummyWindowController.shared.hide()
        }
    }

    /// Every dummy refresh outside a slider's own binding goes through
    /// here, so the card never touches window geometry directly.
    private func applySettings() {
        OverlayDummyWindowController.shared.applySettings(model: model)
    }

    /// The size-change handlers' refresh: the same apply, except a dummy
    /// resting where its own write-back left it keeps that frame (see the
    /// controller's echo entry point). Slider ticks change the computed
    /// size, so they never match the preserved shape and always apply.
    private func applySettingsAfterStoreWrite() {
        OverlayDummyWindowController.shared.applySettingsAfterStoreWrite(model: model)
    }

    // MARK: - Expanded sections

    private var expandedSections: some View {
        VStack(alignment: .leading, spacing: 16) {
            hudSection
            translationSection
            sharedSection
            resetButton
        }
    }

    private var hudSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("Subtitle overlay")
            VStack(alignment: .leading, spacing: 6) {
                Text("Anchor")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.secondaryText)
                anchorPicker(selection: $overlay.hudAnchor) {
                    overlay.hudOffsetX = 0
                    overlay.hudOffsetY = 0
                    applySettings()
                }
            }
            sliderRow(SliderRowSpec(
                title: "Width",
                value: $overlay.hudWidth,
                range: cappedHUDWidthRange,
                step: 10,
                showsStepper: true,
                valueText: pointsText(min(overlay.hudWidth, cappedHUDWidthRange.upperBound))
            ))
            checkboxToggle(title: "Locked by default", isOn: $overlay.hudLockedByDefault)
        }
        .onChange(of: overlay.hudWidth) { _, _ in
            applySettingsAfterStoreWrite()
        }
    }

    private var translationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("Translation overlay")
            VStack(alignment: .leading, spacing: 6) {
                Text("Anchor")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.secondaryText)
                anchorPicker(selection: $overlay.translationAnchor) {
                    overlay.translationOffsetX = 0
                    overlay.translationOffsetY = 0
                    applySettings()
                }
            }
            sliderRow(SliderRowSpec(
                title: "Width",
                value: $overlay.translationWidth,
                range: cappedTranslationWidthRange,
                step: 10,
                showsStepper: true,
                valueText: pointsText(
                    min(overlay.translationWidth, cappedTranslationWidthRange.upperBound)
                )
            ))
            sliderRow(SliderRowSpec(
                title: "Height",
                value: $overlay.translationHeight,
                range: cappedTranslationHeightRange,
                step: 10,
                showsStepper: true,
                valueText: pointsText(
                    min(overlay.translationHeight, cappedTranslationHeightRange.upperBound)
                )
            ))
            checkboxToggle(
                title: "Locked by default", isOn: $overlay.translationLockedByDefault
            )
            checkboxToggle(
                title: "Open translation overlay by default",
                isOn: $overlay.translationOpenByDefault
            )
        }
        .onChange(of: overlay.translationWidth) { _, _ in
            applySettingsAfterStoreWrite()
        }
        .onChange(of: overlay.translationHeight) { _, _ in
            applySettingsAfterStoreWrite()
        }
    }

    private var sharedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("Both overlays")
            sliderRow(SliderRowSpec(
                title: "Background opacity",
                value: $overlay.backgroundOpacity,
                range: OverlaySettings.backgroundOpacityRange,
                step: 0.05,
                showsStepper: false,
                valueText: percentText(overlay.backgroundOpacity)
            ))
            sliderRow(SliderRowSpec(
                title: "Panel opacity",
                value: $overlay.panelOpacity,
                range: OverlaySettings.panelOpacityRange,
                step: 0.05,
                showsStepper: false,
                valueText: percentText(overlay.panelOpacity)
            ))
        }
    }

    private var resetButton: some View {
        SettingsPill(label: "Reset overlay defaults", action: {
            overlay.reset()
            applySettings()
        })
    }

    // MARK: - Pieces

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Palette.primaryText)
    }

    /// A 3×3 anchor picker: rows run top to bottom of the screen in
    /// AppKit's y-up terms (topLeading through bottomTrailing). Picking a
    /// cell resets the panel's offsets to zero, so the panel snaps flush
    /// to the clicked anchor; dragging a dummy afterwards fine-tunes the
    /// inset from there.
    private func anchorPicker(
        selection: Binding<OverlayAnchor>, onChange: @escaping () -> Void
    ) -> some View {
        let rows: [[OverlayAnchor]] = [
            [.topLeading, .top, .topTrailing],
            [.leading, .center, .trailing],
            [.bottomLeading, .bottom, .bottomTrailing]
        ]
        return VStack(spacing: 6) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(spacing: 6) {
                    ForEach(rows[rowIndex], id: \.self) { anchor in
                        anchorCell(anchor, selection: selection, onChange: onChange)
                    }
                }
            }
        }
        .help("Drag a preview overlay to set its default position, or click an anchor to snap it there.")
    }

    private func anchorCell(
        _ anchor: OverlayAnchor,
        selection: Binding<OverlayAnchor>,
        onChange: @escaping () -> Void
    ) -> some View {
        let selected = selection.wrappedValue == anchor
        return Button {
            selection.wrappedValue = anchor
            onChange()
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Palette.accent : Palette.tileFill)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(selected ? Palette.accent : Palette.cardStroke)
                if selected {
                    Circle()
                        .fill(.white)
                        .frame(width: 6, height: 6)
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsLinkCursor()
        .accessibilityLabel(anchor.accessibilityName)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// One slider row's inputs, bundled so the row builder stays a
    /// one-parameter call.
    private struct SliderRowSpec {
        let title: String
        let value: Binding<Double>
        let range: ClosedRange<Double>
        let step: Double
        let showsStepper: Bool
        let valueText: String
    }

    /// Label, slider, optional stepper, and the value readout on one row.
    /// The binding writes the store directly (clamped there); size rows
    /// additionally refresh the dummies through their change handlers.
    private func sliderRow(_ spec: SliderRowSpec) -> some View {
        HStack(spacing: 8) {
            Text(spec.title)
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.secondaryText)
                .frame(width: 118, alignment: .leading)
            Slider(value: spec.value, in: spec.range, step: spec.step)
                .accentColor(Palette.accent)
                .settingsLinkCursor()
            if spec.showsStepper {
                Stepper(value: spec.value, in: spec.range, step: spec.step) {
                    Text(spec.title)
                }
                .labelsHidden()
                .accentColor(Palette.accent)
                .settingsLinkCursor()
            }
            Text(spec.valueText)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(Palette.secondaryText)
                .frame(width: 52, alignment: .trailing)
        }
    }

    /// A settings toggle in the accent checkbox style.
    private func checkboxToggle(title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.secondaryText)
        }
        .toggleStyle(AccentCheckboxStyle())
    }

    private func pointsText(_ value: Double) -> String {
        "\(Int(value)) pt"
    }

    private func percentText(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}

/// Checkbox toggle style in the settings palette: an accent-filled box
/// with a white checkmark when on, a card-fill box with a hairline stroke
/// when off. The whole row is the hit target.
private struct AccentCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 8) {
                box(checked: configuration.isOn)
                configuration.label
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsLinkCursor()
    }

    private func box(checked: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(checked ? Palette.accent : Palette.cardFill)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(checked ? Palette.accent : Palette.cardStroke)
            if checked {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 15, height: 15)
    }
}
