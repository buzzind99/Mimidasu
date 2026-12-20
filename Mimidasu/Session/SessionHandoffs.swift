import Synchronization

/// One-slot handoff for a value produced off-main and consumed once by the
/// main-actor poll tick: `stage` stores the latest value, `take` drains it
/// (leaving the slot empty), and `clear` drops whatever is staged.
/// `Mutex`-guarded — the slot only ever holds the one value, so the
/// critical sections stay sub-microsecond.
final class MutexSlot<Value: Sendable>: Sendable {
    private let slot = Mutex<Value?>(nil)

    func stage(_ value: Value) {
        slot.withLock { current in current = value }
    }

    func take() -> Value? {
        slot.withLock { current -> Value? in
            let latest = current
            current = nil
            return latest
        }
    }

    func clear() {
        slot.withLock { current in current = nil }
    }
}

/// Single-slot handoff for the sidebar AUDIO meter: `handleCaptureChunk`
/// stages the chunk's RMS from the capture IO queue; the main-actor poll
/// tick drains the latest value into `AudioLevelState`. `take()` leaves
/// the slot empty: with no new chunks (source lost), the poll tick simply
/// doesn't re-publish and the meter freezes at its last level until
/// `clear()`.
typealias MeterHandoff = MutexSlot<Float>

/// Sticky audio-presence latch fed by the same chunk RMS as `MeterHandoff`:
/// `heardAudio` latches once any chunk rises above
/// `AudioLevels.silenceFloorRMS` and only `clear()` resets it. The no-audio
/// watchdog reads it to tell a denied/muted capture (silent or no chunks)
/// from a live one. `consumeFirstAudible()` is the one-shot counterpart the
/// poll tick uses to surface `onAudioDetected` exactly once per staging
/// clear (capture start, resume, surface reset).
final class AudioPresenceHandoff: Sendable {
    private struct State {
        var heardAudio = false
        var notifiedAudible = false
    }

    private let slot = Mutex(State())

    func observe(_ rms: Float) {
        guard rms > AudioLevels.silenceFloorRMS else { return }
        slot.withLock { value in value.heardAudio = true }
    }

    /// Sticky: true once any observed chunk has carried signal above the floor.
    func hasHeardAudio() -> Bool {
        slot.withLock { value in value.heardAudio }
    }

    /// One-shot: true on the first call after an audible chunk, false
    /// thereafter (and until `clear()`).
    func consumeFirstAudible() -> Bool {
        slot.withLock { value -> Bool in
            guard value.heardAudio, !value.notifiedAudible else { return false }
            value.notifiedAudible = true
            return true
        }
    }

    func clear() {
        slot.withLock { value in value = State() }
    }
}
