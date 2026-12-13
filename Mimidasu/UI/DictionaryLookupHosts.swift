import SwiftUI

// MARK: - Shared popover binding

extension AppModel {
    /// The "get: anchor match / set: dismiss" binding behind every
    /// dictionary-popover presentation (the live strip and each transcript
    /// word anchor): true while the lookup is anchored at `anchor`;
    /// dismissal (and Escape) clears the anchor only when this surface
    /// owns it, so a stale binding from a virtualized-off-screen row can
    /// never clobber a newer popover.
    func lookupPopoverBinding(for anchor: LookupAnchor) -> Binding<Bool> {
        Binding(
            get: { self.tapLookup.anchor == anchor },
            set: { isPresented in
                if !isPresented {
                    self.tapLookup.dismissPopover(from: anchor)
                }
            }
        )
    }
}

// MARK: - Hosts

/// The un-star step every star site runs: the model has already decided whether
/// a press was an add or a removal still to be confirmed, and only the latter is
/// worth a question. Filing the question is the window's job, so the headword
/// goes out and the host keeps nothing.
///
/// Takes the outcome rather than the entry so all three sites share it — the
/// dictionary search row has a `DictionarySearchHit`, not a `JMDictEntry`, and a
/// signature the row cannot call is a signature that will drift into a second,
/// private copy.
@MainActor
func forwardRemovalRequest(_ outcome: FavoriteToggle, to onRequest: (String) -> Void) {
    if case let .pendingRemoval(headword) = outcome {
        onRequest(headword)
    }
}

extension AppModel {
    /// The un-star step every pinned dictionary host runs: the model has
    /// already decided whether a press was an add or a removal still to be
    /// confirmed, and only the latter is worth a question. Filing the
    /// question is the window's job, so the headword goes out and the host
    /// keeps nothing. One copy, reached through `dictionaryPinnedContent`,
    /// so the popover and the card cannot drift into two wirings.
    func requestRemovalIfPending(_ entry: JMDictEntry, to onRequest: (String) -> Void) {
        forwardRemovalRequest(toggleFavorite(entry), to: onRequest)
    }
}

/// The pinned lookup's content, shared by the popover and the sidebar card:
/// one switch over the presentation's answer, so the two hosts can never
/// drift on which state renders what. The found branch resolves the entry
/// through the plan's selection policy — the presentation's page, read
/// directly, in bounds or not — and renders the shared definition; a
/// selection that lands nowhere falls back to `emptyDefinition`, the
/// popover drawing nothing and the card its hint. The not-found branch
/// measures itself into the host's top-section probe and zeroes the probes
/// the state does not mount. A `.noHit`/`.failure` answer never pins (see
/// `LookupPresentation.content`); it renders blank so the switch stays
/// total without trapping.
@MainActor
@ViewBuilder
func dictionaryPinnedContent(
    for presentation: LookupPresentation,
    plan: DictionaryDefinitionPlan,
    model: AppModel,
    onFavoriteRemovalRequest: @escaping (String) -> Void,
    sensesViewportHeight: CGFloat? = nil,
    onTopSectionHeightChange: @escaping (CGFloat) -> Void = { _ in },
    onAlsoHeightChange: @escaping (CGFloat) -> Void = { _ in },
    onSensesHeightChange: @escaping (CGFloat) -> Void = { _ in },
    @ViewBuilder emptyDefinition: () -> some View
) -> some View {
    switch presentation.content {
    case let .found(result, also, origin):
        if let index = plan.displayEntryIndex(
            in: result.entries, requestedIndex: presentation.entryIndex
        ) {
            let entry = result.entries[index]
            DictionaryEntryContentView(
                plan: plan,
                entry: entry,
                entryCount: result.entries.count,
                entryIndex: index,
                also: also,
                displayOrigin: origin,
                isFavorite: model.isFavorite(entry),
                sensesViewportHeight: sensesViewportHeight,
                onTopSectionHeightChange: onTopSectionHeightChange,
                onAlsoHeightChange: onAlsoHeightChange,
                onSensesHeightChange: onSensesHeightChange,
                onToggleFavorite: {
                    model.requestRemovalIfPending(entry, to: onFavoriteRemovalRequest)
                },
                onCopy: { model.copySnippet(entry.headword ?? "") },
                onSelectAlso: { result in model.selectAlsoPill(result) },
                isFavoritePillLead: { result in model.isFavoriteLead(result) },
                onStepEntry: { index in model.tapLookup.stepEntry(to: index) }
            )
        } else {
            emptyDefinition()
        }
    case let .notFound(surface, related):
        DictionaryNotFoundView(
            surface: surface, related: related, copyPlacement: plan.copyPlacement,
            onSelectRelated: { result in model.selectAlsoPill(result) },
            onCopy: { model.copySnippet(surface) }
        )
        .onHeightChange { height in onTopSectionHeightChange(height) }
        .onAppear {
            // Probes this state doesn't mount keep the viewport
            // math at their zero-content values.
            onAlsoHeightChange(0)
            onSensesHeightChange(0)
        }
    case .noHit, .failure:
        // Unreachable: a stored presentation only ever holds the
        // pinnable answers. Rendered blank so the switch stays total
        // without trapping.
        EmptyView()
    }
}

