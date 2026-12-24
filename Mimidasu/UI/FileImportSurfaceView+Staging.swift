import SwiftUI

/// The staging workspace's two columns: the model cards on the left and
/// the translation rows on the right, split from the staging shell so
/// each declaration stays within its length budget.
extension FileImportStagingView {

    // MARK: - Columns

    /// The two workspace columns under their top divider: an even
    /// split, the translation column behind the vertical divider.
    /// The share is measured from the
    /// width this container is actually proposed (the scroll view's
    /// content width): `containerRelativeFrame` instead measured the
    /// wider window when a sidebar narrowed the pane, spilling the
    /// translation column past the right edge at mid window widths.
    var workspaceColumns: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
            GeometryReader { proxy in
                let totalWidth = proxy.size.width
                HStack(alignment: .top, spacing: 0) {
                    transcriptionColumn
                        .padding(.trailing, 24)
                        .frame(width: totalWidth / 2, alignment: .leading)
                    translationColumn
                        .padding(.leading, 24)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Theme.divider)
                                .frame(width: 1)
                        }
                        .frame(width: totalWidth / 2, alignment: .leading)
                }
            }
            .padding(.top, 16)
        }
        .padding(.top, 17)
    }

    /// The numbered square heading each column: mono numeral on the
    /// soft coral ground.
    func stepBadge(number: String) -> some View {
        Text(number)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(FileImportPalette.coralInk)
            .frame(width: 22, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(FileImportPalette.coralSoft)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(FileImportPalette.coralLine, lineWidth: 1)
            }
    }

    var transcriptionColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                stepBadge(number: "1")
                Text("Transcription")
                    .font(.system(size: 14.5, weight: .bold))
                    .tracking(-0.2)
                    .foregroundStyle(Theme.primaryText)
                Text("Choose a model for this file")
                    .font(.system(size: 10.2))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            .padding(.bottom, 10)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(modelChoices) { choice in
                    modelCard(choice)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var translationColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                stepBadge(number: "2")
                Text("Translation")
                    .font(.system(size: 14.5, weight: .bold))
                    .tracking(-0.2)
                    .foregroundStyle(Theme.primaryText)
                Spacer(minLength: 8)
                Text("Translate after transcription")
                    .font(.system(size: 10.2, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                Toggle("", isOn: translateBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Theme.accentPink)
                    .disabled(picksDisabled)
                    .accessibilityLabel("Translate after transcription")
            }
            .padding(.bottom, 10)
            Text(FileImportUICopy.toggleHelper(
                translateAfter: picks.translateAfter,
                provider: picks.provider,
                targetName: FileImportUICopy.targetName(code: picks.targetLang)
            ))
            .font(.system(size: 10.9))
            .lineSpacing(5)
            .foregroundStyle(Theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 9)
            translationRows
            consentBlock
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The translation rows, dimmed as a block while the toggle is off:
    /// the menus stand disabled and the rows name their Settings source.
    var translationRows: some View {
        VStack(alignment: .leading, spacing: 7) {
            targetRow
            providerRow
        }
        .opacity(picks.translateAfter ? 1 : 0.62)
    }

    // MARK: - Pickers

    func applyPicks(_ mutate: (inout FileImportPicks) -> Void) {
        var updated = picks
        mutate(&updated)
        model.updateStagingPicks(updated)
    }

    func pillLabel(title: String, subtitle: String?) -> some View {
        HStack(spacing: 7) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
                .lineLimit(1)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
        }
        .padding(.leading, 12)
        .padding(.trailing, 11)
        .frame(height: 33)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.tileFill)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The picker order: the default first, then the rest.
    var modelChoices: [ASRModelChoice] {
        [.haas, .lite, .full]
    }

    /// One model card: the radio, the name with its Default tag, the
    /// model file name, and the not-downloaded end note.
    func modelCard(_ choice: ASRModelChoice) -> some View {
        let isAvailable = model.resolvedModel(for: choice) != nil
        let isSelected = choice == picks.modelChoice
        let isDefault = isAvailable && choice == model.asrModelSettings.selected
        return Button {
            applyPicks { updated in updated.modelChoice = choice }
        } label: {
            modelCardContent(choice: choice, isSelected: isSelected, isDefault: isDefault, isAvailable: isAvailable)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Theme.cardFill)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            isSelected ? Theme.accentPink : Theme.divider,
                            lineWidth: 1
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .disabled(!isAvailable || picksDisabled)
        .opacity(isAvailable ? 1 : 0.54)
        .help(isAvailable ? "" : "Download this model in Settings")
        .accessibilityLabel(modelCardLabel(choice: choice, isDefault: isDefault, isAvailable: isAvailable))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The card's face: the radio, the name and subtype stacked, and
    /// the not-downloaded end note when the model is off disk.
    func modelCardContent(
        choice: ASRModelChoice, isSelected: Bool, isDefault: Bool, isAvailable: Bool
    ) -> some View {
        HStack(spacing: 9) {
            modelRadio(isSelected: isSelected)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(choice.displayName)
                        .font(.system(size: 12.3, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                    if isDefault {
                        Text("Default")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Theme.translationTeal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(FileImportPalette.tealSoft))
                    }
                }
                Text(model.resolvedModelName(for: choice))
                    .font(.system(size: 10.2))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if !isAvailable {
                Text("Not downloaded")
                    .font(.system(size: 9.4, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? FileImportPalette.coralInk : FileImportPalette.ink3)
                    .lineLimit(1)
            }
        }
    }

    /// The card's spoken name: the model, its file name, and the
    /// Default or not-downloaded state when either stands.
    func modelCardLabel(choice: ASRModelChoice, isDefault: Bool, isAvailable: Bool) -> String {
        var label = "\(choice.displayName), \(model.resolvedModelName(for: choice))"
        if isDefault {
            label += ", Default"
        }
        if !isAvailable {
            label += ", Not downloaded"
        }
        return label
    }

    /// The card's 16pt radio: a ringed circle, filled coral with a
    /// white check while selected.
    func modelRadio(isSelected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(isSelected ? Theme.accentPink : Color.clear)
                .overlay {
                    Circle()
                        .strokeBorder(
                            isSelected ? Theme.accentPink : Theme.dividerStrong,
                            lineWidth: 1.5
                        )
                }
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 16, height: 16)
    }

    var translateBinding: Binding<Bool> {
        Binding(
            get: { picks.translateAfter },
            set: { on in applyPicks { updated in updated.translateAfter = on } }
        )
    }

    /// Whether the target catalog is still loading for a translate-on pick.
    var targetCatalogLoading: Bool {
        picks.translateAfter && !model.appleTranslationAvailability.isLoaded
    }

    var targetRow: some View {
        HStack(spacing: 8) {
            KickerLabel("TARGET LANGUAGE", size: 8.5)
                .frame(width: 104, alignment: .leading)
            if targetCatalogLoading {
                Text("Loading…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.leading, 12)
                    .frame(height: 33)
            } else {
                Button {
                    showsTargetMenu = true
                } label: {
                    pillLabel(title: shownTargetName, subtitle: nil)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .disabled(!picks.translateAfter || picksDisabled)
                .accessibilityLabel("Target language: \(shownTargetName)")
                .popover(isPresented: $showsTargetMenu) {
                    targetMenuContent
                }
                if !picks.translateAfter {
                    FileImportTagChip(text: "From Settings")
                }
            }
        }
        .frame(minHeight: 34)
    }

    /// The target the row shows: the pick while translating, the Settings
    /// target while the toggle is off.
    var shownTargetName: String {
        picks.translateAfter
            ? FileImportUICopy.targetName(code: picks.targetLang)
            : model.translationSettings.targetLanguage.displayName
    }

    /// The archive plan for the staging target and picked provider, so
    /// a filtered Apple tier resolves to the engine the import runs.
    var providerPlan: RetranslatePlan {
        staging.providerPlan(model: model)
    }

    /// The archive plan for the live Settings target and selection,
    /// shown while the translate toggle is off.
    var settingsProviderPlan: RetranslatePlan {
        staging.settingsProviderPlan(model: model)
    }

    /// The engine the provider row and its picker list show: the
    /// picked plan while translating, the Settings plan while off.
    var shownProvider: RetranslateEngine {
        picks.translateAfter
            ? providerPlan.displayedEngine
            : settingsProviderPlan.displayedEngine
    }

    /// The target picker's popover list: the catalog rows with the
    /// picked target checked; picking one applies and dismisses.
    var targetMenuContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.appleTranslationAvailability.targets) { target in
                Button {
                    applyPicks { updated in updated.targetLang = target.code }
                    showsTargetMenu = false
                } label: {
                    HStack(spacing: 8) {
                        Text(target.displayName)
                        Spacer(minLength: 12)
                        if target.code == picks.targetLang {
                            Image(systemName: "checkmark")
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
            }
        }
        .padding(6)
    }

    /// The provider picker's popover list: every offered engine with
    /// its nature tag, the shown engine checked.
    var providerMenuContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(providerPlan.options) { option in
                providerMenuItem(option, displayed: shownProvider)
            }
        }
        .padding(6)
    }

    var providerRow: some View {
        let shown = shownProvider
        return HStack(spacing: 8) {
            KickerLabel("PROVIDER", size: 8.5)
                .frame(width: 104, alignment: .leading)
            Button {
                showsProviderMenu = true
            } label: {
                pillLabel(
                    title: FileImportUICopy.providerName(shown),
                    subtitle: nil
                )
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .disabled(!picks.translateAfter || picksDisabled)
            .accessibilityLabel(
                "Provider: \(FileImportUICopy.providerName(shown))"
            )
            .popover(isPresented: $showsProviderMenu) {
                providerMenuContent
            }
            FileImportTagChip(
                text: FileImportUICopy.natureTag(for: shown),
                isExternal: FileImportUICopy.isExternal(shown)
            )
            if !picks.translateAfter {
                FileImportTagChip(text: "From Settings")
            }
        }
        .frame(minHeight: 34)
    }

    func providerMenuItem(_ option: RetranslateOption, displayed: RetranslateEngine) -> some View {
        let engine = option.engine
        let isSelected = displayed == engine
        return Button {
            applyPicks { updated in updated.provider = engine }
            showsProviderMenu = false
        } label: {
            HStack(spacing: 8) {
                Text(engine.displayName + FileImportUICopy.providerOptionReasonSuffix(option))
                Spacer(minLength: 12)
                Text(FileImportUICopy.natureTag(for: engine))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.secondaryText)
                if isSelected {
                    Image(systemName: "checkmark")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .disabled(!option.isSelectable)
        .help(option.isSelectable ? "" : "Not configured")
    }

    /// The external-provider consent, under the translation rows: a
    /// teal-tinted card headed by the globe, with the provider's
    /// paragraphs and the pressing-Transcribe consent last.
    @ViewBuilder
    var consentBlock: some View {
        if picks.translateAfter, FileImportUICopy.isExternal(picks.provider) {
            let consent = FileImportUICopy.consentBlock(
                provider: picks.provider,
                targetName: FileImportUICopy.targetName(code: picks.targetLang)
            )
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: "globe")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.translationTeal)
                    Text(consent.title)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Theme.primaryText)
                }
                .padding(.bottom, 1)
                ForEach(Array(consent.paragraphs.enumerated()), id: \.offset) { pair in
                    consentParagraph(pair.element, isLast: pair.offset == consent.paragraphs.count - 1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(FileImportPalette.tealSoft)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(FileImportPalette.tealLine, lineWidth: 1)
            }
            .padding(.top, 10)
        }
    }

    /// One consent paragraph: secondary body copy, with the closing
    /// consent line in the primary ink.
    func consentParagraph(_ text: String, isLast: Bool) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: isLast ? .medium : .regular))
            .lineSpacing(5)
            .foregroundStyle(isLast ? Theme.primaryText : Theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
extension StagedImportState {
    /// The archive plan for the staging picks' target and selected
    /// provider: an explicit selection so the plan resolves the tier the
    /// import actually offers for that pair.
    func providerPlan(model: AppModel) -> RetranslatePlan {
        model.retranslate.plan(
            surface: .archive,
            target: TargetLanguage(code: picks.targetLang),
            selection: picks.provider
        )
    }

    /// The archive plan for the live Settings target and persisted
    /// selection, used while the translate toggle is off.
    func settingsProviderPlan(model: AppModel) -> RetranslatePlan {
        model.retranslate.plan(
            surface: .archive,
            target: model.translationSettings.targetLanguage,
            selection: model.translationSettings.retranslateEngine
        )
    }

    /// The provider the import surface names for its toggle and picks:
    /// the staging plan's displayed engine while translating, the
    /// Settings plan's while the toggle is off.
    func displayedProvider(model: AppModel) -> RetranslateEngine {
        if picks.translateAfter {
            return providerPlan(model: model).displayedEngine
        }
        return settingsProviderPlan(model: model).displayedEngine
    }
}
