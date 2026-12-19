import SwiftUI

/// The staging panel's inspector: the import picks and the consent
/// block, split from the staging shell so each declaration stays
/// within its length budget.
extension FileImportStagingView {
    var inspector: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import settings")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
            modelRow
            Rectangle().fill(Theme.divider).frame(height: 1)
            translateToggle
            targetRow
            providerRow
            consentBlock
        }
    }

    // MARK: - Pickers

    func applyPicks(_ mutate: (inout FileImportPicks) -> Void) {
        var updated = picks
        mutate(&updated)
        model.updateStagingPicks(updated)
    }

    func pillLabel(title: String, subtitle: String?) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.tileFill)
        )
    }

    var modelRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            KickerLabel("MODEL")
            Menu {
                ForEach(modelChoices) { choice in
                    modelMenuItem(choice)
                }
            } label: {
                pillLabel(title: picks.modelChoice.displayName, subtitle: picks.modelChoice.modelName)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(picksDisabled)
            .accessibilityLabel("Model: \(picks.modelChoice.displayName)")
        }
    }

    /// The picker order: the default first, then the rest.
    var modelChoices: [ASRModelChoice] {
        [.haas, .lite, .full]
    }

    func modelMenuItem(_ choice: ASRModelChoice) -> some View {
        let isAvailable = model.resolvedModelURL(for: choice) != nil
        return Button {
            applyPicks { updated in updated.modelChoice = choice }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.displayName)
                    Text(choice.modelName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.secondaryText)
                }
                Spacer(minLength: 12)
                if !isAvailable {
                    Text("Not downloaded")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.secondaryText)
                } else if choice == picks.modelChoice {
                    Image(systemName: "checkmark")
                }
            }
        }
        .disabled(!isAvailable)
        .help(isAvailable ? "" : "Download this model in Settings")
    }

    var translateToggle: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Translate after transcription")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(FileImportUICopy.toggleHelper(
                    translateAfter: picks.translateAfter,
                    provider: picks.provider,
                    targetName: FileImportUICopy.targetName(code: picks.targetLang)
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: translateBinding)
                .labelsHidden()
                .tint(Theme.accentPink)
                .disabled(picksDisabled)
        }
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
        VStack(alignment: .leading, spacing: 6) {
            KickerLabel("TARGET LANGUAGE")
            if targetCatalogLoading {
                Text("Loading…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
            } else {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(model.appleTranslationAvailability.targets) { target in
                            Button {
                                applyPicks { updated in updated.targetLang = target.code }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(target.displayName)
                                    Spacer(minLength: 12)
                                    if target.code == picks.targetLang {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        pillLabel(title: shownTargetName, subtitle: nil)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .disabled(!picks.translateAfter || picksDisabled)
                    .accessibilityLabel("Target language: \(shownTargetName)")
                    if !picks.translateAfter {
                        FileImportTagChip(text: "From Settings")
                    }
                }
            }
        }
    }

    /// The target the row shows: the pick while translating, the Settings
    /// target while the toggle is off.
    var shownTargetName: String {
        picks.translateAfter
            ? FileImportUICopy.targetName(code: picks.targetLang)
            : model.translationSettings.targetLanguage.displayName
    }

    /// The provider the row shows: the pick while translating, the live
    /// Settings re-translate selection while the toggle is off. Display
    /// only — the picks never change here.
    var shownProvider: RetranslateEngine {
        picks.translateAfter ? picks.provider : model.translationSettings.retranslateEngine
    }

    var providerPlan: RetranslatePlan {
        model.retranslate.plan(
            surface: .archive,
            target: TargetLanguage(code: picks.targetLang)
        )
    }

    var providerRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            KickerLabel("PROVIDER")
            HStack(spacing: 8) {
                Menu {
                    ForEach(providerPlan.options) { option in
                        providerMenuItem(option)
                    }
                } label: {
                    pillLabel(
                        title: FileImportUICopy.providerName(shownProvider),
                        subtitle: nil
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .disabled(!picks.translateAfter || picksDisabled)
                .accessibilityLabel(
                    "Provider: \(FileImportUICopy.providerName(shownProvider))"
                )
                FileImportTagChip(text: FileImportUICopy.natureTag(for: shownProvider))
                if !picks.translateAfter {
                    FileImportTagChip(text: "From Settings")
                }
            }
        }
    }

    func providerMenuItem(_ option: RetranslateOption) -> some View {
        let engine = option.engine
        let isSelected = FileImportUICopy.effectiveProvider(picks.provider) == engine
        return Button {
            applyPicks { updated in updated.provider = engine }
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
        }
        .disabled(!option.isSelectable)
        .help(option.isSelectable ? "" : "Not configured")
    }

    @ViewBuilder
    var consentBlock: some View {
        if picks.translateAfter, FileImportUICopy.isExternal(picks.provider) {
            let consent = FileImportUICopy.consentBlock(
                provider: picks.provider,
                targetName: FileImportUICopy.targetName(code: picks.targetLang)
            )
            VStack(alignment: .leading, spacing: 8) {
                Text(consent.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                ForEach(Array(consent.paragraphs.enumerated()), id: \.offset) { pair in
                    Text(pair.element)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(radius: 10)
        }
    }
}
