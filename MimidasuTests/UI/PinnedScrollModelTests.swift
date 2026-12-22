import AppKit
import CoreGraphics
import Foundation
@testable import Mimidasu
import SwiftUI
import Testing

/// A 1000pt-tall content in a 400pt viewport: flush-bottom offset is
/// 600, flush-top is 0.
private func scrollSnapshot(
    offsetY: CGFloat = 0,
    contentHeight: CGFloat = 1000,
    containerHeight: CGFloat = 400,
    insetTop: CGFloat = 0,
    insetBottom: CGFloat = 0
) -> TranscriptScrollPin.Snapshot {
    TranscriptScrollPin.Snapshot(
        offsetY: offsetY,
        contentHeight: contentHeight,
        containerHeight: containerHeight,
        insetTop: insetTop,
        insetBottom: insetBottom
    )
}

/// Records the scroll requests a `PinnedScrollModel` issues, in delivery
/// order, standing in for the composed list's `ScrollViewReader` proxy.
@MainActor
private final class ScrollRequestRecorder {
    struct Request: Equatable {
        var anchorID: String
        var anchor: UnitPoint
    }

    private(set) var requests: [Request] = []

    var action: PinnedScrollModel.ScrollAction {
        { anchorID, anchor in
            self.requests.append(Request(anchorID: anchorID, anchor: anchor))
        }
    }

    var anchors: [String] {
        requests.map(\.anchorID)
    }
}

/// Lets every block the model enqueued on the main queue run.
@MainActor
private func drainScheduledScrolls() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async {
            continuation.resume()
        }
    }
}

/// Pins the scroll model's transcript transitions: a live replacement
/// re-pins a feed the reader had released and anchors its rebuilt list,
/// archive records still open at their oldest sentence unpinned, and work
/// queued for the previous transcript never reaches the next one.
@MainActor
@Suite("Pinned scroll model", Tier2Trait())
struct PinnedScrollModelTests {

    private func makeModel() -> PinnedScrollModel {
        PinnedScrollModel(topAnchorID: "top", bottomAnchorID: "bottom")
    }

    // MARK: - Live replacement

    @Test("a live replacement re-pins a feed unpinned by a drag and anchors its tail")
    func liveReplacementRepinsAFeedUnpinnedByADrag() async {
        let model = makeModel()
        let recorder = ScrollRequestRecorder()

        // The reader drags up: the offset moves away from the bottom while
        // the span holds still, which releases the pin.
        model.handle(
            old: scrollSnapshot(offsetY: 600),
            new: scrollSnapshot(offsetY: 550),
            scroll: recorder.action
        )
        #expect(!model.pinnedToBottom)
        #expect(model.showUpButton)
        #expect(model.showDownButton)
        #expect(recorder.requests.isEmpty)

        model.applyLiveReplacement(scroll: recorder.action)

        #expect(model.pinnedToBottom, "the new live feed follows its tail again")
        #expect(!model.showUpButton, "the previous transcript's geometry is forgotten")
        #expect(!model.showDownButton)

        await drainScheduledScrolls()
        #expect(recorder.requests == [.init(anchorID: "bottom", anchor: .bottom)])
    }

    @Test("the replaced live feed keeps following its tail as it grows")
    func replacedLiveFeedKeepsFollowingItsTail() async {
        let model = makeModel()
        let recorder = ScrollRequestRecorder()
        model.handle(
            old: scrollSnapshot(offsetY: 600),
            new: scrollSnapshot(offsetY: 550),
            scroll: recorder.action
        )
        model.applyLiveReplacement(scroll: recorder.action)
        await drainScheduledScrolls()
        #expect(recorder.anchors == ["bottom"])

        // The rebuilt list grows under a stationary offset.
        model.handle(
            old: scrollSnapshot(offsetY: 0, contentHeight: 1000),
            new: scrollSnapshot(offsetY: 0, contentHeight: 1100),
            scroll: recorder.action
        )
        await drainScheduledScrolls()

        #expect(model.pinnedToBottom)
        #expect(recorder.anchors == ["bottom", "bottom"])
    }

