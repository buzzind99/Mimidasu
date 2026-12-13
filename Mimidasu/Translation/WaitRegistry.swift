import Foundation

/// The one bounded-waiter registry behind every park-and-resume wait in the
/// translation lane: register a continuation under caller-supplied metadata,
/// optionally bound it with a timeout, and resume it at most once — by the
/// owner's matching-event filter, by the timeout, or by task cancellation.
///
/// The call site owns the immediate-answer checks (already-landed evidence,
/// already-stored engine, already-idle chain, already-cancelled task) and
/// only parks here when none of them answer, so no suspension exists between
/// the check and the registration: a cancellation already pending runs its
/// handler's main-actor hop only after `wait`'s synchronous registration.
/// Everything runs on the main actor, so removing the entry before resuming
/// is enough to make a late timeout or cancellation a no-op.
@MainActor
final class WaitRegistry<Outcome: Sendable, Meta: Sendable> {
    private struct Entry {
        let meta: Meta
        let continuation: CheckedContinuation<Outcome, Never>
        var timeoutTask: Task<Void, Never>?
    }

    private var entries: [Int: Entry] = [:]
    private var nextID = 0

    /// Waits currently parked. Read by `RetranslateAppleSessions` so a
    /// hand-over wait in flight is observable without reaching inside the
    /// registry.
    var parkedCount: Int {
        entries.count
    }

    /// Parks until the owner resumes this wait, the bound expires, or the
    /// calling task is cancelled — whichever lands first, exactly once. A
    /// nil `timeout` (with a nil `timedOutOutcome`) parks unbounded.
    func wait(
        timeout: Duration?, timedOutOutcome: Outcome?, cancelledOutcome: Outcome,
        meta: Meta
    ) async -> Outcome {
        precondition(
            (timeout == nil) == (timedOutOutcome == nil),
            "a timeout bound and its outcome must be provided together"
        )
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var entry = Entry(meta: meta, continuation: continuation, timeoutTask: nil)
                if let timeout, let timedOutOutcome {
                    entry.timeoutTask = Task { [weak self] in
                        guard let self else { return }
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        finish(id, with: timedOutOutcome)
                    }
                }
                entries[id] = entry
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(id, with: cancelledOutcome)
            }
        }
    }

    /// Resumes every parked wait whose metadata matches, with `outcome`.
    func resumeAll(matching predicate: (Meta) -> Bool, with outcome: Outcome) {
        let ids = entries.filter { entry in
            predicate(entry.value.meta)
        }.map(\.key)
        for id in ids {
            finish(id, with: outcome)
        }
    }

    /// Resumes one wait at most once; the entry is removed (and its timeout
    /// cancelled) before the continuation resumes.
    private func finish(_ id: Int, with outcome: Outcome) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.timeoutTask?.cancel()
        entry.continuation.resume(returning: outcome)
    }
}
