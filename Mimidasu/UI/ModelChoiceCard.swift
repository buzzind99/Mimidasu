import SwiftUI

/// The shared model-choice card: one card per ASR model choice, rendered by
/// the Settings model row and the onboarding model row alike.
///
/// The card owns the chrome — the title, the surface, the hover treatment,
/// the overlay controls and the footer — and none of the decisions: the
/// selection and transfer actions arrive as closures, the effective transfer
/// presentation arrives from the model's registry, and every difference
/// between the two surfaces arrives as a surface policy plus flags.
///
/// The card never sees `AppModel`: it takes the resolved artifact, the
/// presentation, the selection state, the disabled state and the intents.
@MainActor
struct ModelChoiceCard: View {

    // MARK: - Types

    /// How the footer's resting line reads.
    enum FooterStyle: Equatable {
        /// `size · downloaded` / `size · not downloaded`.
        case sizeAndStatus
        /// The size alone.
        case sizeOnly
    }

    /// Vertical density. Onboarding fits three cards in one row but gives
    /// them a taller, roomier card; Settings keeps the regular card.
    enum Density: Equatable {
        case regular
        case roomy

        /// Inner padding of the card surface.
        var padding: CGFloat {
            self == .regular ? 14 : 16
        }

        /// Floor height of the padded card body.
        var minHeight: CGFloat {
            self == .regular ? 148 : 200
        }

        /// Vertical gap between the card's text lines.
        var contentSpacing: CGFloat {
            self == .regular ? 6 : 8
        }

        /// Minimum gap before the footer.
        var spacerMinLength: CGFloat {
            self == .regular ? 8 : 12
        }
    }

    /// The footer's content, as data.
    enum Footer: Equatable {
        /// A download in flight.
        case progress(bytes: Int64, total: Int64?)
        /// An indeterminate transfer: a spinner and its label.
        case indeterminate(label: String)
        /// An inert status line, e.g. checking or installing.
        case status(label: String)
        /// A failed download or update.
        case error(message: String)
        /// The size alone.
        case sizeOnly(size: String)
        /// The size plus whether the model is downloaded.
        case sizeAndStatus(size: String, downloaded: Bool)
    }

    /// The top-right overlay affordance, as data.
    enum Overlay: Equatable {
        /// No control in the overlay slot.
        case none
        /// The circular download glyph.
        case download
        /// The circular update glyph, dimmed and inert when disabled.
        case update(enabled: Bool, reason: String?)
        /// The circular cancel glyph.
        case cancel
        /// The Retry pill, dimmed and inert when disabled.
        case retry(enabled: Bool, reason: String?)
        /// The delete glyph; never dimmed or disabled while shown.
        case delete
    }

    /// The card's chrome decisions, as data: what the flags mean, in one
    /// place.
    struct Chrome: Equatable {
        /// The title carries the "In use" badge.
        var showsSelectionBadge: Bool
        /// The card's button is unpressable.
        var isDisabled: Bool
        /// The selected card wears the accent surface.
        var usesAccentSurface: Bool
        /// The selection action is blocked: the card is disabled, or it is
        /// already the selected one.
        var actionIsBlocked: Bool
        /// The hover wash shows.
        var showsHover: Bool
        /// The overlay affordance.
        var overlay: Overlay
        /// What the footer shows.
        var footer: Footer

        /// The delete glyph sits in the overlay slot.
        var showsDelete: Bool {
            overlay == .delete
        }

        /// The overlay slot renders a control at all.
        var showsOverlayControls: Bool {
            overlay != .none
        }
    }

    /// The tooltip for a card whose model availability is being checked.
    static let checkingHelp = "Checking models…"

    // MARK: - Parameters

    /// The choice this card stands for.
    let choice: ASRModelChoice
    /// The verified resolved artifact, or nil while nothing usable is installed.
    let resolved: ResolvedASRModel?
    /// The registry's presentation for this choice on this surface: title
    /// subtitle and effective transfer state.
    let presentation: ModelCardPresentation
    /// The surface whose policy the card projects (Settings shows update
    /// arrows and delete; onboarding shows controls only on the picked card).
    let surface: ModelCardSurface
    /// Whether this choice is the selected one.
    ///
    /// Settings reads it as "this is the model in use"; onboarding reads it
    /// as "this is the download target". The expression is the same
    /// (`asrModelSettings.selected == choice`), the meaning is not.
    let isSelected: Bool
    /// Whether the card may not be selected right now.
    let selectionDisabled: Bool
    /// Why selection is disabled; shown as the card's tooltip when present.
    var selectionDisabledReason: String?
    /// Whether the title carries the selection badge. The badge marks the
    /// *selected* card, so it needs the flag and the selection.
    let showsSelectionBadge: Bool
    /// Whether the delete control replaces any normal overlay control.
    var showsDelete: Bool = false
    /// Whether the footer's transfer status is limited to the selected card.
    let statusOnlyWhenSelected: Bool
    /// How the footer's resting line reads.
    let footerStyle: FooterStyle
    /// How tightly the card packs its content.
    var density: Density = .regular

