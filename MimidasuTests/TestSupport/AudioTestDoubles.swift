import Foundation
@testable import Mimidasu
import Synchronization

/// Appends chunks/errors from a capture's callbacks. A reference box so the
/// escaping callbacks can append; a fresh instance per test keeps tests
/// isolated. Lock-guarded like the other sinks because production
/// `onChunk` fires on the capture queue.
final class AudioDeliveryRecorder: @unchecked Sendable {
    private struct State {
        var chunks: [AudioChunk] = []
        var errors: [CaptureError] = []
    }

    private let state = Mutex(State())

    var chunks: [AudioChunk] {
        state.withLock { current in current.chunks }
    }

    var errors: [CaptureError] {
        state.withLock { current in current.errors }
    }

    func record(_ chunk: AudioChunk) {
        state.withLock { current in current.chunks.append(chunk) }
    }

    func record(_ error: CaptureError) {
        state.withLock { current in current.errors.append(error) }
    }
}

/// A capture wired to `recorder`, marked running when asked — the fixture
/// every `SystemAudioCapture` suite built identically.
func makeSystemAudioCapture(
    running: Bool, recorder: AudioDeliveryRecorder
) -> SystemAudioCapture {
    let capture = SystemAudioCapture()
    capture.onChunk = { chunk in recorder.record(chunk) }
    capture.onIOError = { error in recorder.record(error) }
    if running {
        capture.setRunningForTesting(true)
    }
    return capture
}
