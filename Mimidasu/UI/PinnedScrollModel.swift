import SwiftUI

/// Scroll-side state for a manual bottom-pinned scroll view (the
/// transcript list and the translation overlay), held out of the owning
/// view so per-tick geometry writes never invalidate the row-diffing
/// body: the raw snapshot, pin flag, and coalescing flag are written
/// every tick but read only inside these handlers — no body observes
/// them — while the jump buttons observe just the two visibility flags,
/// which are assigned only on an actual flip.
@Observable
@MainActor
final class PinnedScrollModel {
    /// Performs one scroll request on the composed list: its
    /// `ScrollViewReader` proxy in the app, or a recorder in tests.
    typealias ScrollAction = @MainActor @Sendable (_ anchorID: String, _ anchor: UnitPoint) -> Void

    private var snapshot: TranscriptScrollPin.Snapshot?
    private(set) var pinnedToBottom = true
    /// Coalesces bursts of re-anchor requests into a single scrollTo.
    private var reAnchorScheduled = false
    /// Identifies the transcript a queued re-anchor belongs to: a block from
    /// an older transcript must not scroll the current one.
    private var reAnchorGeneration = 0
    /// The open record's id; nil for the live feed. The transcript the
    /// pane holds follows from it, so the two can never disagree.
    private var recordID: Int64?
    /// The record's opening jump: pending until the viewport sits flush
    /// with the content top.
    private(set) var topJumpPending = false
    /// The jump's scroll has been issued and its landing has not been seen
    /// yet: the next tick tells whether it landed flush or short.
    private var topJumpInFlight = false
    /// How many jumps the pending record has been given.
    private var topJumpsIssued = 0
    /// Coalesces bursts of top-jump requests into a single scrollTo.
    private var topJumpScheduled = false
    /// Identifies the transcript a queued jump belongs to: a block from an
    /// older transcript must not scroll the current one.
    private var topJumpGeneration = 0

    private(set) var showUpButton = false
    private(set) var showDownButton = false

    private let topAnchorID: String
    private let bottomAnchorID: String

    init(topAnchorID: String, bottomAnchorID: String) {
        self.topAnchorID = topAnchorID
        self.bottomAnchorID = bottomAnchorID
    }

    /// The transcript the pane holds: the live feed, or the open record. A
    /// record is a finished transcript; the live feed is a growing one.
    private var mode: TranscriptScrollPin.Mode {
        recordID == nil ? .live : .archive
    }

    /// Applies a record change: the live feed follows its tail, a finished
    /// record opens at its oldest sentence with the pin released, so no
    /// content change moves the viewport afterwards.
    ///
    /// A second record is a change too: the mode does not move, but the
    /// content does, so the new record still opens at its oldest sentence.
    ///
    /// The jump to the top is scheduled rather than immediate: the
    /// record's rows are not laid out when the record opens, and the
    /// scroll range is not final until they are.
    func applyRecord(_ recordID: Int64?, proxy: ScrollViewProxy) {
        applyRecord(recordID, scroll: Self.scrollAction(for: proxy))
    }

    func applyRecord(_ recordID: Int64?, scroll: @escaping ScrollAction) {
        guard recordID != self.recordID else { return }
        self.recordID = recordID
        let change = TranscriptScrollPin.modeChange(to: mode)
        pinnedToBottom = change.pinnedAfter
        topJumpPending = change.jumpsToTop
        abandonPreviousTranscript()
        refreshVisibility()
        if change.jumpsToTop {
            issueTopJump(scroll: scroll)
        }
    }

    /// Applies a live-transcript replacement: a fresh live session starts
    /// at its newest sentence even when the previous live feed's pin had
    /// been released. The live rule decides the pin, every request and the
    /// geometry left over from the previous transcript are abandoned, and
    /// the new list is re-anchored to its tail.
    func applyLiveReplacement(_ proxy: ScrollViewProxy) {
        applyLiveReplacement(scroll: Self.scrollAction(for: proxy))
    }

    func applyLiveReplacement(scroll: @escaping ScrollAction) {
        recordID = nil
        let change = TranscriptScrollPin.modeChange(to: .live)
        pinnedToBottom = change.pinnedAfter
        topJumpPending = change.jumpsToTop
        abandonPreviousTranscript()
        refreshVisibility()
        reAnchor(scroll: scroll)
    }

    /// Abandons every request queued for the previous transcript and drops
    /// its geometry snapshot: its blocks must neither scroll nor spend the
    /// jump budget of the next transcript, and its geometry says nothing
    /// about the next transcript's buttons.
    private func abandonPreviousTranscript() {
        topJumpInFlight = false
        topJumpsIssued = 0
        topJumpGeneration &+= 1
        topJumpScheduled = false
        reAnchorGeneration &+= 1
        reAnchorScheduled = false
        snapshot = nil
    }