    /// The selection action.
    let onSelect: () -> Void
    /// The delete action. The row owns the confirmation; the card only reports
    /// the press.
    var onDelete: () -> Void = {}
    /// Starts a fresh download of this choice's current target.
    var onDownload: () -> Void = {}
    /// Starts the one-way update to the current target.
    var onUpdate: () -> Void = {}
    /// Cancels the active transfer.
    var onCancel: () -> Void = {}
    /// Retries a failed transfer.
    var onRetry: () -> Void = {}

    // MARK: - Body

    var body: some View {
        card
            .overlay(alignment: .topTrailing) {
                overlayControl
                    .padding(density.padding)
            }
            .opacity(isChecking ? 0.7 : 1)
            .help(cardHelp)
    }

    // MARK: - Derivation

    /// Whether availability is still being checked: the card dims, offers no
    /// overlay action, and selection does nothing.
    var isChecking: Bool {
        presentation.transfer == .checking
    }

    /// The hover wash never shows while the card is disabled or already
    /// selected.
    private var showsHover: Bool {
        !(selectionDisabled || isChecking) && !isSelected
    }

    /// The footer's transfer status is gated on the selection when the surface
    /// asks for it.
    private var showsTransferStatus: Bool {
        statusOnlyWhenSelected ? isSelected : true
    }

    /// The chrome decisions, as data.
    var chrome: Chrome {
        Chrome(
            showsSelectionBadge: showsSelectionBadge && isSelected,
            isDisabled: selectionDisabled || isChecking,
            usesAccentSurface: isSelected,
            actionIsBlocked: selectionDisabled || isChecking || isSelected,
            showsHover: showsHover,
            overlay: overlayPlan,
            footer: footerPlan
        )
    }

    /// The overlay affordance for this card's inputs.
    var overlayPlan: Overlay {
        Self.overlayPlan(
            transfer: presentation.transfer,
            showsDelete: showsDelete,
            surface: surface,
            isSelected: isSelected
        )
    }

    /// The footer's content, as data.
    var footerPlan: Footer {
        let resting = Self.restingFooter(
            footerStyle: footerStyle,
            size: choice.approximateSize,
            downloaded: resolved != nil
        )
        return Self.footerPlan(
            transfer: presentation.transfer,
            surface: surface,
            showsStatus: showsTransferStatus,
            resting: resting
        )
    }

    /// The card's selection action. Internal so the rule is testable without
    /// pressing a button.
    func select() {
        guard !chrome.actionIsBlocked else { return }
        onSelect()
    }

    /// The download control's action; inert unless the overlay offers it.
    func download() {
        guard overlayPlan == .download else { return }
        onDownload()
    }

    /// The update control's action; inert unless enabled.
    func update() {
        guard case let .update(enabled, _) = overlayPlan, enabled else { return }
        onUpdate()
    }

    /// The cancel control's action; inert unless the overlay offers it.
    func cancel() {
        guard overlayPlan == .cancel else { return }
        onCancel()
    }

    /// The Retry pill's action; inert unless enabled.
    func retry() {
        guard case let .retry(enabled, _) = overlayPlan, enabled else { return }
        onRetry()
    }

    /// The delete control's action; never dimmed or disabled while shown.
    func delete() {
        guard overlayPlan == .delete else { return }
        onDelete()
    }

    /// The card's tooltip: the checking state, or why selection is disabled.
    private var cardHelp: String {
        if isChecking {
            return Self.checkingHelp
        }
        if selectionDisabled, let selectionDisabledReason {
            return selectionDisabledReason
        }
        return ""
    }

    // MARK: - Pure plans

    /// The transfer a surface actually renders: onboarding never offers the
    /// one-way update, so it projects that action to none.
    static func projectedTransfer(
        _ transfer: ModelCardTransferPresentation,
        for surface: ModelCardSurface
    ) -> ModelCardTransferPresentation {
        guard surface == .onboarding else { return transfer }
        if case .idle(action: .update) = transfer {
            return .idle(action: ModelCardAction.none)
        }
        return transfer
    }

