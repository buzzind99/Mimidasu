import Foundation
import Synchronization

/// A one-shot async gate: `wait()` parks until `open()` releases every
/// waiter, and later calls pass straight through until `close()` re-arms it.
/// The entered count is the deterministic "the call reached this point"
/// observable for poll-based assertions.
final class AsyncGate: @unchecked Sendable {
    private struct State {
        var open = false
        var entered = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var enteredCount: Int {
        state.withLock { current in current.entered }
    }

    var isEntered: Bool {
        enteredCount > 0
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { current -> CheckedContinuation<Void, Never>? in
                current.entered += 1
                guard !current.open else { return continuation }
                current.waiters.append(continuation)
                return nil
            }
            immediate?.resume()
        }
    }

    func open() {
        let parked = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            current.open = true
            let waiters = current.waiters
            current.waiters.removeAll()
            return waiters
        }
        for waiter in parked {
            waiter.resume()
        }
    }

    /// Re-arms the gate so the next `wait()` parks again and the entered
    /// observables read fresh. Parked waiters are unaffected: between a
    /// drain and the next call there are none.
    func close() {
        state.withLock { current in
            current.open = false
            current.entered = 0
        }
    }
}

/// A counting-permit async gate: `acquire()` parks until a matching
/// `release()`, so a run can be held mid-call without sleeps. A release with
/// no parked call pre-authorizes the next one. Unlike `AsyncGate`'s one-shot
/// broadcast, permits are consumed one per acquire — held calls resume in
/// FIFO order as permits arrive.
final class CountingGate: @unchecked Sendable {
    private struct State {
        var permits = 0
        var entered = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    /// Acquire calls that have entered, parked or not — the parked-flight
    /// observable for poll-based assertions.
    var enteredCount: Int {
        state.withLock { current in current.entered }
    }

    func release() {
        let waiter = state.withLock { current -> CheckedContinuation<Void, Never>? in
            guard !current.waiters.isEmpty else {
                current.permits += 1
                return nil
            }
            return current.waiters.removeFirst()
        }
        waiter?.resume()
    }

    /// Permits released but not yet consumed. Staging observable: zero
    /// means the next flight will park until the test releases it.
    var bankedPermits: Int {
        state.withLock { current in current.permits }
    }

    /// Staging seam: forget banked permits so the next flights park on
    /// the gate until the test releases them, instead of completing at
    /// once on a permit an earlier phase's releases banked.
    func discardBankedPermits() {
        state.withLock { current in current.permits = 0 }
    }

    func acquire() async {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { current -> CheckedContinuation<Void, Never>? in
                current.entered += 1
                guard current.permits == 0 else {
                    current.permits -= 1
                    return continuation
                }
                current.waiters.append(continuation)
                return nil
            }
            immediate?.resume()
        }
    }
}

/// The counting gate under its former name, kept for suites still spelling
/// it that way.
typealias PermitGate = CountingGate

/// A one-shot synchronous park for scripted doubles behind synchronous
/// protocol methods (an engine's flush/finish): `park()` marks the call
/// entered and blocks until `open()`. Calls after the open pass straight
/// through, so a regression that calls twice cannot hang the suite; the wait
/// is bounded so one that never opens sets `timedOut` instead of wedging.
/// The parking test asserts that flag after the call returns: parks run on
/// detached tasks, where a recorded issue would not attribute to the test.
final class SyncPark: @unchecked Sendable {
    private let condition = NSCondition()
    private var enteredValue = false
    private var openValue = false
    private var timedOutValue = false
    private var calls = 0

    var isEntered: Bool {
        condition.withLock { enteredValue }
    }

    /// Whether any park hit its deadline without an open. Read by the
    /// parking test after the parked call returns.
    var timedOut: Bool {
        condition.withLock { timedOutValue }
    }

    var callCount: Int {
        condition.withLock { calls }
    }

    func park() {
        condition.lock()
        defer { condition.unlock() }
        calls += 1
        enteredValue = true
        condition.broadcast()
        let deadline = Date().addingTimeInterval(10)
        while !openValue {
            guard condition.wait(until: deadline) else {
                timedOutValue = true
                break
            }
        }
    }

    func open() {
        condition.lock()
        openValue = true
        condition.broadcast()
        condition.unlock()
    }
}
