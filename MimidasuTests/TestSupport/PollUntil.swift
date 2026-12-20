import Foundation

/// The bounded-poll loop `pollUntil` and TimerPump's condition pump
/// delegate to: checks `condition`, and while it does not hold, runs
/// `betweenPolls` (TimerPump's run-loop
/// pump) and awaits briefly so pending work makes progress first. Returns
/// `false` on timeout so callers assert explicitly and the failure names
/// the expectation, not the helper. The deadline is a monotonic clock, so
/// a wall-clock adjustment cannot stretch or shrink the budget. Main-actor
/// isolated so the between-polls hook (a `RunLoop.main` pump) stays on the
/// main thread, as the pre-consolidation TimerPump loop ran.
@MainActor
func pollCore(
    timeout: TimeInterval,
    betweenPolls: @Sendable () -> Void = {},
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + Duration.seconds(timeout)
    while await !condition() {
        guard ContinuousClock.now < deadline else { return false }
        betweenPolls()
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// Polls `condition` until it holds, bounded by `timeout`. Awaits between
/// polls so pending main-actor tasks (spawned teardown, callback hops, the
/// cooperative pool) make progress first — the wait ends as soon as the
/// awaited state is observable, never at a fixed delay.
///
/// The default budget is sized for a loaded machine (parallel suites
/// queue for the main actor); passes return on the first true check, so
/// the larger budget costs nothing on the happy path.
///
/// Returns `false` on timeout so callers assert explicitly and the failure
/// names the expectation, not the helper.
@MainActor
@discardableResult
func pollUntil(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    await pollCore(timeout: timeout) { await condition() }
}

/// Off-main-actor counterpart for suites that are not `@MainActor` (e.g. the
/// CrispASR engine suites): same bounded-poll semantics, but the condition
/// runs wherever the caller is isolated, so it may read lock-guarded state
/// that must not hop to the main actor. The default timeout is larger than
/// the main-actor gate's — off-main waits cover real dispatch-queue work,
/// not near-instant observation hops.
@discardableResult
func pollUntilOffMain(
    timeout: TimeInterval = 10,
    _ condition: () -> Bool
) async -> Bool {
    // Own loop, not `pollCore`: off-main conditions capture and mutate
    // test-local state (a drained final, stray events), which a
    // `@Sendable` core closure cannot do under strict concurrency.
    let deadline = ContinuousClock.now + Duration.seconds(timeout)
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
