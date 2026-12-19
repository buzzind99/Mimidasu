import SwiftUI

/// A model card in the Settings Speech Model card (see
/// `SettingsView.modelCard`). Owns one `ModelDownloader` per choice so
/// downloads run (and resume) independently; a completed Settings download
/// auto-selects the model.
@MainActor
struct SettingsModelRow: View {
    let choice: ASRModelChoice
    var model: AppModel
    @State private var downloader: ModelDownloader
    @State private var isConfirmingDeletion = false

    init(choice: ASRModelChoice, model: AppModel) {
        self.choice = choice
        self.model = model
        _downloader = State(initialValue: ModelDownloader(choice: choice))
    }

    var resolvedURL: URL? {
        model.resolvedModelURL(for: choice)
    }

    /// Whether this choice is the model in use.
    var isInUse: Bool {
        model.isModelSelected(choice)
    }

    /// A selection change applies at the next session start; while a session
    /// exists (including a lost source and a stop in flight) the warm engine
    /// belongs to it and must not be replaced.
    var selectionDisabled: Bool {
        resolvedURL == nil
            || SessionPhaseMachine.isLiveOrStopping(model.phase)
            || model.importLockActive
    }

    var body: some View {
        makeCard()
            .onChange(of: downloader.state) { _, state in
                // A finished Settings download is explicit intent: verify the
                // new file and auto-select it (see `adoptDownloadedModel`).
                if case .done = state {
                    Task { await model.adoptDownloadedModel(choice) }
                }
            }
            .modelDeleteConfirmation(choice, model: model, isPresented: $isConfirmingDeletion)
            .accessibilityHint(
                model.importLockActive ? FileImportUICopy.importLockReason : ""
            )
    }

    /// The card this row renders. Exposed so the row's wiring to the shared
    /// card is testable without rendering it — the flags are the whole
    /// difference between the two surfaces, so they are worth pinning.
    func makeCard() -> ModelChoiceCard {
        ModelChoiceCard(
            choice: choice,
            resolvedURL: resolvedURL,
            downloader: downloader,
            isSelected: isInUse,
            selectionDisabled: selectionDisabled,
            onSelect: { model.selectModel(choice) },
            showsSelectionBadge: Self.showsSelectionBadge,
            showsDownloadControls: Self.showsDownloadControls,
            showsDelete: model.canDeleteModel(choice),
            onDelete: { isConfirmingDeletion = true },
            statusOnlyWhenSelected: Self.statusOnlyWhenSelected,
            footerStyle: Self.footerStyle
        )
    }
}

extension SettingsModelRow {
    /// The Settings card badges the model in use.
    static let showsSelectionBadge = true
    /// The Settings card always shows the download overlay.
    static let showsDownloadControls = true
    /// The Settings card always shows the download status in its footer.
    static let statusOnlyWhenSelected = false
    /// The Settings card's resting footer line reads the size and the
    /// downloaded state.
    static let footerStyle: ModelChoiceCard.FooterStyle = .sizeAndStatus
}

/// The delete-downloaded-model question, attached to the Settings model
/// row whose delete control raised it.
struct ModelDeleteConfirmation: ViewModifier {
    let choice: ASRModelChoice
    let model: AppModel
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.alert("Delete \(choice.displayName)?", isPresented: $isPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task { await model.deleteDownloadedModel(choice) }
            }
        } message: {
            Text("Are you sure you want to delete \(choice.displayName)? You can download it again later.")
        }
    }
}

extension View {
    func modelDeleteConfirmation(
        _ choice: ASRModelChoice, model: AppModel, isPresented: Binding<Bool>
    ) -> some View {
        modifier(ModelDeleteConfirmation(choice: choice, model: model, isPresented: isPresented))
    }
}