    /// Consumes one geometry tick: re-evaluates the pin decision, refreshes
    /// jump-button visibility, and chases the bottom marker as decided. A
    /// tick that flips nothing and re-anchors nowhere touches no observed
    /// property, so it renders nothing.
    func handle(
        old: TranscriptScrollPin.Snapshot,
        new: TranscriptScrollPin.Snapshot,
        proxy: ScrollViewProxy
    ) {
        handle(old: old, new: new, scroll: Self.scrollAction(for: proxy))
    }

    func handle(
        old: TranscriptScrollPin.Snapshot,
        new: TranscriptScrollPin.Snapshot,
        scroll: @escaping ScrollAction
    ) {
        snapshot = new
        settleTopJump(old: old, new: new, scroll: scroll)
        let tick = TranscriptScrollPin.tick(
            old: old, new: new, pinned: pinnedToBottom, mode: mode
        )
        pinnedToBottom = tick.pinnedAfter
        refreshVisibility()
        if tick.reanchors {
            reAnchor(scroll: scroll)
        }
    }

    /// Up button: release the pin and jump to the oldest sentence (no
    /// chase: the pin is off, so nothing re-fires until the user scrolls
    /// back down). The reader has taken over the position, so a pending
    /// record jump is dropped.
    func unpinAndScrollToTop(_ proxy: ScrollViewProxy) {
        unpinAndScrollToTop(scroll: Self.scrollAction(for: proxy))
    }

    func unpinAndScrollToTop(scroll: @escaping ScrollAction) {
        pinnedToBottom = false
        topJumpPending = false
        topJumpInFlight = false
        refreshVisibility()
        scrollToTop(scroll: scroll)
    }

    /// Down button: re-engage the pin and chase the bottom marker. A
    /// finished record has no tail to follow, so its down button is a
    /// one-shot jump to the newest sentence: the pin stays released and
    /// nothing chases the marker afterwards.
    func repinAndChase(_ proxy: ScrollViewProxy) {
        repinAndChase(scroll: Self.scrollAction(for: proxy))
    }

    func repinAndChase(scroll: @escaping ScrollAction) {
        // The reader has taken over the position: a pending opening or
        // retry jump must not undo their move.
        topJumpPending = false
        topJumpInFlight = false
        guard TranscriptScrollPin.downButtonRepins(in: mode) else {
            scrollToBottom(scroll: scroll)
            return
        }
        pinnedToBottom = true
        refreshVisibility()
        reAnchor(scroll: scroll)
    }

    /// Scrolls to the bottom marker on the next runloop tick, once the
    /// layout that triggered the call has landed. Coalesces bursts of
    /// geometry ticks into a single scrollTo; if the landing ends up short
    /// of flush, the chase continues from the geometry handler. The pin is
    /// re-checked at execution time so a user drag that slipped in between
    /// still wins.
    func reAnchor(_ proxy: ScrollViewProxy) {
        reAnchor(scroll: Self.scrollAction(for: proxy))
    }

