import SwiftUI

/// The empty-pane staging entry gate: the pane holds no entries, no open
/// archive, and no import, and the model's staging entry would not
/// refuse a live, checking, modelless, disclosure-pending, update-in-flight,
/// or runtime-quarantined state. Pure so the gate stays testable without
/// rendering.
struct EmptyPaneStagingGate: Equatable {
    var paneIsEmpty: Bool
    var hasOpenArchive: Bool
    var isStaging: Bool
    var isLiveOrStopping: Bool
    var isCheckingModel: Bool
    var hasAvailableModel: Bool
    var awaitsProviderDisclosure: Bool
    var modelUpdateInFlight: Bool = false
    var isRuntimeQuarantined: Bool = false

    /// Whether a drop or pick on the empty pane can stage a file.
    var isOpen: Bool {
        paneIsEmpty && !hasOpenArchive && !isStaging && !isLiveOrStopping
            && !isCheckingModel && hasAvailableModel && !awaitsProviderDisclosure
            && !modelUpdateInFlight && !isRuntimeQuarantined
    }
}

/// Chronological transcript, oldest first, newest appended at the bottom.
///
/// Scroll behavior is a thin manual pin. The `ScrollView`-only role-scoped
/// default anchors (`.initialOffset`, `.sizeChanges`) do not apply to `List`
/// — `defaultScrollAnchor` associates its anchor only with a `ScrollView`,
/// so `List` relies entirely on the pin:
///
/// - Starting at the newest sentence is covered by `reAnchor` on appear and
///   on every entries change.
/// - Growth of the content under a stationary offset — a translation landing
///   on any row, a new entry, a viewport resize — re-anchors to the bottom
///   marker while pinned.
///
/// The manual pin is decided by scroll direction: only movement of the
/// offset *away* from the bottom (the user dragging up) can drop it, and
/// scrolling back down into the bottom re-engages it. That decision only
/// reads the distance on ticks where the content and viewport span held
/// still, so a translation landing in the same tick as a drag can't
/// masquerade as either. Distance measured from freshly grown content would
/// read the growth itself and drop the pin exactly when it must act, so
/// growth ticks never feed the pin decision.
/// Re-anchoring then chases the bottom marker on every geometry tick until
/// the content sits flush: a single scrollTo can land short while List's
/// estimated layout is still settling, so the chase converges quietly.
///
/// A finished archive record is the exception: it is a transcript of
/// something that already happened, so it opens at its oldest sentence and
/// the pin is released — nothing moves the viewport while the reader reads
/// it. The record's identity is what decides that: a record change (the
/// first record, a second record over the first, or the return to the live
/// feed) is made once, and the pin decision follows the mode the record
/// leaves behind.
struct TranscriptView: View {
    var model: AppModel
    /// Raises the main window's un-star question for a word popover. Forwarded
    /// straight from `ContentView`'s single slot: a popover is its own window,
    /// so the question cannot be raised from inside one.
    let onFavoriteRemovalRequest: (String) -> Void
    @AppStorage(ReadingAnnotation.storageKey) private var readingAnnotation = AppStorageDefaults.readingAnnotation
    @AppStorage(CursorMode.storageKey) private var cursorMode = AppStorageDefaults.cursorMode
    @AppStorage(UIScale.storageKey) private var uiScale = AppStorageDefaults.uiScale
    /// Scroll state held out of the body: per-tick geometry writes land on
    /// the model, never on this view's graph, so a drag doesn't re-diff
    /// the rows.
    @State private var scroll = PinnedScrollModel(
        topAnchorID: TranscriptView.topAnchorID,
        bottomAnchorID: TranscriptView.bottomAnchorID
    )
    /// Whether a file drag is over the empty pane's drop area.
    @State private var isEmptyDropTargeted = false
    /// The pane's live replacement signal the scroll model has already
    /// consumed. A new live session empties the pane, which removes the
    /// list together with its change handlers, so the rebuilt list compares
    /// this on appear and consumes the replacement it missed.
    @State private var appliedLiveFeedRevision = 0

    static let bottomAnchorID = "transcript-bottom-anchor"
    static let topAnchorID = "transcript-top-anchor"

