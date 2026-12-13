import SwiftUI

/// Pure tick→decision core for the transcript's manual bottom pin,
/// separated from the observable scroll state so the pin semantics stay
/// unit-testable without a scroll view. The rules:
///
/// - Only movement of the offset *away* from the bottom (the user dragging
///   up) can drop the pin, and only on ticks where the content and viewport
///   span held still, so a translation landing in the same tick as a drag
///   can't masquerade as either. Distance measured from freshly grown
///   content would read the growth itself and drop the pin exactly when it
///   must act, so growth ticks never feed the pin decision.
/// - While pinned, movement toward the bottom chases the bottom marker
///   until the content sits flush: a single scrollTo can land short while
///   List's estimated layout is still settling.
/// - Unpinned, movement into the bottom tolerance re-engages the pin.
enum TranscriptScrollPin {
    /// Distance from the viewport bottom within which the user counts as
    /// "at the bottom": dragging up past this unpins, scrolling down into
    /// it re-pins. Small by design — the re-anchor chase lands flush, so
    /// no slack is needed to absorb imprecise landings.
    static let pinTolerance: CGFloat = 8
    /// Distance under which a re-anchored landing counts as flush and the
    /// chase stops; also the span delta under which a tick counts as
    /// "still" for the pin decision.
    static let settleEpsilon: CGFloat = 2

    /// The scroll values that separate offset movement (the pin is
    /// re-evaluated) from stationary content or viewport growth (the pin
    /// re-anchors).
    struct Snapshot: Equatable {
        var offsetY: CGFloat
        var contentHeight: CGFloat
        var containerHeight: CGFloat
        var insetTop: CGFloat
        var insetBottom: CGFloat

        var distanceToBottom: CGFloat {
            contentHeight + insetBottom - (offsetY + containerHeight)
        }

        /// Distance from the viewport top to the content top; zero when
        /// scrolled flush to the oldest sentence.
        var distanceToTop: CGFloat {
            offsetY + insetTop
        }

        /// Everything that changes `distanceToBottom` except the offset:
        /// content height, content insets, viewport size. A tick where the
        /// span moved is growth or relayout, and its distance is not a
        /// trustworthy pin signal.
        var span: CGFloat {
            contentHeight + insetBottom - containerHeight
        }
    }

    /// What one geometry tick asks the scroll owner to do: whether to
    /// re-anchor to the bottom marker, and what the pin flag becomes.
    struct Tick: Equatable {
        var reanchors: Bool
        var pinnedAfter: Bool
    }

    /// Which transcript the pane holds: the live session's growing feed, or
    /// a finished archive record.
    enum Mode: Equatable {
        /// The live feed: the newest sentence sits at the bottom and the
        /// view follows it.
        case live
        /// A finished record: it opens at its oldest sentence, and the
        /// viewport stays where the reader leaves it.
        case archive
    }

    /// What a mode flip asks the scroll owner to do: whether the viewport
    /// jumps to the content top, and what the pin flag becomes.
    struct ModeChange: Equatable {
        var jumpsToTop: Bool
        var pinnedAfter: Bool
    }

    /// Maps a mode flip onto the scroll owner's two decisions. The live feed
    /// keeps following its tail; a finished record opens at its oldest
    /// sentence with the pin released, so nothing moves the viewport
    /// afterwards.
    static func modeChange(to mode: Mode) -> ModeChange {
        switch mode {
        case .live:
            ModeChange(jumpsToTop: false, pinnedAfter: true)
        case .archive:
            ModeChange(jumpsToTop: true, pinnedAfter: false)
        }
    }

    /// Whether a content change (a new entry, a landed translation) pulls
    /// the viewport to the bottom. The live feed follows its tail; a
    /// finished record is left where the reader put it.
    static func followsTail(in mode: Mode) -> Bool {
        mode == .live
    }

    /// Whether a row fades in on appearance. Only the live feed's newest row
    /// does: a finished record's rows already exist when the pane takes them,
    /// and a shorter record can promote a recycled row that never faded.
    static func rowFadesIn(in mode: Mode, isNewest: Bool) -> Bool {
        mode == .live && isNewest
    }

    /// Whether the down button re-engages the bottom pin. The live feed
    /// re-pins and chases its tail; a finished record has no tail to follow,
    /// so its down button is a one-shot jump to the newest sentence.
    static func downButtonRepins(in mode: Mode) -> Bool {
        mode == .live
    }

    /// What one geometry tick says about a record's pending top jump.
    enum TopJump: Equatable {
        /// The viewport sits flush with the content top: the jump landed.
        case settled
        /// The reader scrolled away from the top: their place wins over
        /// the pending jump.
        case cancelled
        /// The jump is still owed: its landing came up short, or the
        /// content grew under a reader who has not moved.
        case retry
        /// Nothing to do.
        case none
    }

