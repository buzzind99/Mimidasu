import Foundation
@testable import Mimidasu

/// Thread-safe sink for `onEngineError` (called from the engine's job
/// queues, not the test thread).
final class ErrorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func record(_ message: String) {
        lock.withLock { messages.append(message) }
    }

    var all: [String] {
        lock.withLock { messages }
    }
}

/// Scripted `CrispASRLibraryAPI` double. Ordered replies repeat their
/// last element; optional gates pin async interleavings (a VAD result
/// held inside the fake while a decode closes its generation). Knobs
/// script the session handshake (`openSessionResult`, `detectBackendResult`)
/// and a missing dispatcher ABI (`.unavailable`).
final class FakeCrispASRLibrary: CrispASRLibraryAPI, @unchecked Sendable {
    enum VADReply {
        case spans([(start: Float, end: Float)])
        case speechless
        case failure(Int32)
        /// A failure code returned together with an allocated span buffer
        /// (the buffer is the caller's to free even on the error path).
        case failureWithSpans(Int32)
        /// A positive count with no span buffer behind it.
        case spansWithoutData(Int32)
        /// The dispatcher ABI is unavailable — `vadSlices` returns nil.
        case unavailable
    }

    struct TranscribeCall {
        let pcmCount: Int
        let pcm: [Float]
        let languageCode: String
    }

    private let lock = NSLock()

    var vadModelPathValue: String? = "/tmp/fake-firered-vad.gguf"
    var vadReplies: [VADReply] = [.speechless]
    var transcribeReplies: [String?] = [""]
    /// Ordered `transcribeSegments` replies; the last repeats. An empty
    /// array falls back to mapping `transcribeReplies` strings to a single
    /// zero-timed segment (nil string → nil result), so suites scripting
    /// only `transcribeText` keep working unchanged.
    var transcribeSegmentReplies: [[DecodedSegment]?] = []
    var recordTranscribePcm = true
    /// Return value for `openSession` — nil fails the engine's `prepare`.
    var openSessionResult: OpaquePointer? = OpaquePointer(bitPattern: 0x1A55_1E55)
    /// Non-nil → the value `detectBackend` reports; nil → the engine's
    /// fallback backend is exercised (the protocol default).
    var detectBackendResult: String?
    /// Set → `vadSlices` marks the call entered and blocks until released.
    /// Lock-backed: the fake reads it on the job thread while tests clear
    /// it (`= nil`) from the test task.
    var vadHoldSemaphore: DispatchSemaphore? {
        get { lock.withLock { vadHoldSemaphoreValue } }
        set { lock.withLock { vadHoldSemaphoreValue = newValue } }
    }

    private var vadHoldSemaphoreValue: DispatchSemaphore?

    /// Set → `transcribeText` marks the call entered and blocks until
    /// released. Lock-backed for the same reason.
    var transcribeHoldSemaphore: DispatchSemaphore? {
        get { lock.withLock { transcribeHoldSemaphoreValue } }
        set { lock.withLock { transcribeHoldSemaphoreValue = newValue } }
    }

    private var transcribeHoldSemaphoreValue: DispatchSemaphore?

    private(set) var vadCalls: [[Float]] = []
    private(set) var vadEntered = false
    private(set) var transcribeCalls: [TranscribeCall] = []
    private(set) var transcribeEntered = false
    private(set) var transcribeSegmentCalls: [TranscribeCall] = []
    private(set) var vadFreeCount = 0
    private(set) var gpuBackends: [String] = []
    private(set) var openSessionCount = 0
    private(set) var openSessionBackends: [String] = []
    private(set) var closeSessionCount = 0
    /// Scripts whether the segment-timing surface is bound. Span decodes
    /// refuse to run when this is false, like a runtime lacking the
    /// timing symbols.
    var hasSegmentTimings = true
    /// Set when `closeSession` ran while a `transcribeText` /
    /// `transcribeSegments` call was still inside the fake — the
    /// use-after-free shape the teardown drain must never produce (a plain
    /// call count cannot distinguish it).
    private(set) var freedUnderTranscribe = false
    /// Transcribe calls currently inside the fake, across both paths. A
    /// counter, not a flag: one path finishing must not clear the marker
    /// of a concurrent call on the other path.
    private var transcribeInsideCount = 0
    /// Shared reply ordinal across `transcribeText` and the
    /// `transcribeSegments` fallback: a suite scripting only
    /// `transcribeReplies` and mixing both paths consumes the script in
    /// call order instead of restarting it per path.
    private var transcribeOrdinal = 0

    var vadModelPath: String? {
        vadModelPathValue
    }

    func setGpuBackend(_ name: String) {
        lock.withLock { gpuBackends.append(name) }
    }

