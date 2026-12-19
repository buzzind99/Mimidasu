@testable import Mimidasu
import Testing

/// Pins all five `ASREngineError` descriptions (surfaced verbatim to the
/// user via the session failure card) and the short form that labels the
/// sidebar/Settings engine row.
@Suite("ASREngineError", Tier2Trait())
struct ASREngineErrorTests {

    struct Row: Sendable {
        let summary: String
        let error: ASREngineError
        let expected: String
    }

    @Test("descriptions pin the user-facing copy", arguments: [
        Row(
            summary: "runtimeNotFound names the runtime and keeps the captured detail",
            error: .runtimeNotFound("dlopen(libcrispasr.dylib): built for a newer macOS"),
            expected: "ASR runtime could not be loaded: "
                + "dlopen(libcrispasr.dylib): built for a newer macOS"
        ),
        Row(
            summary: "modelNotFound includes the path",
            error: .modelNotFound("/tmp/nope.gguf"),
            expected: "ASR model not found at /tmp/nope.gguf."
        ),
        Row(
            summary: "createFailed includes the detail",
            error: .createFailed("crispasr_session_open_explicit failed (backend parakeet)"),
            expected: "Failed to create ASR recognizer: crispasr_session_open_explicit failed (backend parakeet)"
        ),
        Row(
            summary: "engineClosed names the closed latch",
            error: .engineClosed,
            expected: "ASR engine is closed and cannot be reopened."
        ),
        Row(
            summary: "vadUnavailable includes the detail",
            error: .vadUnavailable("VAD model could not be loaded (-3)"),
            expected: "Voice activity detection unavailable: VAD model could not be loaded (-3)"
        )
    ])
    func descriptions(row: Row) {
        #expect(row.error.errorDescription == row.expected, "\(row.summary)")
    }

    @Test("short descriptions label the engine row without the captured detail", arguments: [
        Row(
            summary: "runtimeNotFound reads as an unavailable runtime",
            error: .runtimeNotFound("dlopen(libcrispasr.dylib): built for a newer macOS"),
            expected: "ASR runtime unavailable"
        ),
        Row(
            summary: "modelNotFound reads as a missing model",
            error: .modelNotFound("/tmp/nope.gguf"),
            expected: "ASR model missing"
        ),
        Row(
            summary: "createFailed reads as a failed start",
            error: .createFailed("crispasr_session_open_explicit failed (backend parakeet)"),
            expected: "ASR runtime failed to start"
        ),
        Row(
            summary: "engineClosed reads as a closed engine",
            error: .engineClosed,
            expected: "ASR engine closed"
        ),
        Row(
            summary: "vadUnavailable reads without the captured detail",
            error: .vadUnavailable("VAD model could not be loaded (-3)"),
            expected: "Voice activity detection unavailable"
        )
    ])
    func shortDescriptions(row: Row) {
        #expect(row.error.shortDescription == row.expected, "\(row.summary)")
    }
}