    @Test("a live replacement discards a tail anchor queued for the previous live transcript")
    func liveReplacementDiscardsAStaleLiveAnchor() async {
        let model = makeModel()
        let previous = ScrollRequestRecorder()
        let current = ScrollRequestRecorder()

        model.reAnchor(scroll: previous.action)
        #expect(previous.requests.isEmpty, "the anchor runs on the next runloop tick")

        model.applyLiveReplacement(scroll: current.action)
        await drainScheduledScrolls()

        #expect(previous.requests.isEmpty, "the previous transcript's queued anchor never runs")
        #expect(current.anchors == ["bottom"], "the new live feed gets its own anchor")
    }

    // MARK: - Archive records

    @Test("opening an archive record still jumps to its oldest sentence and keeps the pin released")
    func archiveOpeningStillJumpsToTheOldestSentenceUnpinned() async {
        let model = makeModel()
        let recorder = ScrollRequestRecorder()

        model.applyRecord(7, scroll: recorder.action)

        #expect(!model.pinnedToBottom)
        #expect(model.topJumpPending)
        #expect(!model.showUpButton)
        #expect(!model.showDownButton)
        #expect(recorder.requests.isEmpty, "the opening jump is scheduled, not immediate")

        await drainScheduledScrolls()
        #expect(recorder.requests == [.init(anchorID: "top", anchor: .top)])
        #expect(model.topJumpPending, "the jump has not settled at the top yet")
        #expect(!model.pinnedToBottom)

        model.handle(
            old: scrollSnapshot(offsetY: 300),
            new: scrollSnapshot(offsetY: 0),
            scroll: recorder.action
        )
        #expect(!model.topJumpPending, "the landing at the content top settles the jump")
        #expect(!model.pinnedToBottom)
        await drainScheduledScrolls()
        #expect(recorder.anchors == ["top"], "an archive record never chases its bottom")

        model.handle(
            old: scrollSnapshot(offsetY: 0),
            new: scrollSnapshot(offsetY: 0, contentHeight: 1100),
            scroll: recorder.action
        )
        await drainScheduledScrolls()
        #expect(!model.pinnedToBottom)
        #expect(recorder.anchors == ["top"], "content growth never moves an archive record")
    }