/// The popover presented by the surface that owns the lookup: the shared
/// entry content with the icon copy control, or the not-found state with
/// its related suggestions.
///
/// The lookup is read in this body, so a pager step or a fallback promotion
/// refreshes a presented popover. While the popover closes, the pinned
/// presentation keeps the content in place, so a dismissal animates out
/// instead of collapsing.
struct DictionaryPopoverView: View {
    var model: AppModel
    /// The surface that owns this popover, so the reading host is the owner.
    let anchor: LookupAnchor
    /// Raises the window-level un-star question. The popover cannot own it: an
    /// alert inside a `.popover` presents as a sheet on the popover's own
    /// window, and closing the popover underneath it strands that sheet's
    /// dimming backdrop. The main window presents it instead, so the question
    /// outlives the popover — the same place the sidebar card's lands.
    let onFavoriteRemovalRequest: (String) -> Void

    var body: some View {
        if let presentation = model.tapLookup.popoverItem(for: anchor) ?? model.tapLookup.presentation {
            dictionaryPinnedContent(
                for: presentation,
                plan: DictionaryDefinitionPlan(mode: .popover),
                model: model,
                onFavoriteRemovalRequest: onFavoriteRemovalRequest,
                emptyDefinition: { EmptyView() }
            )
            .padding(16)
            .frame(width: 400, alignment: .topLeading)
            .background(Theme.toastBackground)
        }
    }
}

/// The sidebar DICTIONARY card: last lookup pinned for the session, or an
/// empty state (header + hint) before the first hit. Never collapses the
/// slot; visibility itself is mode-gated by `SidebarView`.
///
/// Every sense and gloss is expanded; when they don't fit the free sidebar
/// space only the sense rows scroll — the headword/badges/pitch block above
/// and the "also:" row below stay fixed. The `GeometryReader` slot claims
/// the space the engine-mode `Spacer()` would take (`layoutPriority(1)` in
/// `SidebarView`), while the visible chrome keeps hugging its content.
struct DictionaryCardView: View {
    var model: AppModel
    /// Raises the window-level un-star question. Shared with
    /// `DictionaryPopoverView` — one slot, one alert, in the window that owns
    /// both hosts (see `FavoriteRemovalConfirmation`).
    let onFavoriteRemovalRequest: (String) -> Void

