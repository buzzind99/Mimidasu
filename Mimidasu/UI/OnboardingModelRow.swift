import SwiftUI

/// The onboarding variant of the settings model card (`SettingsModelRow`):
/// selection is always allowed (it picks the download target, not a
/// ready-to-run model), the shared `downloader` follows the picked card, and
/// download affordances appear only on the picked card. The picked state
/// shows as the card's accent fill/stroke — no "In use" pill or checkmark —
/// and the footer shows only the size (no downloaded/not-downloaded story).
struct OnboardingModelRow: View {
    let choice: ASRModelChoice
    var model: AppModel
    /// Shared with `OnboardingView`, which resets it when the selection
    /// changes: switching targets abandons any in-flight download.
    let downloader: ModelDownloader

    var resolvedURL: URL? {
        model.resolvedModelURL(for: choice)
    }

    /// Whether this choice is the download target.
    var isPicked: Bool {
        model.isModelSelected(choice)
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
            resolvedURL: resolvedURL,
            downloader: downloader,
            isSelected: isPicked,
            // Picking the download target is always allowed here — which
            // is why this cannot route through `AppModel.selectModel`:
            // its availability guard would refuse the not-yet-downloaded
            // pick that is onboarding's whole point. Its other two gates
            // (live phase, import lock) are mirrored here instead.
            selectionDisabled: false,
            onSelect: {
                guard !model.importLockActive,
                      !SessionPhaseMachine.isLiveOrStopping(model.phase)
                else { return }
                model.asrModelSettings.select(choice)
            },
            showsSelectionBadge: Self.showsSelectionBadge,
            showsDownloadControls: showsDownloadControls,
            statusOnlyWhenSelected: Self.statusOnlyWhenSelected,
            footerStyle: Self.footerStyle,
            density: Self.density
        )
    }
}

extension OnboardingModelRow {
    /// The onboarding card shows no badge.
    static let showsSelectionBadge = false
    /// The onboarding card shows the download status on the picked card
    /// only: the three cards observe the same shared downloader.
    static let statusOnlyWhenSelected = true
    /// The onboarding card's resting footer line is the size alone.
    static let footerStyle: ModelChoiceCard.FooterStyle = .sizeOnly
    /// Three cards share one row here; the roomy card gives the picker more
    /// vertical breathing room than the Settings carousel.
    static let density: ModelChoiceCard.Density = .roomy

    /// The download overlay renders on the picked card only.
    var showsDownloadControls: Bool {
        isPicked
    }
}