    @Test("a live replacement abandons a queued archive opening jump")
    func liveReplacementAbandonsAQueuedArchiveJump() async {
        let model = makeModel()
        let recorder = ScrollRequestRecorder()

        model.applyRecord(42, scroll: recorder.action)
        #expect(!model.pinnedToBottom)
        #expect(model.topJumpPending)

        // The record's rows have not appeared yet: its jump is still queued
        // when the new live session replaces the pane.
        model.applyLiveReplacement(scroll: recorder.action)

        #expect(model.pinnedToBottom)
        #expect(!model.topJumpPending, "the archive's opening jump is abandoned")

        await drainScheduledScrolls()
        #expect(
            recorder.requests == [.init(anchorID: "bottom", anchor: .bottom)],
            "the queued archive jump never reaches the new live feed"
        )
    }

    @Test("a live replacement drops an archive jump that already landed short")
    func liveReplacementDropsAnInFlightArchiveJump() async {
        let model = makeModel()
        let recorder = ScrollRequestRecorder()

        model.applyRecord(42, scroll: recorder.action)
        await drainScheduledScrolls()
        #expect(recorder.requests == [.init(anchorID: "top", anchor: .top)])
        #expect(model.topJumpPending, "the jump ran but has not settled at the top yet")

        model.applyLiveReplacement(scroll: recorder.action)
        #expect(model.pinnedToBottom)
        #expect(!model.topJumpPending)

        // An offset short of the top under growing content is what would make
        // an in-flight archive jump retry; the live feed only chases its tail.
        model.handle(
            old: scrollSnapshot(offsetY: 40, contentHeight: 1000),
            new: scrollSnapshot(offsetY: 40, contentHeight: 1200),
            scroll: recorder.action
        )
        await drainScheduledScrolls()

        #expect(model.pinnedToBottom)
        #expect(
            recorder.anchors == ["top", "bottom"],
            "after the archive's opening jump only the live feed's bottom marker is requested"
        )
    }

    // MARK: - Mounted view wiring

    /// An idle model whose live feed has already been replaced once: the
    /// previous session's row was cleared, the fresh session has a row, and
    /// the pane holds no open record.
    private func makeReplacedLiveModel() -> AppModel {
        let model = makeIdleModel(suite: "test.PinnedScrollModelTests.\(UUID().uuidString)")
        model.pane.append(makeSentence(index: 0, text: "前のセッションです。"))
        model.pane.beginLiveSession()
        model.pane.append(makeSentence(index: 1, text: "新しいセッションです。"))
        return model
    }

    /// A scroll model released the way a reader drags the live feed up.
    private func makeUnpinnedScrollModel() -> PinnedScrollModel {
        let scroll = PinnedScrollModel(
            topAnchorID: TranscriptView.topAnchorID,
            bottomAnchorID: TranscriptView.bottomAnchorID
        )
        scroll.handle(
            old: scrollSnapshot(offsetY: 600),
            new: scrollSnapshot(offsetY: 550),
            scroll: { _, _ in }
        )
        return scroll
    }

    /// Hosts the transcript offscreen at the pane's size and lays it out, so
    /// the mounted list receives its first appearance.
    private func hostTranscript(
        model: AppModel, scroll: PinnedScrollModel, appliedRevision: Int = 0
    ) -> NSHostingView<TranscriptView> {
        let host = NSHostingView(rootView: TranscriptView(
            model: model,
            onFavoriteRemovalRequest: { _ in },
            scroll: scroll,
            appliedLiveFeedRevision: appliedRevision
        ))
        host.frame = NSRect(x: 0, y: 0, width: 980, height: 720)
        host.layoutSubtreeIfNeeded()
        return host
    }

    @MainActor
    @Test("a mounted transcript view re-pins a replaced live feed on appear")
    func mountedTranscriptViewReconcilesMissedLiveReplacementOnAppear() async {
        let model = makeReplacedLiveModel()
        #expect(model.pane.liveFeedRevision == 1)
        #expect(model.pane.openSessionID == nil)
        let scroll = makeUnpinnedScrollModel()
        #expect(!scroll.pinnedToBottom, "the reader released the previous feed's pin")
        #expect(scroll.showDownButton)

        let host = hostTranscript(model: model, scroll: scroll)
        defer { host.removeFromSuperview() }

        #expect(
            await pollUntil(timeout: 5) { scroll.pinnedToBottom },
            "the rebuilt list's appear consumes the replacement it missed"
        )
        #expect(!scroll.showDownButton)
        #expect(!scroll.showUpButton)

        // The rebuilt live feed keeps following its tail as it grows.
        scroll.handle(
            old: scrollSnapshot(offsetY: 0, contentHeight: 1000),
            new: scrollSnapshot(offsetY: 0, contentHeight: 1100),
            scroll: { _, _ in }
        )
        #expect(scroll.pinnedToBottom)
        await drainScheduledScrolls()
        #expect(scroll.pinnedToBottom, "the queued re-anchor leaves the pin engaged")
    }

    @MainActor
    @Test("a mounted view that already consumed the replacement leaves the released pin alone")
    func mountedTranscriptViewLeavesPinReleasedWhenReplacementWasConsumed() async {
        let model = makeReplacedLiveModel()
        let scroll = makeUnpinnedScrollModel()
        let host = hostTranscript(
            model: model, scroll: scroll, appliedRevision: model.pane.liveFeedRevision
        )
        defer { host.removeFromSuperview() }

        // Give the mounted list's first geometry and queued main-queue work
        // the same opportunity to move the pin that the replacement path gets.
        for _ in 0 ..< 20 {
            await drainScheduledScrolls()
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(!scroll.pinnedToBottom, "only an unapplied revision re-pins the live feed")
    }
}
