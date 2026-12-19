import Foundation

/// Streaming transcriber abstraction. The native engine wraps the CrispASR
/// C ABI; the mock keeps the whole pipeline testable without the runtime.
protocol ASREngine: AnyObject, Sendable {
    /// Prepare the recognizer (model load) before the stream opens.
    func prepare() throws(ASREngineError)
    /// (Re)arm per-stream state; the C session itself is opened in `prepare`.
    func openStream() throws(ASREngineError)
    /// Push one 16 kHz mono chunk into the stream.
    func push(_ samples: [Float])
    /// Poll for the next available result (partial or final); nil = need more audio.
    func poll() -> ASREvent?
    /// Finish the stream and drain remaining finals. Strictly ordered teardown:
    /// capture stops first, then finish → drain. The engine stays warm — the
    /// loaded model is reused by the next session.
    func finish() -> [ASREvent]
    /// Flush the open utterance as a final (decode + emit) without ending the
    /// stream — the pause path. Unlike `finish()`, the engine is not latched
    /// and the utterance closes out, so post-resume pushes start a fresh one.
    func flushUtterance() -> [ASREvent]
    /// Samples actually processed by the decoder (latency readback).
    var processedSamples: Int { get }
    /// Samples pushed into the stream but not necessarily processed yet.
    /// Polled on the main actor (60 ms tick) instead of hopping per chunk.
    var pushedSamples: Int { get }
    var isMock: Bool { get }
    /// Called on an arbitrary thread when the engine hits a recoverable
    /// runtime failure (throttled); the app surfaces it as a session warning.
    var onEngineError: ((String) -> Void)? { get set }
}

enum ASREngineError: LocalizedError, Equatable, Sendable {
    case runtimeNotFound(String)
    case modelNotFound(String)
    case createFailed(String)
    /// The engine was closed (its C session released or leaked); a closed
    /// native engine never reopens, so `prepare` on it always fails.
    case engineClosed
    /// Voice-activity analysis could not run (dispatcher unavailable, the
    /// VAD model missing, or the runtime reporting an error code).
    case vadUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .runtimeNotFound(detail):
            "ASR runtime could not be loaded: \(detail)"
        case let .modelNotFound(path):
            "ASR model not found at \(path)."
        case let .createFailed(detail):
            "Failed to create ASR recognizer: \(detail)"
        case .engineClosed:
            "ASR engine is closed and cannot be reopened."
        case let .vadUnavailable(detail):
            "Voice activity detection unavailable: \(detail)"
        }
    }

    /// One-line summary for the sidebar/Settings engine row. The captured
    /// detail (for `runtimeNotFound`, the `dlerror` text) stays in
    /// `errorDescription`, which backs the tooltip and the failure card.
    var shortDescription: String {
        switch self {
        case .runtimeNotFound:
            "ASR runtime unavailable"
        case .modelNotFound:
            "ASR model missing"
        case .createFailed:
            "ASR runtime failed to start"
        case .engineClosed:
            "ASR engine closed"
        case .vadUnavailable:
            "Voice activity detection unavailable"
        }
    }
}

/// One engine-construction attempt: the engine to run, if the factory built
/// one, and the real native-runtime failure behind a mock substitute or a
/// refused build. An absent model is not a failure: a mock-permitting build
/// substitutes the mock without one. A captured failure is carried even when
/// a mock keeps the session running so it reaches state, the log, and the UI
/// label instead of being swallowed by the fallback.
struct ASREngineBuild: Sendable {
    /// The engine this attempt produced: native, or the mock standing in for
    /// an absent model or a failed native load (debug builds and tests only).
    let engine: ASREngine?
    /// Why a native engine could not be built. Nil for a native engine and
    /// for the mock that stands in for an absent model — that is not a load
    /// failure. Non-nil when a native construction failed, whether the build
    /// substitutes a mock or refuses to build one.
    let failure: ASREngineError?

    init(engine: ASREngine? = nil, failure: ASREngineError? = nil) {
        self.engine = engine
        self.failure = failure
    }
}