    /// Measured fixed-chrome pieces feeding `sensesViewport`: the
    /// DICTIONARY label, the entry's fixed top section, and the "also:"
    /// row. All are viewport-independent, so the derivation settles
    /// instead of feeding back.
    @State private var labelHeight: CGFloat = 0
    @State private var topSectionHeight: CGFloat = 0
    @State private var alsoHeight: CGFloat = 0
    /// Natural height of all sense rows — what the viewport clamps against.
    @State private var sensesContentHeight: CGFloat = 0
    /// Whether the pointer is on the DICTIONARY kicker, which tints the opener
    /// (`dictionaryOpener`).
    @State private var isHovering = false

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        GeometryReader { geo in
            card(freeHeight: geo.size.height)
        }
    }

    private func card(freeHeight: CGFloat) -> some View {
        let presentation = model.tapLookup.presentation
        let plan = DictionaryDefinitionPlan(mode: .sidebarCard)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                dictionaryOpener
                Spacer(minLength: 8)
                if let presentation,
                   case let .found(result, _, _) = presentation.content,
                   plan.rendersEntryPager,
                   result.entries.count > 1
                {
                    DictionaryEntryPager(
                        entryIndex: presentation.entryIndex,
                        entryCount: result.entries.count,
                        onStep: { index in model.tapLookup.stepEntry(to: index) }
                    )
                }
            }
            // The pager's height is reserved even when it is absent, so the
            // header row never changes height between lookups.
            .frame(height: DictionaryEntryPager.height)
            .onHeightChange { height in labelHeight = height }
            if let presentation {
                pinnedContent(presentation, plan: plan, freeHeight: freeHeight)
            } else {
                emptyHint
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    /// The card's kicker doubles as the card's opener: the card holds one
    /// pinned lookup, and the window holds the whole searchable dictionary, so
    /// the label is the one control on the card that reaches it. It reads as a
    /// link rather than as chrome — pointer, hover tint, and the window's own
    /// book glyph — because a static kicker next to a live entry would promise
    /// nothing. The tint is the shared accent, the one the reference window's
    /// switcher already uses to mark the selected mode.
    private var dictionaryOpener: some View {
        Button {
            ReferenceWindow.open(.dictionary, with: openWindow)
        } label: {
            HStack(spacing: 4) {
                KickerLabel("DICTIONARY", color: kickerColor)
                Image(systemName: ReferenceMode.dictionary.icon)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(kickerColor)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { hovering in isHovering = hovering }
        .help("Search the dictionary")
        .accessibilityLabel("Search the dictionary")
    }

    private var kickerColor: Color {
        isHovering ? Theme.accentPink : Theme.secondaryText
    }

    /// The pinned content per state: the shared module's switch, fed the
    /// card's plan and the card's viewport. The module routes the not-found
    /// block through the top-section probe so the (sense-less) viewport
    /// math stays settled while it is up, and falls back to the card's hint
    /// when a stale page leaves the found state with no entry to show.
    private func pinnedContent(
        _ presentation: LookupPresentation, plan: DictionaryDefinitionPlan, freeHeight: CGFloat
    ) -> some View {
        dictionaryPinnedContent(
            for: presentation,
            plan: plan,
            model: model,
            onFavoriteRemovalRequest: onFavoriteRemovalRequest,
            sensesViewportHeight: sensesViewport(freeHeight: freeHeight),
            onTopSectionHeightChange: { height in topSectionHeight = height },
            onAlsoHeightChange: { height in alsoHeight = height },
            onSensesHeightChange: { height in sensesContentHeight = height },
            emptyDefinition: { emptyHint }
        )
    }

    private var emptyHint: some View {
        Text("Tap a word in the transcript to see its definition here.")
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Height for the senses viewport: the full row height when everything
    /// fits, otherwise whatever is left of the sidebar slot after the fixed
    /// chrome (card padding, label + gap, top section + gap, "also:" row +
    /// gap) and the engine-mode `Spacer` minimum below the card.
    private func sensesViewport(freeHeight: CGFloat) -> CGFloat {
        let chrome = 2 * 14 // card padding
            + labelHeight + 10
            + topSectionHeight + 8
            + alsoHeight + 8
        let room = max(0, freeHeight - chrome - 8)
        return min(sensesContentHeight, room)
    }
}