    func reAnchor(scroll: @escaping ScrollAction) {
        guard !reAnchorScheduled else { return }
        reAnchorScheduled = true
        let generation = reAnchorGeneration
        DispatchQueue.main.async { @MainActor [self] in
            // A transcript change abandoned this anchor: it must not scroll
            // the new transcript or clear the new anchor's scheduled flag.
            guard generation == reAnchorGeneration else { return }
            reAnchorScheduled = false
            guard pinnedToBottom else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scroll(bottomAnchorID, .bottom)
            }
        }
    }

    private func scrollToTop(scroll: ScrollAction) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scroll(topAnchorID, .top)
        }
    }

    /// Scrolls to the bottom marker once, without a chase: a finished
    /// record's one-shot jump to its newest sentence.
    private func scrollToBottom(scroll: ScrollAction) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scroll(bottomAnchorID, .bottom)
        }
    }

    /// The record's opening jump: settled when the viewport sits flush with
    /// the content top. A jump that landed short of the top — the record's
    /// rows were not laid out when it was issued — is given a second chance
    /// once the content height moves.
    ///
    /// It is never chased: once the jump has run, a reader who scrolls away
    /// keeps their place and the pending retry is dropped with it. While the
    /// jump is still queued, a movement cannot be attributed to the reader,
    /// so it does not cancel the jump.
    private func settleTopJump(
        old: TranscriptScrollPin.Snapshot,
        new: TranscriptScrollPin.Snapshot,
        scroll: @escaping ScrollAction
    ) {
        guard topJumpPending else { return }
        let decision = TranscriptScrollPin.topJump(
            old: old, new: new, jumpInFlight: topJumpInFlight
        )
        switch decision {
        case .settled:
            topJumpPending = false
            topJumpInFlight = false
        case .cancelled where topJumpScheduled:
            // The opening jump has not run yet, so this movement can still
            // carry the outgoing transcript's geometry. Keep the jump owed;
            // the next tick, after the jump has run, decides for the new
            // content.
            break
        case .cancelled:
            topJumpPending = false
            topJumpInFlight = false
        case .retry:
            // The landing has been seen: the next tick is the reader's.
            topJumpInFlight = false
            guard topJumpsIssued < Self.maxTopJumps else {
                // The budget is spent: the record keeps the offset it
                // landed on, and the pending jump is dropped rather than
                // left armed for the rest of the record's life.
                topJumpPending = false
                return
            }
            issueTopJump(scroll: scroll)
        case .none:
            break
        }
    }

    /// Issues the jump to the content top, at most a couple of times per
    /// record: the first lands on the rows once they are there, the second
    /// covers the jump that came too early. Past that the jump is dropped.
    private func issueTopJump(scroll: @escaping ScrollAction) {
        guard topJumpsIssued < Self.maxTopJumps, !topJumpScheduled else { return }
        topJumpsIssued += 1
        topJumpScheduled = true
        let generation = topJumpGeneration
        DispatchQueue.main.async { @MainActor [self] in
            // A transcript change abandoned this jump: it must not clear the
            // new transcript's scheduled flag or scroll its pane.
            guard generation == topJumpGeneration else { return }
            topJumpScheduled = false
            guard topJumpPending else { return }
            // The jump is ours: the next tick is its landing, not the
            // reader's move.
            topJumpInFlight = true
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scroll(topAnchorID, .top)
            }
        }
    }

    /// Routes a scroll request to the composed list's scroll proxy.
    private static func scrollAction(for proxy: ScrollViewProxy) -> ScrollAction {
        { anchorID, anchor in
            proxy.scrollTo(anchorID, anchor: anchor)
        }
    }

    /// The jumps one record may be given: the opening jump, and the retry
    /// that covers a jump issued before the rows were laid out.
    private static let maxTopJumps = 2

    private func refreshVisibility() {
        let next = TranscriptScrollPin.visibility(
            pinned: pinnedToBottom, snapshot: snapshot, mode: mode
        )
        if showUpButton != next.up {
            showUpButton = next.up
        }
        if showDownButton != next.down {
            showDownButton = next.down
        }
    }
}

/// A pinned scroll view's jump buttons — the only per-scroll-tick UI.
/// Observes just the scroll model's two visibility flags, so the vast
/// majority of geometry ticks (plain drags, the re-anchor chase, pin
/// churn) render nothing at all. Bare column: placement/padding belongs
/// to the composing view.
struct ScrollJumpButtons: View {
    let scroll: PinnedScrollModel
    let proxy: ScrollViewProxy
    var glyphColor: Color = Theme.annotationPink

    var body: some View {
        VStack(spacing: 10) {
            ScrollJumpButton(
                systemImage: "chevron.up",
                visible: scroll.showUpButton,
                glyphColor: glyphColor
            ) {
                scroll.unpinAndScrollToTop(proxy)
            }
            ScrollJumpButton(
                systemImage: "chevron.down",
                visible: scroll.showDownButton,
                glyphColor: glyphColor
            ) {
                scroll.repinAndChase(proxy)
            }
        }
    }
}

/// One circular jump button, ghosted until hovered like the floating
/// dictionary/favorites openers, so the corner's controls read as one family.
/// Each holds its own hover flag: brightening the stacked pair together would
/// make the pointer crossing the gap between them flicker. The static button
/// style keeps a press from dimming it, as on those openers.
private struct ScrollJumpButton: View {
    let systemImage: String
    let visible: Bool
    let glyphColor: Color
    let action: () -> Void

    @State private var isHovering = false

    private var jumpLabel: String {
        systemImage == "chevron.up" ? "Jump to oldest" : "Jump to newest"
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(glyphColor)
                .frame(width: 34, height: 34)
                .background(
                    Circle()
                        .fill(Theme.jumpButtonBackground)
                        .overlay(Circle().stroke(Theme.jumpButtonStroke))
                        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                )
                .contentShape(Circle())
        }
        .buttonStyle(StaticButtonStyle())
        .opacity(visible ? (isHovering ? 1 : 0.4) : 0)
        .allowsHitTesting(visible)
        .animation(.easeOut(duration: 0.18), value: visible)
        .pointerStyle(visible ? .link : nil)
        // Ghosting does not remove a button from the accessibility tree or
        // Tab focus; a hidden control must not be announced or activatable.
        .disabled(!visible)
        .accessibilityHidden(!visible)
        .help(jumpLabel)
        .accessibilityLabel(jumpLabel)
        .onHover { hovering in isHovering = hovering }
        // A button that hides under the pointer must not come back bright
        // when it reappears elsewhere.
        .onChange(of: visible) { _, isVisible in
            if !isVisible {
                isHovering = false
            }
        }
    }
}
