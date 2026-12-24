import SwiftUI

/// A model card in the Settings Speech Model card (see
/// `SettingsView.modelCard`). The row is a render/intent adapter: the app's
/// transfer registry owns every download and update, and the card renders the
/// shared presentation for the Settings surface.
@MainActor
struct SettingsModelRow: View {
    let choice: ASRModelChoice
    var model: AppModel
    /// Whether the Settings header's delete mode is on. The row only turns
    /// the flag into a delete affordance for a model the app itself installed;
    /// the header owns eligibility and auto-exit.
    let deleteMode: Bool
    @State private var isConfirmingDeletion = false

    init(choice: ASRModelChoice, model: AppModel, deleteMode: Bool = false) {
        self.choice = choice
        self.model = model
        self.deleteMode = deleteMode
    }

    /// Whether this choice is the model in use.
    var isInUse: Bool {
        model.isModelSelected(choice)
    }

    /// Whether the card's selection action is refused right now.
    var selectionDisabled: Bool {
        !model.isModelSelectable(choice, surface: .settings)
    }

    /// Why selection is refused, or nil while selectable.
    var selectionDisabledReason: String? {
        model.modelSelectionDisabledReason(choice, surface: .settings)
    }

    /// Whether the delete affordance renders: only in delete mode, and only
    /// for a verified model file the app itself downloaded into its models
    /// directory. Never dimmed or hidden for session, import, or transfer
    /// state once delete mode is on; the header predicate ends the mode first.
    func showsDelete(resolved: ResolvedASRModel?) -> Bool {
        guard deleteMode, let resolved, ModelInventory.isAppOwned(
            resolved.url, modelsDirectory: model.modelFilesDirectory
        ) else { return false }
        return FileManager.default.fileExists(atPath: resolved.url.path)
    }

    var body: some View {
        makeCard()
            .modelDeleteConfirmation(choice, model: model, isPresented: $isConfirmingDeletion)
            .accessibilityHint(accessibilityHint)
    }

    /// The card's spoken hint: the import lock first, otherwise the blocked
    /// selection's own reason.
    private var accessibilityHint: String {
        if model.importLockActive {
            return FileImportUICopy.importLockReason
        }
        return selectionDisabledReason ?? ""
    }

    /// The card this row renders. Exposed so the row's wiring to the shared
    /// card is testable without rendering it — the flags are the whole
    /// difference between the two surfaces, so they are worth pinning.
    func makeCard() -> ModelChoiceCard {
        let resolved = model.resolvedModel(for: choice)
        return ModelChoiceCard(
            choice: choice,
            resolved: resolved,
            presentation: model.modelCardPresentation(for: choice, surface: .settings),
            surface: .settings,
            isSelected: isInUse,
            selectionDisabled: selectionDisabled,
            selectionDisabledReason: selectionDisabledReason,
            showsSelectionBadge: Self.showsSelectionBadge,
            showsDelete: showsDelete(resolved: resolved),
            statusOnlyWhenSelected: Self.statusOnlyWhenSelected,
            footerStyle: Self.footerStyle,
            onSelect: { model.selectModel(choice) },
            onDelete: { isConfirmingDeletion = true },
            onDownload: { model.startModelDownload(choice) },
            onUpdate: { model.startModelUpdate(choice) },
            onCancel: { model.cancelModelTransfer(choice) },
            onRetry: { model.retryModelTransfer(choice) }
        )
    }
}

extension SettingsModelRow {
    /// The Settings card badges the model in use.
    static let showsSelectionBadge = true
    /// The Settings card always shows the transfer status in its footer.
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
