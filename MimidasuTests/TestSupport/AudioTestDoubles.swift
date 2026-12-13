import Foundation
@testable import Mimidasu

/// Appends chunks/errors from a capture's callbacks. A reference box so the
/// escaping callbacks can append; a fresh instance per test keeps tests
/// isolated. Reads happen after the callback's handoff, so no lock is
/// needed — the same discipline the per-suite copies documented.
final class AudioDeliveryRecorder: @unchecked Sendable {
    private(set) var chunks: [AudioChunk] = []
    private(set) var errors: [CaptureError] = []

    func record(_ chunk: AudioChunk) {
        chunks.append(chunk)
    }

    func record(_ error: CaptureError) {
        errors.append(error)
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
