import Foundation
@testable import Mimidasu

/// A lookup resolver that parks every call until the test lands an answer,
/// so dispatch order, staleness, and feedback routing stay deterministic:
/// the suite decides which tap resolves first, never the scheduler.
actor GatedTapLookupResolver: TapLookupResolving {
    private struct Pending {
        let request: TapLookupRequest
        let continuation: CheckedContinuation<LookupAnswer?, Never>
    }

    private var pending: [Pending] = []
    private var isCancelled = false

    var pendingCount: Int {
        pending.count
    }

    func resolve(
        _ request: TapLookupRequest, favorites: FavoriteIdentity
    ) async -> LookupAnswer? {
        guard !isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            pending.append(Pending(request: request, continuation: continuation))
        }
    }

    /// Lands `answer` on the parked request that tapped `surface`. A surface
    /// with no parked call is ignored; the bounded wait, not this method, is
    /// what catches a tap that never reached the resolver.
    func land(_ answer: LookupAnswer?, surface: String) {
        guard let index = pending.firstIndex(where: { entry in
            entry.request.surface == surface
        }) else { return }
        pending.remove(at: index).continuation.resume(returning: answer)
    }

    /// Releases every parked call as a drop (nil), and any later call too —
    /// the failure path's cleanup, so a timed-out wait cannot leak a checked
    /// continuation or leave a tap task parked.
    func cancelAll() {
        let parked = pending
        pending.removeAll()
        isCancelled = true
        for entry in parked {
            entry.continuation.resume(returning: nil)
        }
    }
}

/// Records every feedback call, so a test can prove a stale or cleared
/// landing posts neither a warning nor a fault.
@MainActor
final class TapLookupFeedbackSpy: TapLookupFeedbackSink {
    private(set) var warnings: [String] = []
    private(set) var faults: [DictionaryError] = []

    func tapLookupDidWarnNoHit(surface: String) {
        warnings.append(surface)
    }

    func tapLookupDidFail(_ fault: DictionaryError) {
        faults.append(fault)
    }
}