    /// Maps one geometry tick onto the pending top jump's fate.
    ///
    /// The reader's own scroll outranks the jump: once the jump has run,
    /// their move is theirs and the pending retry is dropped — so a later
    /// content growth cannot pull them back to the top. A movement before
    /// the jump runs is ambiguous (it can still carry the outgoing
    /// transcript's geometry), so the caller keeps the jump owed for that
    /// tick.
    ///
    /// The one movement that is not the reader's is the content swap's
    /// own clamping: a shorter record pulls the offset up, and a swap is
    /// not a scroll. A shrinking content is what tells the two apart —
    /// growing content never pulls the offset up.
    ///
    /// Once the jump has fired, the next tick is its landing: flush with
    /// the content top settles it, short of it leaves the retry owed. An
    /// upward move in that same tick cannot be told apart from the
    /// landing, so the retry wins once.
    static func topJump(old: Snapshot, new: Snapshot, jumpInFlight: Bool) -> TopJump {
        if new.distanceToTop <= settleEpsilon {
            return .settled
        }
        let contentMoved = abs(new.contentHeight - old.contentHeight) > settleEpsilon
        let contentShrank = new.contentHeight < old.contentHeight - settleEpsilon
        let offsetDelta = new.offsetY - old.offsetY
        if offsetDelta > settleEpsilon {
            // The reader scrolled down: nothing else moves the offset that
            // way, and their place wins over the jump.
            return .cancelled
        }
        if jumpInFlight {
            // The jump's own landing, short of the top: the retry is owed.
            return .retry
        }
        if offsetDelta < -settleEpsilon, !contentShrank {
            // The reader scrolled up with the content holding its size (or
            // growing): their place wins over the jump.
            return .cancelled
        }
        if contentMoved {
            return .retry
        }
        return .none
    }

    /// Maps one geometry tick onto the pin rules; `pinned` is the flag
    /// before the tick.
    ///
    /// A finished record is the exception: it never follows its tail, so
    /// its pin stays released and nothing re-anchors its viewport — not
    /// when the reader scrolls, and not when the content grows under them.
    static func tick(old: Snapshot, new: Snapshot, pinned: Bool, mode: Mode) -> Tick {
        guard mode == .live else {
            return Tick(reanchors: false, pinnedAfter: false)
        }
        if new.offsetY > old.offsetY {
            // The offset moved toward the bottom: our own re-anchor
            // landing (which can come up short of flush), or the user
            // paging down.
            if pinned {
                // Chase the marker until the content sits flush.
                return Tick(
                    reanchors: new.distanceToBottom > settleEpsilon, pinnedAfter: pinned
                )
            }
            // The user scrolled down to the bottom: re-engage.
            if new.distanceToBottom <= pinTolerance {
                return Tick(reanchors: true, pinnedAfter: true)
            }
            return Tick(reanchors: false, pinnedAfter: pinned)
        }
        if new.offsetY < old.offsetY {
            // The offset moved away from the bottom: the user dragged up
            // (or an overscroll bounce settled back). Content growth never
            // moves the offset, but it inflates the distance, so only
            // trust that distance on ticks where the span held still. On a
            // mixed tick (a translation landing mid-drag, a bounce
            // settling under lazy relayout) the decision is deferred: the
            // chase re-anchors a bounce, and the next still tick
            // re-evaluates from the accumulated distance.
            guard abs(new.span - old.span) <= settleEpsilon else {
                return Tick(reanchors: false, pinnedAfter: pinned)
            }
            return Tick(
                reanchors: false,
                pinnedAfter: new.distanceToBottom <= pinTolerance
            )
        }
        // The offset didn't move but the content or viewport changed size
        // (row grew, entry appended, window or live row resized): keep the
        // bottom edge in view without dropping the pin. Distance here is
        // the growth itself, so it must never feed the pin decision.
        return Tick(reanchors: pinned, pinnedAfter: pinned)
    }

    /// Jump-button visibility off the same signals the pin consumes: the
    /// down button tracks the pin flag, the up button the distance from
    /// the content top. Before the first tick lands (`nil` snapshot) both
    /// hide.
    ///
    /// A finished record is the exception: its down button is a one-shot
    /// jump to the newest sentence rather than a re-pin, so it is offered
    /// only while there is something below the viewport.
    static func visibility(
        pinned: Bool, snapshot: Snapshot?, mode: Mode
    ) -> (up: Bool, down: Bool) {
        let up = snapshot.map { snap in snap.distanceToTop > pinTolerance } ?? false
        switch mode {
        case .live:
            return (up: up, down: !pinned)
        case .archive:
            let hasBelow = snapshot.map { snap in snap.distanceToBottom > pinTolerance } ?? false
            return (up: up, down: hasBelow)
        }
    }
}