    /// The overlay affordance for one effective transfer state. Delete mode
    /// wins over every normal transfer/action on Settings; onboarding shows
    /// controls only on the picked card and never delete.
    static func overlayPlan(
        transfer: ModelCardTransferPresentation,
        showsDelete: Bool,
        surface: ModelCardSurface,
        isSelected: Bool
    ) -> Overlay {
        let projected = projectedTransfer(transfer, for: surface)
        if surface == .onboarding, !isSelected {
            return .none
        }
        if surface == .settings, showsDelete {
            return .delete
        }
        switch projected {
        case .checking, .installing:
            return .none
        case .preparing, .downloading:
            return .cancel
        case let .failed(_, retryEnabled, reason):
            return .retry(enabled: retryEnabled, reason: reason)
        case let .idle(action):
            switch action {
            case .none:
                return .none
            case .download:
                return .download
            case let .update(enabled, reason):
                return .update(enabled: enabled, reason: reason)
            }
        }
    }

    /// The footer's content, as a pure function of the transfer presentation.
    /// Resting states read the size and the resolved artifact; active states
    /// replace the resting line while status is shown.
    static func footerPlan(
        transfer: ModelCardTransferPresentation,
        surface: ModelCardSurface,
        showsStatus: Bool,
        resting: Footer
    ) -> Footer {
        guard showsStatus else { return resting }
        switch projectedTransfer(transfer, for: surface) {
        case .checking:
            return .status(label: "Checking installed models…")
        case .preparing:
            return .indeterminate(label: "Preparing update…")
        case let .downloading(_, bytes, total):
            return .progress(bytes: bytes, total: total)
        case .installing:
            return .status(label: "Installing…")
        case let .failed(message, _, _):
            return .error(message: message)
        case .idle:
            return resting
        }
    }

    /// The footer's resting line.
    static func restingFooter(
        footerStyle: FooterStyle,
        size: String,
        downloaded: Bool
    ) -> Footer {
        switch footerStyle {
        case .sizeAndStatus:
            .sizeAndStatus(size: size, downloaded: downloaded)
        case .sizeOnly:
            .sizeOnly(size: size)
        }
    }

    // MARK: - Card

    private var card: some View {
        selectableButton
            .cardSurface(
                radius: 12,
                fill: chrome.usesAccentSurface ? Palette.accent.opacity(0.08) : Palette.cardFill,
                stroke: chrome.usesAccentSurface ? Palette.accent.opacity(0.55) : Palette.cardStroke
            )
            .hoverHighlight(
                RoundedRectangle(cornerRadius: 12, style: .continuous),
                isEnabled: chrome.showsHover,
                tint: Palette.accent, opacity: 0.06
            )
    }

    /// The card's button, disabled only when it really is disabled.
    ///
    /// The modifier is applied only in the disabled case rather than always
    /// with a flag: a disabled **ancestor** wins either way (`View.disabled(_:)`
    /// lets the higher view override the value set below it), but omitting
    /// the modifier leaves the card's own subtree free of a `.disabled(false)`
    /// that says nothing true.
    @ViewBuilder
    private var selectableButton: some View {
        if chrome.isDisabled {
            button.disabled(true)
        } else {
            button
        }
    }

    private var button: some View {
        Button {
            select()
        } label: {
            VStack(alignment: .leading, spacing: density.contentSpacing) {
                title
                presentation.subtitleSegments.reduce(Text("")) { combined, segment in
                    combined + Text(segment.text).font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(segment.isUpdateArrowSuffix ? Palette.engineText : Palette.primaryText)
                }
                Text(choice.blurb)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: density.spacerMinLength)
                footer
            }
            .padding(density.padding)
            .frame(maxWidth: .infinity, minHeight: density.minHeight, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsLinkCursor(isEnabled: !chrome.actionIsBlocked)
        // Onboarding marks the pick by surface colour alone; the trait keeps
        // the selection audible to VoiceOver on both surfaces.
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The title, with the selection badge on the surfaces that show one.
    private var title: some View {
        HStack(spacing: 6) {
            Text(choice.displayName)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Palette.primaryText)
            if chrome.showsSelectionBadge {
                Label("In use", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.accent)
            }
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        switch chrome.footer {
        case let .progress(bytes, total):
            ModelDownloadProgressView(bytes: bytes, total: total)
        case let .indeterminate(label):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Palette.accent)
                Text(label)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Palette.secondaryText)
            }
        case let .status(label):
            Text(label)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Palette.mutedText)
        case let .error(message):
            Text(message)
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.statusRed)
                .fixedSize(horizontal: false, vertical: true)
        case let .sizeOnly(size):
            Text(size)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Palette.mutedText)
        case let .sizeAndStatus(size, downloaded):
            Text("\(size) · \(downloaded ? "downloaded" : "not downloaded")")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(downloaded ? Palette.mutedText : Palette.statusRed)
        }
    }
}

