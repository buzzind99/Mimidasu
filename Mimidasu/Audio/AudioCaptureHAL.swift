import CoreAudio
import Foundation
import Synchronization

/// Owns the Core Audio objects behind `SystemAudioCapture` — the process tap,
/// the private aggregate device, the IO proc, and their property listeners —
/// plus the tap's live stream format. The IDs are claimed as a unit by exactly
/// one teardown path, so `stop()`, `deinit`, and the dead-device listener can
/// race freely without leaking or double-destroying. Split from
/// `SystemAudioCapture` to keep that class on the data path (and under the
/// lint gate).
final class AudioCaptureHAL: @unchecked Sendable {

    private struct HALHandles {
        var tapID: AudioObjectID?
        var aggregateID: AudioDeviceID?
        var ioProcID: AudioDeviceIOProcID?
        /// Aggregate-device listeners (device death, tap-list change), removed
        /// together with the aggregate.
        var aggregateListeners: [PropertyListener] = []
        var formatListener: PropertyListener?
    }

    /// One fatal aggregate listener: the selector to watch and the reason its
    /// firing reports.
    private struct FatalListener {
        let selector: AudioObjectPropertySelector
        let description: String
    }

    /// The live HAL handles; empty whenever no capture is up.
    private let live = Mutex(HALHandles())

    /// The tap's stream format. A `Mutex`, not a plain field: the IO block
    /// reads it on the capture's IO queue while the format-change listener
    /// rewrites it on the listener queue when the output device (and its
    /// rate) changes.
    private let tapFormat = Mutex<AudioStreamBasicDescription?>(nil)

    var currentTapFormat: AudioStreamBasicDescription? {
        tapFormat.withLock { value in value }
    }

    // MARK: - Ownership

    func trackTap(_ id: AudioObjectID) {
        live.withLock { current in current.tapID = id }
    }

    func trackAggregate(_ id: AudioDeviceID) {
        live.withLock { current in current.aggregateID = id }
    }

    func trackIOProc(_ id: AudioDeviceIOProcID) {
        live.withLock { current in current.ioProcID = id }
    }

    func storeTapFormat(_ asbd: AudioStreamBasicDescription) {
        tapFormat.withLock { value in value = asbd }
    }

    // MARK: - Listeners

    /// Registers the three property listeners: aggregate death, tap-list
    /// change (a revoked tap can leave a live aggregate quietly delivering
    /// silence), and tap-format change. `onDeviceDied` fires on `queue`.
    func registerListeners(
        aggregate: AudioDeviceID,
        tap: AudioObjectID,
        queue: DispatchQueue,
        onDeviceDied: @escaping @Sendable (NSError) -> Void
    ) {
        let fatal = [
            FatalListener(
                selector: kAudioDevicePropertyDeviceIsAlive,
                description: "system audio capture device died"
            ),
            FatalListener(
                selector: kAudioAggregateDevicePropertyTapList,
                description: "system audio capture tap list changed"
            )
        ]
        for listener in fatal {
            let registered = makeListener(
                for: aggregate, selector: listener.selector, queue: queue
            ) { onDeviceDied(Self.deviceDiedError(listener.description)) }
            live.withLock { current in current.aggregateListeners.append(registered) }
        }

        registerFormatListener(tap: tap, queue: queue)
    }

