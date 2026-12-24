import Foundation
@testable import Mimidasu
import Testing

@Suite("ModelChoiceCard", Tier2Trait())
@MainActor
struct ModelChoiceCardTests {
    private func presentation(
        _ transfer: ModelCardTransferPresentation,
        modelName: String = "Haas-ja-v1.5",
        subtitle: String = "Haas-ja-v1.5"
    ) -> ModelCardPresentation {
        ModelCardPresentation(modelName: modelName, subtitlePrefix: subtitle, updateArrowSuffix: nil, transfer: transfer)
    }

    private final class Recorder {
        var selected = 0
        var deleted = 0
        var downloaded = 0
        var updated = 0
        var cancelled = 0
        var retried = 0
    }

    private func makeCard(
        choice: ASRModelChoice = .haas,
        resolved: ResolvedASRModel? = nil,
        transfer: ModelCardTransferPresentation = .idle(action: .none),
        surface: ModelCardSurface = .settings,
        isSelected: Bool = false,
        selectionDisabled: Bool = false,
        selectionDisabledReason: String? = nil,
        showsSelectionBadge: Bool = true,
        showsDelete: Bool = false,
        statusOnlyWhenSelected: Bool = false,
        footerStyle: ModelChoiceCard.FooterStyle = .sizeAndStatus,
        density: ModelChoiceCard.Density = .regular,
        recorder: Recorder = Recorder()
    ) -> ModelChoiceCard {
        ModelChoiceCard(
            choice: choice,
            resolved: resolved,
            presentation: presentation(transfer),
            surface: surface,
            isSelected: isSelected,
            selectionDisabled: selectionDisabled,
            selectionDisabledReason: selectionDisabledReason,
            showsSelectionBadge: showsSelectionBadge,
            showsDelete: showsDelete,
            statusOnlyWhenSelected: statusOnlyWhenSelected,
            footerStyle: footerStyle,
            density: density,
            onSelect: { recorder.selected += 1 },
            onDelete: { recorder.deleted += 1 },
            onDownload: { recorder.downloaded += 1 },
            onUpdate: { recorder.updated += 1 },
            onCancel: { recorder.cancelled += 1 },
            onRetry: { recorder.retried += 1 }
        )
    }