    func openSession(modelPath: String, backend: String) -> OpaquePointer? {
        lock.withLock {
            openSessionCount += 1
            openSessionBackends.append(backend)
        }
        return openSessionResult
    }

    func closeSession(_ session: OpaquePointer?) {
        lock.withLock {
            closeSessionCount += 1
            if transcribeInsideCount > 0 {
                freedUnderTranscribe = true
            }
        }
    }

    func transcribeText(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> String? {
        let pcmCopy = pcm.withUnsafeBufferPointer { buffer in Array(buffer) }
        lock.withLock { transcribeInsideCount += 1 }
        defer { lock.withLock { transcribeInsideCount -= 1 } }
        if let hold = transcribeHoldSemaphore {
            lock.withLock { transcribeEntered = true }
            hold.wait()
        }
        // The reply ordinal is taken inside the same lock scope that
        // appends the call, so concurrent calls index the script in
        // append order rather than racing a post-lock count read.
        let ordinal: Int = lock.withLock {
            transcribeCalls.append(TranscribeCall(
                pcmCount: pcmCopy.count,
                pcm: recordTranscribePcm ? pcmCopy : [],
                languageCode: languageCode
            ))
            let taken = transcribeOrdinal
            transcribeOrdinal += 1
            return taken
        }
        let index = min(ordinal, transcribeReplies.count - 1)
        return transcribeReplies[index]
    }

    func transcribeSegments(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> [DecodedSegment]? {
        let pcmCopy = pcm.withUnsafeBufferPointer { buffer in Array(buffer) }
        // The shared inside counter is what `closeSession` watches, so a
        // free under a segment decode trips `freedUnderTranscribe` exactly
        // like a free under `transcribeText` does.
        lock.withLock { transcribeInsideCount += 1 }
        defer { lock.withLock { transcribeInsideCount -= 1 } }
        if let hold = transcribeHoldSemaphore {
            lock.withLock { transcribeEntered = true }
            hold.wait()
        }
        // The segment ordinal is taken inside the append's lock scope and
        // indexes `transcribeSegmentReplies`. The shared ordinal (which
        // indexes the `transcribeReplies` fallback in call order across
        // both paths) is consumed only in that fallback branch below, so a
        // segment-replies call does not advance the text script.
        let segmentOrdinal: Int = lock.withLock {
            transcribeSegmentCalls.append(TranscribeCall(
                pcmCount: pcmCopy.count,
                pcm: recordTranscribePcm ? pcmCopy : [],
                languageCode: languageCode
            ))
            return transcribeSegmentCalls.count - 1
        }
        if !transcribeSegmentReplies.isEmpty {
            let index = min(segmentOrdinal, transcribeSegmentReplies.count - 1)
            return transcribeSegmentReplies[index]
        }
        let sharedOrdinal: Int = lock.withLock {
            let taken = transcribeOrdinal
            transcribeOrdinal += 1
            return taken
        }
        let index = min(sharedOrdinal, transcribeReplies.count - 1)
        guard let text = transcribeReplies[index] else { return nil }
        return [DecodedSegment(text: text, t0cs: 0, t1cs: 0)]
    }

    func vadSlices(
        modelPath: String,
        pcm: borrowing Span<Float>,
        parameters: CrispASRVADParameters
    ) -> (count: Int32, spans: UnsafeMutablePointer<Float>?)? {
        let ordinal: Int = lock.withLock {
            vadCalls.append(pcm.withUnsafeBufferPointer { buffer in Array(buffer) })
            return vadCalls.count - 1
        }
        if let hold = vadHoldSemaphore {
            lock.withLock { vadEntered = true }
            hold.wait()
        }
        let reply = vadReplies[min(ordinal, vadReplies.count - 1)]
        switch reply {
        case .unavailable:
            return nil
        case let .failure(code):
            return (code, nil)
        case let .failureWithSpans(code):
            let spans = UnsafeMutablePointer<Float>.allocate(capacity: 2)
            spans[0] = 0
            spans[1] = 1
            return (code, spans)
        case let .spansWithoutData(count):
            return (count, nil)
        case .speechless:
            return (0, nil)
        case let .spans(pairs):
            let spans = UnsafeMutablePointer<Float>.allocate(capacity: pairs.count * 2)
            for (index, pair) in pairs.enumerated() {
                spans[2 * index] = pair.start
                spans[2 * index + 1] = pair.end
            }
            return (Int32(pairs.count), spans)
        }
    }

    func vadFree(_ spans: UnsafeMutablePointer<Float>?) {
        spans?.deallocate()
        lock.withLock { vadFreeCount += 1 }
    }

    func detectBackend(modelPath: String) -> String? {
        detectBackendResult
    }
}
