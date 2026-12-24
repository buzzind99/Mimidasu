import SwiftUI

/// The onboarding variant of the settings model card (`SettingsModelRow`):
/// selection is always allowed through the shared onboarding admission (it
/// picks the download target, not a ready-to-run model), the app's transfer
/// registry owns the download, and download affordances appear only on the
/// picked card. The picked state shows as the card's accent fill/stroke — no
/// "In use" pill or checkmark — and the footer shows only the size (no
/// downloaded/not-downloaded story), with transfer status on the picked card.
struct OnboardingModelRow: View {
    let choice: ASRModelChoice
    var model: AppModel

    /// Whether this choice is the download target.
    var isPicked: Bool {
        model.isModelSelected(choice)
    }

    /// Whether the onboarding card may not be selected right now.
    var selectionDisabled: Bool {
        !model.isModelSelectable(choice, surface: .onboarding)
    }

    /// Why selection is refused, or nil while selectable.
    var selectionDisabledReason: String? {
        model.modelSelectionDisabledReason(choice, surface: .onboarding)
    }

    var body: some View {
        makeCard()
    }

    /// The card this row renders. Exposed so the row's wiring to the shared
    /// card is testable without rendering it — the flags are the whole
    /// difference between the two surfaces, so they are worth pinning.
    func makeCard() -> ModelChoiceCard {
        ModelChoiceCard(
            choice: choice,
            resolved: model.resolvedModel(for: choice),
            presentation: model.modelCardPresentation(for: choice, surface: .onboarding),
            surface: .onboarding,
            isSelected: isPicked,
            selectionDisabled: selectionDisabled,
            selectionDisabledReason: selectionDisabledReason,
            showsSelectionBadge: Self.showsSelectionBadge,
            showsDelete: Self.showsDelete,
            statusOnlyWhenSelected: Self.statusOnlyWhenSelected,
            footerStyle: Self.footerStyle,
            density: Self.density,
            onSelect: { model.onboardingSelectModel(choice) },
            onDownload: { model.startModelDownload(choice) },
            onUpdate: { model.startModelUpdate(choice) },
            onCancel: { model.cancelModelTransfer(choice) },
            onRetry: { model.retryModelTransfer(choice) }
        )
    }
}

extension OnboardingModelRow {
    /// The onboarding card shows no badge.
    static let showsSelectionBadge = false
    /// The onboarding card never offers deletion.
    static let showsDelete = false
    /// The onboarding card shows the transfer status on the picked card only:
    /// the registry's transfer presentation describes one choice.
    static let statusOnlyWhenSelected = true
    /// The onboarding card's resting footer line is the size alone.
    static let footerStyle: ModelChoiceCard.FooterStyle = .sizeOnly
    /// Three cards share one row here; the roomy card gives the picker more
    /// vertical breathing room than the Settings carousel.
    static let density: ModelChoiceCard.Density = .roomy
}