    private func makeListener(
        for object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        queue: DispatchQueue,
        onFire: @escaping @Sendable () -> Void
    ) -> PropertyListener {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in onFire() }
        let status = AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
        checkListenerStatus(status, selector: selector)
        return PropertyListener(address: address, block: block)
    }

    /// A failed listener registration silently disables recovery (dead-device,
    /// tap-list, format-change) with no other symptom — surface it in DEBUG.
    /// Deliberately not an `assertionFailure`: a flaky registration must not
    /// crash every debug run.
    private func checkListenerStatus(
        _ status: OSStatus, selector: AudioObjectPropertySelector
    ) {
        guard status != noErr else { return }
        #if DEBUG
            print("[capture] property listener '\(selector)' registration failed: \(status)")
        #endif
    }

    private func registerFormatListener(tap: AudioObjectID, queue: DispatchQueue) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let asbd = try? ProcessTapFactory.tapFormat(of: tap) else { return }
            tapFormat.withLock { value in value = asbd }
        }
        let status = AudioObjectAddPropertyListenerBlock(tap, &address, queue, block)
        checkListenerStatus(status, selector: kAudioTapPropertyFormat)
        live.withLock { current in
            current.formatListener = PropertyListener(address: address, block: block)
        }
    }

    static func deviceDiedError(_ description: String) -> NSError {
        NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(kAudioHardwareBadDeviceError),
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }

    // MARK: - Pause / resume

    /// The tracked aggregate + IOProc pair, or nil when no rig is up. A
    /// snapshot under the mutex: a racing teardown may claim the objects
    /// after the read, in which case the HAL call reports a bad object and
    /// the caller's failure path runs.
    private func trackedIO() -> (aggregate: AudioDeviceID, ioProc: AudioDeviceIOProcID)? {
        live.withLock { current in
            guard let aggregate = current.aggregateID, let ioProc = current.ioProcID
            else { return nil }
            return (aggregate, ioProc)
        }
    }

    /// Stops the tracked IOProc without releasing anything: the tap,
    /// aggregate, IOProc, listeners, and format stay live for a resume.
    /// `AudioDeviceStop` waits for in-flight IO blocks to drain, so it runs
    /// off the caller thread (mirrors `teardownDetached`); a no-op when no
    /// rig is up.
    func stopIO() async {
        guard let tracked = trackedIO() else { return }
        await Task.detached(priority: .userInitiated) {
            // Best-effort: the status is intentionally ignored (a racing
            // teardown can report a bad object; only `startIO()` classifies).
            _ = AudioDeviceStop(tracked.aggregate, tracked.ioProc)
        }.value
    }

    /// Restarts the IOProc stopped by `stopIO()`. Returns the raw HAL status
    /// (nil when no rig is up — a racing teardown); the caller classifies.
    func startIO() async -> OSStatus? {
        guard let tracked = trackedIO() else { return nil }
        return await Task.detached(priority: .userInitiated) {
            AudioDeviceStart(tracked.aggregate, tracked.ioProc)
        }.value
    }

    // MARK: - Teardown

    /// Synchronous teardown for callers already off their critical thread
    /// (the listener queue) and for `start()`'s failure arms.
    func teardownBlocking(on queue: DispatchQueue) {
        guard let claimed = claimLiveObjects() else { return }
        tapFormat.withLock { value in value = nil }
        removeListeners(claimed, queue: queue)
        Self.destroy(
            tap: claimed.tapID, aggregate: claimed.aggregateID, ioProc: claimed.ioProcID
        )
    }

    /// `stop()`'s and `deinit`'s path: claim synchronously, then destroy off
    /// the caller thread because `AudioDeviceStop` can block an IO period.
    /// Listener removal is immediate (cheap, and must match the registration
    /// queue); only the Sendable HAL object IDs cross into the detached task.
    func teardownDetached(on queue: DispatchQueue) {
        guard let claimed = claimLiveObjects() else { return }
        tapFormat.withLock { value in value = nil }
        removeListeners(claimed, queue: queue)
        let tap = claimed.tapID
        let aggregate = claimed.aggregateID
        let ioProc = claimed.ioProcID
        Task.detached(priority: .userInitiated) {
            Self.destroy(tap: tap, aggregate: aggregate, ioProc: ioProc)
        }
    }

    /// Atomically takes ownership of the live objects, emptying the stored
    /// slot so no second teardown path can double-destroy them. Nil when
    /// there is nothing left to tear down.
    private func claimLiveObjects() -> HALHandles? {
        live.withLock { current -> HALHandles? in
            guard current.tapID != nil || current.aggregateID != nil
                || current.ioProcID != nil
            else { return nil }
            let claimed = current
            current = HALHandles()
            return claimed
        }
    }

    private func removeListeners(_ claimed: HALHandles, queue: DispatchQueue) {
        if let device = claimed.aggregateID {
            for listener in claimed.aggregateListeners {
                Self.removeListener(listener, from: device, queue: queue)
            }
        }
        if let tap = claimed.tapID, let listener = claimed.formatListener {
            Self.removeListener(listener, from: tap, queue: queue)
        }
    }

    private static func removeListener(
        _ listener: PropertyListener, from object: AudioObjectID, queue: DispatchQueue
    ) {
        var address = listener.address
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, listener.block)
    }

    /// Static so teardown never needs `self`; `AudioDeviceStop` drains
    /// in-flight IO blocks before returning, so the caller may be any thread.
    /// Idempotent with respect to a paused (already stopped) IOProc: the HAL
    /// reports a status for a stopped proc and the destroy calls below still
    /// release everything.
    private static func destroy(
        tap: AudioObjectID?, aggregate: AudioDeviceID?, ioProc: AudioDeviceIOProcID?
    ) {
        if let device = aggregate {
            if let ioProc {
                AudioDeviceStop(device, ioProc)
                AudioDeviceDestroyIOProcID(device, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if let tap {
            ProcessTapFactory.destroyTap(tap)
        }
    }
}

/// A registered `AudioObjectPropertyListenerBlock` plus the address it was
/// registered under — both needed for the matching removal call. `@unchecked`
/// Sendable: it never actually crosses isolation unsafely (it only lives
/// inside `AudioCaptureHAL`'s mutex and is handed straight back to the HAL
/// removal call on the queue it was registered with), but the block typedef
/// isn't imported as `Sendable`.
private struct PropertyListener: @unchecked Sendable {
    let address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock
}
