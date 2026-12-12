import SwiftUI

/// The shared model-choice card: one card per ASR model choice, rendered by
/// the Settings model row and the onboarding model row alike.
///
/// The card owns the chrome — the title, the surface, the hover treatment,
/// the overlay controls and the footer — and none of the decisions: the
/// selection action arrives as a closure, the downloader arrives injected,
/// and every difference between the two surfaces arrives as a flag.
///
/// The card never sees `AppModel`: it takes the resolved model URL, the
/// selection state, the disabled state and the action.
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
        /// A failed download.
        case error(message: String)
        /// The size alone.
        case sizeOnly(size: String)
        /// The size plus whether the model is downloaded.
        case sizeAndStatus(size: String, downloaded: Bool)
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
        /// The download overlay renders.
        var showsDownloadOverlay: Bool
        /// The delete overlay renders.
        var showsDelete: Bool
        /// What the footer shows.
        var footer: Footer
    }

    // MARK: - Parameters

    /// The choice this card stands for.
    let choice: ASRModelChoice
    /// The resolved model file, or `nil` while it is missing.
    let resolvedURL: URL?
    /// The downloader this card reports on. Injected, never created here:
    /// the Settings row owns one per choice, the onboarding row shares one
    /// across all three cards.
    let downloader: ModelDownloader
    /// Whether this choice is the selected one.
    ///
    /// Settings reads it as "this is the model in use"; onboarding reads it
    /// as "this is the download target". The expression is the same
    /// (`asrModelSettings.selected == choice`), the meaning is not.
    let isSelected: Bool
    /// Whether the card may not be selected right now.
    let selectionDisabled: Bool
    /// The selection action.
    let onSelect: () -> Void
    /// Whether the title carries the selection badge. The badge marks the
    /// *selected* card, so it needs the flag and the selection.
    let showsSelectionBadge: Bool
    /// Whether the download overlay renders.
    let showsDownloadControls: Bool

    /// Whether the delete control renders in the overlay slot.
    var showsDelete: Bool = false
    /// The delete action. The row owns the confirmation; the card only reports
    /// the press.
    var onDelete: () -> Void = {}

    /// Whether the footer's progress/error branch is limited to the selected
    /// card.
    let statusOnlyWhenSelected: Bool
    /// How the footer's resting line reads.
    let footerStyle: FooterStyle
    /// How tightly the card packs its content.
    var density: Density = .regular

    // MARK: - Body

    var body: some View {
        card
            .overlay(alignment: .topTrailing) {
                if chrome.showsDelete {
                    deleteControl.padding(density.padding)
                } else if chrome.showsDownloadOverlay {
                    downloadControls.padding(density.padding)
                }
            }
    }

    // MARK: - Chrome

    /// The badge marks the *selected* card: it needs the flag and the
    /// selection.
    private var showsBadge: Bool {
        showsSelectionBadge && isSelected
    }

    /// The hover wash never shows while the card is disabled or already
    /// selected.
    private var showsHover: Bool {
        !selectionDisabled && !isSelected
    }

    /// The footer's progress/error branch, gated on the selection.
    private var showsDownloadStatus: Bool {
        statusOnlyWhenSelected ? isSelected : true
    }

    /// The chrome decisions, as data.
    var chrome: Chrome {
        Chrome(
            showsSelectionBadge: showsBadge,
            isDisabled: selectionDisabled,
            usesAccentSurface: isSelected,
            actionIsBlocked: blocksSelection,
            showsHover: showsHover,
            showsDownloadOverlay: showsDownloadControls,
            showsDelete: showsDelete,
            footer: footerPlan
        )
    }

    /// The selection action is blocked when the card may not be selected, or
    /// when it already is the selected one — pressing the model in use must
    /// not re-resolve and re-warm it.
    ///
    /// This is the source of the fact; the chrome carries it, and the button
    /// reads the chrome, so the two can never disagree.
    private var blocksSelection: Bool {
        selectionDisabled || isSelected
    }

    /// The card's selection action. Internal so the rule is testable without
    /// pressing a button.
    func select() {
        guard !chrome.actionIsBlocked else { return }
        onSelect()
    }

    /// The footer's content, as data.
    private var footerPlan: Footer {
        Self.footerPlan(
            state: downloader.state,
            showsDownloadStatus: showsDownloadStatus,
            footerStyle: footerStyle,
            size: choice.approximateSize,
            downloaded: resolvedURL != nil
        )
    }

    /// The footer's content, as a pure function of the downloader's state.
    /// The rules — the selection gate, the stale-`.done` fall-through — are
    /// rules, and a rule is testable when it is a function of its inputs.
    static func footerPlan(
        state: ModelDownloader.State,
        showsDownloadStatus: Bool,
        footerStyle: FooterStyle,
        size: String,
        downloaded: Bool
    ) -> Footer {
        guard showsDownloadStatus else {
            return restingFooter(footerStyle: footerStyle, size: size, downloaded: downloaded)
        }
        switch state {
        case let .downloading(_, bytes, total):
            return .progress(bytes: bytes, total: total)
        case let .failed(message):
            return .error(message: message)
        default:
            // A stale `.done` (the file deleted after a completed download)
            // must not read "downloaded": it falls through to the resting
            // line, which reads the resolved URL.
            return restingFooter(footerStyle: footerStyle, size: size, downloaded: downloaded)
        }
    }

    /// The footer's resting line.
    private static func restingFooter(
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
                Text(choice.modelName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Palette.primaryText)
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
    @ViewBuilder
    private var title: some View {
        if showsSelectionBadge {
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
        } else {
            Text(choice.displayName)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Palette.primaryText)
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        switch chrome.footer {
        case let .progress(bytes, total):
            ModelDownloadProgressView(bytes: bytes, total: total)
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

    /// Download affordances for a missing model; these stay enabled even
    /// while selection is disabled (mid-session or not-yet-downloaded).
    @ViewBuilder
    private var downloadControls: some View {
        switch downloader.state {
        case .downloading:
            SettingsPill(label: "Cancel") { downloader.cancel() }
        case .failed:
            SettingsPill(label: "Retry") { downloader.start() }
        default:
            if resolvedURL == nil {
                Button {
                    downloader.start()
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.accent)
                        .padding(6)
                        .background(Circle().fill(Palette.pillFill))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverHighlight(Circle(), tint: Palette.accent, opacity: 0.12)
                .settingsLinkCursor()
                .help("Download \(choice.displayName) model (\(choice.approximateSize))")
            }
        }
    }

    /// The delete affordance for a downloaded model; like the download
    /// overlay it stays enabled while selection is disabled.
    private var deleteControl: some View {
        Button {
            onDelete()
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 13))
                .foregroundStyle(Palette.secondaryText)
                .padding(6)
                .background(Circle().fill(Palette.pillFill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(Circle(), tint: Palette.statusRed, opacity: 0.16)
        .settingsLinkCursor()
        .help("Delete downloaded model")
        .accessibilityLabel("Delete downloaded \(choice.displayName) model")
    }
}