private extension ModelChoiceCard {

    // MARK: - Overlay controls

    /// The transfer tooltip naming the target artifact.
    var updateHelp: String {
        "Update \(choice.displayName) to \(choice.currentArtifact.modelName)"
    }

    @ViewBuilder
    private var overlayControl: some View {
        switch chrome.overlay {
        case .none:
            EmptyView()
        case .delete:
            deleteControl
        case .download:
            circleOverlayButton(
                style: CircleOverlayButtonStyle(
                    icon: "arrow.down.circle",
                    iconSize: 14,
                    tint: Palette.accent,
                    hoverTint: Palette.accent,
                    hoverOpacity: 0.12,
                    help: "Download \(choice.displayName) model (\(choice.approximateSize))"
                )
            ) {
                download()
            }
        case let .update(enabled, reason):
            circleOverlayButton(
                style: CircleOverlayButtonStyle(
                    icon: "arrow.up.circle",
                    iconSize: 14,
                    tint: Palette.engineText,
                    hoverTint: Palette.engineText,
                    hoverOpacity: 0.12,
                    help: enabled ? updateHelp : (reason ?? updateHelp),
                    accessibilityLabel: updateHelp,
                    isEnabled: enabled
                )
            ) {
                update()
            }
        case .cancel:
            circleOverlayButton(
                style: CircleOverlayButtonStyle(
                    icon: "xmark",
                    iconSize: 12,
                    tint: Palette.secondaryText,
                    hoverTint: Palette.statusRed,
                    hoverOpacity: 0.16,
                    help: "Cancel transfer",
                    accessibilityLabel: "Cancel transfer"
                )
            ) {
                cancel()
            }
        case let .retry(enabled, reason):
            ModelCardPill(
                label: "Retry", isEnabled: enabled, help: enabled ? "" : (reason ?? "")
            ) {
                retry()
            }
        }
    }

    /// The delete affordance for a downloaded model; like the download
    /// overlay it stays enabled while selection is disabled or checking.
    private var deleteControl: some View {
        circleOverlayButton(
            style: CircleOverlayButtonStyle(
                icon: "trash",
                iconSize: 13,
                tint: Palette.secondaryText,
                hoverTint: Palette.statusRed,
                hoverOpacity: 0.16,
                help: "Delete downloaded model",
                accessibilityLabel: "Delete downloaded \(choice.displayName) model"
            )
        ) {
            delete()
        }
    }

    /// Appearance and wording of one circular overlay affordance. The
    /// download, update, delete, and cancel controls differ only in these facts.
    struct CircleOverlayButtonStyle {
        let icon: String
        let iconSize: CGFloat
        let tint: Color
        let hoverTint: Color
        let hoverOpacity: Double
        let help: String
        var accessibilityLabel: String?
        var isEnabled: Bool = true
    }

    /// One circular overlay affordance: a padded glyph on the pill fill,
    /// plain-styled with its hover wash and link cursor. A disabled control
    /// dims its glyph and fill, drops the hover wash and link cursor, and
    /// keeps its explanatory tooltip.
    @ViewBuilder
    private func circleOverlayButton(
        style: CircleOverlayButtonStyle,
        action: @escaping () -> Void
    ) -> some View {
        let button = Button(action: action) {
            Image(systemName: style.icon)
                .font(.system(size: style.iconSize))
                .foregroundStyle(style.isEnabled ? style.tint : style.tint.opacity(0.38))
                .padding(6)
                .background(
                    Circle().fill(Palette.pillFill.opacity(style.isEnabled ? 1 : 0.55))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!style.isEnabled)
        .hoverHighlight(
            Circle(), isEnabled: style.isEnabled,
            tint: style.hoverTint, opacity: style.hoverOpacity
        )
        .settingsLinkCursor(isEnabled: style.isEnabled)
        .help(style.help)
        if let accessibilityLabel = style.accessibilityLabel {
            button.accessibilityLabel(accessibilityLabel)
        } else {
            button
        }
    }
}

/// Capsule pill used for the card's Retry control. The disabled
/// variant dims its label and fill, drops the hover wash and link cursor, and
/// still carries the reason tooltip.
private struct ModelCardPill: View {
    let label: String
    let isEnabled: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(
                    Palette.primaryText.opacity(isEnabled ? 0.75 : 0.35)
                )
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(Palette.pillFill.opacity(isEnabled ? 1 : 0.6))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .hoverHighlight(
            Capsule(), isEnabled: isEnabled, tint: Palette.accent, opacity: 0.12
        )
        .settingsLinkCursor(isEnabled: isEnabled)
        .help(help)
    }
}