    /// Creates the view. Production passes only the model and the removal
    /// callback: the view then owns a fresh scroll model that has consumed no
    /// live replacement yet. Injecting either lets a mounted test observe
    /// which replacement the view's first appearance has already handled.
    init(
        model: AppModel,
        onFavoriteRemovalRequest: @escaping (String) -> Void,
        scroll: PinnedScrollModel? = nil,
        appliedLiveFeedRevision: Int = 0
    ) {
        self.model = model
        self.onFavoriteRemovalRequest = onFavoriteRemovalRequest
        _scroll = State(initialValue: scroll ?? PinnedScrollModel(
            topAnchorID: TranscriptView.topAnchorID,
            bottomAnchorID: TranscriptView.bottomAnchorID
        ))
        _appliedLiveFeedRevision = State(initialValue: appliedLiveFeedRevision)
    }

    var body: some View {
        // Read here, in the body, and not inside the row closure: the matcher
        // accessor only *builds* a closure and observes nothing. This snapshot
        // read is belt-and-braces — `RubyTextView`'s own body resolves
        // membership and so observes the store directly — but it keeps the
        // transcript's dependence on favorite state visible at the surface
        // that hands the matcher down, and it re-runs this body when
        // membership changes.
        _ = model.favorites.snapshot
        // Reading it here makes the transcript re-render all rows when a
        // dictionary artifact becomes ready: degraded cold-start renders are
        // not cached, and the epoch also remeasures FlowLayout.
        let annotationEpoch = model.dictionaryRevision
        // Everything the rows share is hoisted out of the row closure: the
        // closure runs once per row, so a member access inside it is an O(n)
        // pass over the transcript per body evaluation.
        let pane = model.pane
        let entries = pane.entries
        // The gutter's shared width: the transcript's widest timestamp, so the
        // sentence column moves as one when the clock gains a digit.
        let gutterTemplate = TranscriptGutter.template(for: entries)
        let mode = scrollMode
        let newestID = entries.last?.id
        // The opened record's identity gates the viewing override, and the
        // override itself is read once here rather than per row.
        let displayLanguage = pane.openSessionID == nil ? nil : model.archiveViewingCode
        let favorites = model.favoriteSegmentMatcher
        // The pane-wide staging-entry gate, folded from the empty-pane
        // conditions and every refusal the model's staging entry applies.
        // It drives the tile, the drop wash, and the drop target so all
        // three agree on when a drop stages a file; a drop refused only
        // by live, checking, or missing-model state still reaches the
        // model for its refusal toast.
        let stagingGate = EmptyPaneStagingGate(
            paneIsEmpty: entries.isEmpty,
            hasOpenArchive: pane.openArchive != nil,
            isStaging: model.importStaging != nil,
            isLiveOrStopping: SessionPhaseMachine.isLiveOrStopping(model.phase),
            isCheckingModel: model.isCheckingModel,
            hasAvailableModel: !model.modelAvailability.isEmpty,
            awaitsProviderDisclosure: model.translationSession.providerAwaitingDisclosure != nil,
            modelUpdateInFlight: model.hasActiveModelUpdate,
            isRuntimeQuarantined: model.isRuntimeQuarantined
        )
        let canStage = stagingGate.isOpen
        let plan = model.retranslate.plan(
            surface: retranslateSurface,
            target: retranslateTarget
        )
        return Group {
            if entries.isEmpty {
                emptyState(canStage: canStage)
                    .background(
                        isEmptyDropTargeted && canStage
                            ? Theme.accentPink.opacity(0.06)
                            : Color.clear
                    )
                    .dropDestination(for: URL.self) { urls, _ in
                        let currentPane = model.pane
                        guard currentPane.entries.isEmpty, currentPane.openArchive == nil,
                              model.importStaging == nil, let first = urls.first
                        else { return false }
                        return model.stageImportedFile(url: first, securityScoped: true)
                    } isTargeted: { targeted in
                        isEmptyDropTargeted = targeted && canStage
                    }
            } else {
                ScrollViewReader { proxy in
                    List {
                        PinnedListAnchorRow(id: Self.topAnchorID, topPadding: 16)
                        ForEach(entries) { entry in
                            TranscriptRow(
                                entry: entry,
                                gutterTemplate: gutterTemplate,
                                translationCell: pane.translationCell(for: entry.sentence.index),
                                displayLanguage: displayLanguage,
                                annotation: readingAnnotation,
                                scale: uiScale,
                                cursorMode: cursorMode,
                                onCopy: { text in model.copySnippet(text) },
                                onLookup: { request in
                                    model.handleLookupTap(
                                        request,
                                        anchor: .transcript(
                                            sentenceIndex: entry.sentence.index,
                                            tokenIndex: request.tappedAt
                                        )
                                    )
                                },
                                lookupPopover: { tokenIndex in
                                    lookupPopover(entry.sentence.index, tokenIndex)
                                },
                                lookupAnchorToken: {
                                    guard case let .transcript(sentenceIndex, tokenIndex) = model.tapLookup.anchor,
                                          sentenceIndex == entry.sentence.index
                                    else { return nil }
                                    return tokenIndex
                                },
                                annotationEpoch: annotationEpoch,
                                isFavorite: favorites,
                                onRetry: { sentence in model.retranslate.retranslateSentence(sentence) },
                                plan: plan,
                                fadesIn: TranscriptScrollPin.rowFadesIn(
                                    in: mode, isNewest: entry.id == newestID
                                )
                            )
                            .id(entry.id)
                            .pinnedListRow(
                                insets: EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
                            )
                        }
                        PinnedListAnchorRow(id: Self.bottomAnchorID, bottomPadding: 12)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(
                        isEmptyDropTargeted && canStage
                            ? Theme.accentPink.opacity(0.06)
                            : Color.clear
                    )
                    // Circular jump buttons, stacked bottom-trailing (clears the
                    // toast zone at the top-trailing corner where the toast stack
                    // mounts).
                    .overlay(alignment: .bottomTrailing) {
                        ScrollJumpButtons(scroll: scroll, proxy: proxy)
                            .padding(.trailing, 24)
                            .padding(.bottom, 20)
                    }
                    // The bottom marker row is 1pt tall; without this List enforces
                    // a minimum row height that would keep it from sitting flush.
                    .environment(\.defaultMinListRowHeight, 1)
                    .onScrollGeometryChange(for: TranscriptScrollPin.Snapshot.self) { geometry in
                        TranscriptScrollPin.Snapshot(
                            offsetY: geometry.contentOffset.y,
                            contentHeight: geometry.contentSize.height,
                            containerHeight: geometry.containerSize.height,
                            insetTop: geometry.contentInsets.top,
                            insetBottom: geometry.contentInsets.bottom
                        )
                    } action: { old, new in
                        scroll.handle(old: old, new: new, proxy: proxy)
                    }
                    .onChange(of: model.pane.entriesRevision) { _, _ in
                        // Structural changes only — a new entry, a record swap, a
                        // clear. A landed translation grows its row instead, and the
                        // geometry tick re-anchors for that while pinned; it must not
                        // re-diff the list for every landing.
                        guard TranscriptScrollPin.followsTail(in: mode) else { return }
                        scroll.reAnchor(proxy)
                    }
                    .onChange(of: model.pane.openSessionID) { _, newID in
                        // A record opens at its oldest sentence; the live feed
                        // resumes following its tail. A second record is a change
                        // too: the mode does not move, the content does.
                        scroll.applyRecord(newID, proxy: proxy)
                    }
                    .onChange(of: model.pane.liveFeedRevision) { _, newRevision in
                        // A new live session replaced the previous transcript.
                        // The record identity stays nil on both sides, so this
                        // replacement event is what re-pins the new live list.
                        appliedLiveFeedRevision = newRevision
                        scroll.applyLiveReplacement(proxy)
                    }
                    .onAppear {
                        let liveRevision = model.pane.liveFeedRevision
                        if liveRevision != appliedLiveFeedRevision,
                           model.pane.openSessionID == nil
                        {
                            // The list was rebuilt after the pane emptied for
                            // a new live session: the replacement fired while
                            // no list was mounted to hear it.
                            appliedLiveFeedRevision = liveRevision
                            scroll.applyLiveReplacement(proxy)
                            return
                        }
                        // List has no `.initialOffset` anchor (ScrollView-only);
                        // start pinned at the newest sentence — unless a record is
                        // already open, which starts at its oldest.
                        scroll.applyRecord(model.pane.openSessionID, proxy: proxy)
                        guard TranscriptScrollPin.followsTail(in: scrollMode) else { return }
                        scroll.reAnchor(proxy)
                    }
                    .onChange(of: readingAnnotation) { _, _ in
                        // Mode toggles resize every row; re-anchor if pinned.
                        scroll.reAnchor(proxy)
                    }
                    .onChange(of: uiScale) { _, _ in
                        // Scaling resizes every row; re-anchor if pinned.
                        scroll.reAnchor(proxy)
                    }
                    .onChange(of: cursorMode) { _, _ in
                        // Dictionary mode restructures every row's flow children
                        // (per-token units, no plain-run folding), changing row
                        // heights; re-anchor if pinned.
                        scroll.reAnchor(proxy)
                    }
                }
            }
        }
    }

    /// The transcript the pane holds: the live feed, or a finished archive
    /// record. Read from the archive state rather than from the scroll
    /// model, so the mode and the content change that comes with it are
    /// decided from one source — the record is already open when its rows
    /// land, and a content change must not be read as a live append.
    private var scrollMode: TranscriptScrollPin.Mode {
        model.pane.openSessionID == nil ? .live : .archive
    }

    /// Which surface the transcript is rendering for the re-translate plan:
    /// the opened record's pane, or the live feed.
    private var retranslateSurface: RetranslateSurface {
        model.pane.openSessionID == nil ? .live : .archive
    }

    /// The language the pane retries toward: the opened record's viewed
    /// language, or the configured live target.
    private var retranslateTarget: TargetLanguage {
        guard model.pane.openSessionID != nil else { return model.translationSettings.targetLanguage }
        return TargetLanguage(
            code: model.archiveViewingCode ?? model.translationSettings.targetLanguage.code
        )
    }

    /// The anchor word's popover presentation: the binding is true only while
    /// this exact word is the lookup's anchor (a different-word retap
    /// dismisses and re-presents). The popover content reads the pinned lookup
    /// in its own body, so pager steps and fallback promotions refresh it
    /// without re-presenting.
    ///
    /// Handed to each row as a closure that only the anchor word's
    /// `RubyTextView` body invokes; the binding getter is that word's anchor
    /// observation. Only a new tap at another anchor, a dismissal, or a clear
    /// re-runs every row's anchor reader — pager steps and fallback promotions
    /// leave the rows alone.
    private func lookupPopover(
        _ sentenceIndex: Int, _ tokenIndex: Int
    ) -> RubyTextView.LookupPopover {
        let anchor = LookupAnchor.transcript(
            sentenceIndex: sentenceIndex, tokenIndex: tokenIndex
        )
        return RubyTextView.LookupPopover(
            isPresented: model.lookupPopoverBinding(for: anchor),
            content: {
                DictionaryPopoverView(
                    model: model,
                    anchor: anchor,
                    onFavoriteRemovalRequest: onFavoriteRemovalRequest
                )
            }
        )
    }

    /// The empty pane: the live-session invitation, then the one import
    /// entry — a divider and the drop tile while staging can engage. The
    /// tile exists only here while the pane is empty and no import is
    /// under way; the pane-wide drop target covers the whole pane under
    /// the same gate. The first dropped file stages. The block fills the
    /// pane's height so its contents center as one unit, tile included
    /// or not.
    private func emptyState(canStage: Bool) -> some View {
        VStack(spacing: 8) {
            Text("No transcript yet")
                .font(ScaledFont.title3(uiScale.factor))
                .foregroundStyle(Theme.secondaryText)
            Text("Press Start session to transcribe Japanese audio playing on this Mac.")
                .font(ScaledFont.callout(uiScale.factor))
                .foregroundStyle(Theme.secondaryText.opacity(0.7))
                .multilineTextAlignment(.center)
            if canStage {
                HStack(spacing: 12) {
                    Rectangle().fill(Theme.divider).frame(height: 1)
                    Text("OR")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.2)
                        .foregroundStyle(Theme.secondaryText)
                    Rectangle().fill(Theme.divider).frame(height: 1)
                }
                .frame(width: 340)
                .padding(.top, 14)
                FileImportDropTile(
                    title: "Transcribe an audio file",
                    detail: FileImportUICopy.dropTileDetail
                ) { url in
                    model.stageImportedFile(url: url, securityScoped: true)
                }
                .frame(width: 340)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }
}