    @Test("Settings overlay follows the registry transfer state")
    func overlayMatrix() {
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .idle(action: .none), showsDelete: false, surface: .settings, isSelected: true
        ) == ModelChoiceCard.Overlay.none)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .idle(action: .download), showsDelete: false, surface: .settings, isSelected: false
        ) == .download)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .idle(action: .update(enabled: true, reason: nil)),
            showsDelete: false, surface: .settings, isSelected: true
        ) == .update(enabled: true, reason: nil))
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .idle(action: .update(enabled: false, reason: "End the session to update")),
            showsDelete: false, surface: .settings, isSelected: true
        ) == .update(enabled: false, reason: "End the session to update"))
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .checking, showsDelete: false, surface: .settings, isSelected: false
        ) == ModelChoiceCard.Overlay.none)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .preparing, showsDelete: false, surface: .settings, isSelected: false
        ) == .cancel)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .downloading(progress: 0.4, bytes: 4, total: 10),
            showsDelete: false, surface: .settings, isSelected: false
        ) == .cancel)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .installing, showsDelete: false, surface: .settings, isSelected: false
        ) == ModelChoiceCard.Overlay.none)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .failed(message: "boom", retryEnabled: true, reason: nil),
            showsDelete: false, surface: .settings, isSelected: false
        ) == .retry(enabled: true, reason: nil))
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .failed(message: "boom", retryEnabled: false, reason: "Restart Mimidasu"),
            showsDelete: false, surface: .settings, isSelected: false
        ) == .retry(enabled: false, reason: "Restart Mimidasu"))
    }

    @Test("delete mode replaces every normal Settings overlay with trash")
    func deleteModeWinsOnSettings() {
        let transfers: [ModelCardTransferPresentation] = [
            .checking,
            .idle(action: .download),
            .idle(action: .update(enabled: true, reason: nil)),
            .idle(action: .none),
            .preparing,
            .downloading(progress: 0.2, bytes: 2, total: 10),
            .installing,
            .failed(message: "boom", retryEnabled: true, reason: nil)
        ]
        for transfer in transfers {
            #expect(ModelChoiceCard.overlayPlan(
                transfer: transfer, showsDelete: true, surface: .settings, isSelected: false
            ) == .delete, "delete must replace \(transfer)")
        }
    }

    @Test("onboarding never shows update or delete and shows controls only on the picked card")
    func onboardingProjection() {
        let update = ModelCardTransferPresentation.idle(
            action: .update(enabled: true, reason: nil)
        )
        #expect(ModelChoiceCard.projectedTransfer(update, for: .onboarding)
            == .idle(action: ModelCardAction.none))
        #expect(ModelChoiceCard.projectedTransfer(update, for: .settings) == update)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: update, showsDelete: true, surface: .onboarding, isSelected: true
        ) == ModelChoiceCard.Overlay.none)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .idle(action: .download), showsDelete: false, surface: .onboarding,
            isSelected: false
        ) == ModelChoiceCard.Overlay.none)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .idle(action: .download), showsDelete: false, surface: .onboarding,
            isSelected: true
        ) == .download)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .downloading(progress: 0.5, bytes: 5, total: 10),
            showsDelete: false, surface: .onboarding, isSelected: true
        ) == .cancel)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .downloading(progress: 0.5, bytes: 5, total: 10),
            showsDelete: false, surface: .onboarding, isSelected: false
        ) == ModelChoiceCard.Overlay.none)
        #expect(ModelChoiceCard.overlayPlan(
            transfer: .failed(message: "boom", retryEnabled: true, reason: nil),
            showsDelete: true, surface: .onboarding, isSelected: true
        ) == .retry(enabled: true, reason: nil))
    }

    @Test("footer derives from the same presentation")
    func footerPlanMatrix() {
        let size = ASRModelChoice.haas.approximateSize
        let restingStatus = ModelChoiceCard.Footer.sizeAndStatus(size: size, downloaded: true)
        let restingMissing = ModelChoiceCard.Footer.sizeAndStatus(size: size, downloaded: false)
        let restingSizeOnly = ModelChoiceCard.Footer.sizeOnly(size: size)
        #expect(ModelChoiceCard.footerPlan(
            transfer: .checking, surface: .settings, showsStatus: true, resting: restingStatus
        ) == .status(label: "Checking installed models…"))
        #expect(ModelChoiceCard.footerPlan(
            transfer: .preparing, surface: .settings, showsStatus: true, resting: restingStatus
        ) == .indeterminate(label: "Preparing update…"))
        #expect(ModelChoiceCard.footerPlan(
            transfer: .downloading(progress: 0.5, bytes: 328_000_000, total: 656_000_000),
            surface: .settings, showsStatus: true, resting: restingStatus
        ) == .progress(bytes: 328_000_000, total: 656_000_000))
        #expect(ModelChoiceCard.footerPlan(
            transfer: .installing, surface: .settings, showsStatus: true, resting: restingStatus
        ) == .status(label: "Installing…"))
        #expect(ModelChoiceCard.footerPlan(
            transfer: .failed(message: "Verification failed: bad", retryEnabled: true, reason: nil),
            surface: .settings, showsStatus: true, resting: restingStatus
        ) == .error(message: "Verification failed: bad"))
        #expect(ModelChoiceCard.footerPlan(
            transfer: .idle(action: .download), surface: .settings, showsStatus: true,
            resting: restingMissing
        ) == restingMissing)
        #expect(ModelChoiceCard.footerPlan(
            transfer: .idle(action: .update(enabled: true, reason: nil)),
            surface: .settings, showsStatus: true, resting: restingStatus
        ) == restingStatus)
        #expect(ModelChoiceCard.footerPlan(
            transfer: .installing, surface: .settings, showsStatus: false, resting: restingStatus
        ) == restingStatus)
        #expect(ModelChoiceCard.footerPlan(
            transfer: .downloading(progress: 0.2, bytes: 2, total: 10),
            surface: .onboarding, showsStatus: true, resting: restingSizeOnly
        ) == .progress(bytes: 2, total: 10))
        #expect(ModelChoiceCard.footerPlan(
            transfer: .preparing, surface: .onboarding, showsStatus: false, resting: restingSizeOnly
        ) == restingSizeOnly)
        #expect(ModelChoiceCard.restingFooter(
            footerStyle: .sizeAndStatus, size: size, downloaded: true
        ) == restingStatus)
        #expect(ModelChoiceCard.restingFooter(
            footerStyle: .sizeOnly, size: size, downloaded: false
        ) == restingSizeOnly)
    }

    @Test("chrome flags follow selection, disablement, and checking")
    func chromeFlags() {
        let selected = makeCard(isSelected: true)
        #expect(selected.chrome.showsSelectionBadge)
        #expect(selected.chrome.usesAccentSurface)
        #expect(selected.chrome.actionIsBlocked)
        #expect(!selected.chrome.showsHover)

        let selectable = makeCard(isSelected: false)
        #expect(!selectable.chrome.showsSelectionBadge)
        #expect(!selectable.chrome.isDisabled)
        #expect(!selectable.chrome.actionIsBlocked)
        #expect(selectable.chrome.showsHover)

        let disabled = makeCard(
            isSelected: false, selectionDisabled: true, selectionDisabledReason: "Not downloaded"
        )
        #expect(disabled.chrome.isDisabled)
        #expect(disabled.chrome.actionIsBlocked)
        #expect(!disabled.chrome.showsHover)

        let checking = makeCard(transfer: .checking, isSelected: false)
        #expect(checking.isChecking)
        #expect(checking.chrome.isDisabled)
        #expect(checking.chrome.actionIsBlocked)
        #expect(checking.chrome.overlay == ModelChoiceCard.Overlay.none)
    }

    @Test("selection and download intents are inert unless offered")
    func selectionAndDownloadIntentGuards() {
        let recorder = Recorder()
        let selected = makeCard(isSelected: true, recorder: recorder)
        selected.select()
        #expect(recorder.selected == 0)

        let disabled = makeCard(selectionDisabled: true, recorder: recorder)
        disabled.select()
        #expect(recorder.selected == 0)

        let checking = makeCard(transfer: .checking, isSelected: false, recorder: recorder)
        checking.select()
        checking.download()
        checking.update()
        checking.cancel()
        checking.retry()
        checking.delete()
        #expect(recorder.selected == 0)
        #expect(recorder.downloaded == 0)
        #expect(recorder.updated == 0)
        #expect(recorder.cancelled == 0)
        #expect(recorder.retried == 0)
        #expect(recorder.deleted == 0)

        let idle = makeCard(isSelected: false, recorder: recorder)
        idle.select()
        #expect(recorder.selected == 1)

        let download = makeCard(
            transfer: .idle(action: .download), isSelected: false, recorder: recorder
        )
        download.download()
        download.update()
        #expect(recorder.downloaded == 1)
        #expect(recorder.updated == 0)
    }

    @Test("update, cancel, retry, and delete intents honor their overlay")
    func transferIntentGuards() {
        let recorder = Recorder()
        let updateEnabled = makeCard(
            transfer: .idle(action: .update(enabled: true, reason: nil)),
            isSelected: true, recorder: recorder
        )
        updateEnabled.update()
        #expect(recorder.updated == 1)

        let updateDisabled = makeCard(
            transfer: .idle(action: .update(enabled: false, reason: "End the session to update")),
            isSelected: true, recorder: recorder
        )
        updateDisabled.update()
        #expect(recorder.updated == 1)

        let preparing = makeCard(transfer: .preparing, recorder: recorder)
        preparing.cancel()
        preparing.retry()
        #expect(recorder.cancelled == 1)
        #expect(recorder.retried == 0)

        let retryDisabled = makeCard(
            transfer: .failed(message: "boom", retryEnabled: false, reason: "Restart Mimidasu"),
            recorder: recorder
        )
        retryDisabled.retry()
        #expect(recorder.retried == 0)

        let retryEnabled = makeCard(
            transfer: .failed(message: "boom", retryEnabled: true, reason: nil),
            recorder: recorder
        )
        retryEnabled.retry()
        #expect(recorder.retried == 1)

        let installing = makeCard(transfer: .installing, recorder: recorder)
        installing.cancel()
        installing.retry()
        #expect(recorder.cancelled == 1)
        #expect(recorder.retried == 1)

        let delete = makeCard(
            transfer: .failed(message: "boom", retryEnabled: true, reason: nil),
            showsDelete: true, recorder: recorder
        )
        delete.delete()
        #expect(recorder.deleted == 1)
    }

    @Test("legacy card renders resolved subtitle from the model presentation")
    func resolvedSubtitle() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-card-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacyURL = directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        try Data("legacy".utf8).write(to: legacyURL)
        let model = makeIdleModel(
            suite: "ModelChoiceCardTests",
            initialResolvedModelResolve: { choice in
                guard choice == .haas else { return nil }
                return ResolvedASRModel(
                    choice: .haas, artifact: .haasV10, url: legacyURL, source: .downloaded
                )
            },
            modelFilesDirectory: directory
        )
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .checking)
        await model.initialModelCheck?.value
        let settingsCard = SettingsModelRow(choice: .haas, model: model, deleteMode: false).makeCard()
        #expect(settingsCard.presentation.subtitle == "Haas-ja-v1.0 → v1.5")
        #expect(settingsCard.presentation.subtitleSegments.map(\.isUpdateArrowSuffix) == [false, true])
        #expect(settingsCard.chrome.overlay == .update(enabled: true, reason: nil))
        #expect(settingsCard.chrome.footer == .sizeAndStatus(
            size: ASRModelChoice.haas.approximateSize, downloaded: true
        ))
        let deleteCard = SettingsModelRow(choice: .haas, model: model, deleteMode: true).makeCard()
        #expect(deleteCard.chrome.overlay == .delete)
        let onboardingCard = OnboardingModelRow(choice: .haas, model: model).makeCard()
        #expect(onboardingCard.presentation.subtitle == "Haas-ja-v1.0")
        #expect(onboardingCard.presentation.subtitleSegments.map(\.isUpdateArrowSuffix) == [false])
        #expect(onboardingCard.chrome.overlay == ModelChoiceCard.Overlay.none)
        #expect(onboardingCard.chrome.footer == .sizeOnly(size: ASRModelChoice.haas.approximateSize))
        #expect(model.modelCardPresentation(for: .haas, surface: .onboarding).transfer
            == .idle(action: ModelCardAction.none))
    }

    @Test("onboarding picked card downloads while unpicked cards stay inert")
    func onboardingPickedOnly() async {
        let model = makeIdleModel(suite: "ModelChoiceCardTests.onboarding")
        await model.initialModelCheck?.value
        #expect(model.onboardingSelectModel(.lite))
        let picked = OnboardingModelRow(choice: .lite, model: model).makeCard()
        #expect(picked.chrome.overlay == .download)
        #expect(picked.chrome.footer == .sizeOnly(size: ASRModelChoice.lite.approximateSize))
        let unpicked = OnboardingModelRow(choice: .full, model: model).makeCard()
        #expect(unpicked.chrome.overlay == ModelChoiceCard.Overlay.none)
    }

    @Test("updating Haas is refused for selection while other choices remain selectable")
    func updatingChoiceSelection() async {
        let model = makeIdleModel(suite: "ModelChoiceCardTests.updating")
        await model.initialModelCheck?.value
        _ = model.modelTransfers.begin(.update, for: .haas)
        #expect(!model.isModelSelectable(.haas, surface: .settings))
        #expect(model.modelSelectionDisabledReason(.haas, surface: .settings)
            == "Updating Balanced model…")
        #expect(!model.isModelSelectable(.haas, surface: .onboarding))
        #expect(!model.onboardingSelectModel(.haas))
        #expect(model.isModelSelectable(.lite, surface: .onboarding))
        #expect(!model.isModelSelectable(.lite, surface: .settings))
        #expect(model.modelCardPresentation(for: .haas, surface: .settings).transfer == .preparing)
    }
}
