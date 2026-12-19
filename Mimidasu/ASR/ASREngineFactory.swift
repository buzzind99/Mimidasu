import Foundation
import OSLog
import Synchronization

private let asrLog = Logger(subsystem: "mimidasu.app", category: "asr")

/// Builds the right engine for a session: native when the runtime + model
/// resolve, otherwise the build's mock policy decides between a stand-in and
/// no engine at all.
enum ASREngineFactory {
    /// What an unavailable native engine may fall back to. The policy decides
    /// the same way for an absent model and for a failed native load: debug
    /// builds keep the pipeline runnable without the runtime, release builds
    /// refuse the mock so a broken runtime fails Start with its real reason
    /// instead of fabricating transcripts.
    enum FallbackPolicy: Equatable, Sendable {
        /// Substitute `MockASREngine` — in place of an absent model, or in
        /// place of a failed native load while carrying its failure for the
        /// UI label.
        case mock
        /// Build nothing: a failed native load fails Start with the real
        /// reason, while an absent model still maps to the caller's
        /// needs-model path with no failure attached.
        case fail
    }

    /// The running build's fallback policy. Injected explicitly by tests so
    /// both branches are exercisable from one build configuration.
    static var fallbackPolicy: FallbackPolicy {
        #if DEBUG
            .mock
        #else
            .fail
        #endif
    }

    /// The warm-cache state, guarded by the factory `Mutex`.
    private struct WarmState {
        var engine: CrispASREngine?
        var path: String?
        /// Latched by `retireWarmEngine`: once retired, the factory hands out
        /// nothing, so an in-flight background warm-up cannot re-create a
        /// resident model after the quit teardown released it (freed — or
        /// deliberately left in place on a poisoned runtime, see
        /// `runtimePoisoned`).
        var retired = false
    }

    /// Process-warm engine: the loaded model stays resident for the app's
    /// lifetime so starting a session after the first one skips the
    /// multi-second GGUF load + Metal pipeline compile. Locked statics — the
    /// warm-up runs off the main actor.
    private static let warm = Mutex(WarmState())

    /// Latched when an engine `close()` had to leak its session: a
    /// decode/VAD job was still running a C call in the runtime, so the
    /// runtime's cached-model free must never run again in this process —
    /// not at this engine's quit-time retirement, and not under any engine
    /// swapped in later (the stale-model path may legitimately proceed with
    /// a new session in that runtime; only the free is unsafe). The OS
    /// reclaims the leak at exit.
    private static let runtimePoisoned = Mutex(false)

    /// `makeNative` is injectable so tests can force the native-construction
    /// failure path without dlopen state; the default builds the real engine.
    /// It either returns an engine or throws — construction has no
    /// empty-engine outcome. `allowMock` is the caller's permission — the
    /// warm-up passes `false` because it must never run the mock — while
    /// `policy` is the build's decision on whether a permitted mock may stand
    /// in for an absent model or a failed native load.
    static func makeEngine(
        modelURL: URL?,
        allowMock: Bool,
        policy: FallbackPolicy = ASREngineFactory.fallbackPolicy,
        makeNative: (URL) throws -> CrispASREngine = { modelURL in
            try CrispASREngine(modelPath: modelURL)
        }
    ) -> ASREngineBuild {
        if let modelURL {
            return warm.withLock { state in
                // Retired (app quitting): a warm-up racing the quit teardown
                // must not load a new resident model.
                guard !state.retired else { return ASREngineBuild() }
                if let cached = state.engine {
                    if state.path == modelURL.path {
                        return ASREngineBuild(engine: cached)
                    }
                    // Model file changed: retire the stale engine. A leaked
                    // close poisons the runtime (see `runtimePoisoned`) —
                    // the swap-in still proceeds, the user asked for the new
                    // model — but the quit-time shutdown free will be skipped.
                    if !cached.close() {
                        runtimePoisoned.withLock { poisoned in poisoned = true }
                    }
                    state.engine = nil
                    state.path = nil
                }
                do {
                    let engine = try makeNative(modelURL)
                    state.engine = engine
                    state.path = modelURL.path
                    return ASREngineBuild(engine: engine)
                } catch {
                    let failure = asREngineError(error)
                    // The captured reason (for runtimeNotFound, the dlerror
                    // text) is the only way to tell a runtime built for a
                    // newer macOS from a missing model or a corrupt dylib.
                    let reason = failure.errorDescription ?? failure.localizedDescription
                    asrLog.error(
                        "[asr] native engine unavailable at \(modelURL.path, privacy: .public): \(reason, privacy: .public)"
                    )
                    return fallback(
                        for: failure, allowMock: allowMock, policy: policy
                    )
                }
            }
        }
        // An absent model is not a load failure, but the mock that papers
        // over it is still a build decision: a mock-permitting build
        // substitutes the mock with no failure attached, while a mock-refusing
        // build hands back nothing, so the caller maps the attempt to its
        // needs-model path instead of starting a session on fabricated
        // transcripts.
        if allowMock, policy == .mock {
            return ASREngineBuild(engine: MockASREngine())
        }
        return ASREngineBuild()
    }

    /// The mock-or-refusal decision for a native failure: a fake transcript
    /// over an unloadable runtime is only acceptable where the build opts in.
    private static func fallback(
        for failure: ASREngineError,
        allowMock: Bool,
        policy: FallbackPolicy
    ) -> ASREngineBuild {
        guard allowMock else { return ASREngineBuild(failure: failure) }
        switch policy {
        case .mock:
            return ASREngineBuild(engine: MockASREngine(), failure: failure)
        case .fail:
            return ASREngineBuild(failure: failure)
        }
    }

    /// Narrows any construction error to the engine error type.
    private static func asREngineError(_ error: any Error) -> ASREngineError {
        if let engineError = error as? ASREngineError {
            return engineError
        }
        return .createFailed(error.localizedDescription)
    }

    /// Permanently closes the warm engine's C session (freeing the resident
    /// model and its Metal contexts) and clears the cache. Called at app quit
    /// — after the session teardown has drained — so the runtime's contexts
    /// are released before process exit instead of being reported alive at
    /// Metal device teardown. No-op when nothing is cached; closing an engine
    /// that never prepared only flips its finishing/closed flags (no open session).
    ///
    /// The runtime's optional shutdown is called as well, freeing whichever
    /// process-cached VAD models it exposes — not the FireRedVAD model, whose
    /// cache stays resident. Only when a native engine existed: never dlopen
    /// the runtime just to shut it down. No-op when the runtime lacks the
    /// symbol. Retirement latches for the rest of the process: a warm-up
    /// that was in flight when the quit began cannot re-cache an engine
    /// behind it.
    ///
    /// The runtime shutdown only follows a clean engine close on a clean
    /// runtime: when `close` had to leak the session (a decode/VAD job
    /// outlived its drain and is still running a C call in that runtime),
    /// the cached-model free is skipped as well — and the runtime stays
    /// poisoned for the rest of the process, so a later quit whose engine
    /// closed cleanly skips the free too (the leak may long predate the
    /// engine cached at that quit — e.g. a stale-model swap).
    ///
    /// `shutdownRuntime` is injectable so tests can retire a cached native
    /// engine without freeing the process-global VAD cache under the
    /// parallel live suites; the default performs the real shutdown.
    static func retireWarmEngine(shutdownRuntime: (() -> Void)? = nil) {
        var hadNativeEngine = false
        var drainedCleanly = true
        warm.withLock { state in
            hadNativeEngine = state.engine != nil
            if let engine = state.engine {
                drainedCleanly = engine.close()
                if !drainedCleanly {
                    runtimePoisoned.withLock { poisoned in poisoned = true }
                }
            }
            state.engine = nil
            state.path = nil
            state.retired = true
        }
        if hadNativeEngine, drainedCleanly, !runtimePoisoned.withLock({ poisoned in poisoned }) {
            if let shutdownRuntime {
                shutdownRuntime()
            } else {
                (try? CrispASRLibrary.open())?.shutdown()
            }
        }
    }

    /// Latches retirement without closing the warm engine: the cache refs
    /// are dropped and the runtime is poisoned, but `close()` never runs —
    /// a caller that cannot drain first (work may still be inside a C call
    /// in the runtime) must never free underneath it. The abandoned engine
    /// and its session leak to process exit, where the OS reclaims them.
    /// Like `retireWarmEngine`, the latch holds for the rest of the process.
    static func latchRetiredWithoutClose() {
        warm.withLock { state in
            state.retired = true
            runtimePoisoned.withLock { poisoned in poisoned = true }
            state.engine = nil
            state.path = nil
        }
    }

    /// Clears the retirement latch and the poisoned-runtime flag. Test-only:
    /// both are meant to hold for the rest of the process, but the factory
    /// suite shares one process and re-arms before every test.
    static func rearmWarmCacheForTesting() {
        warm.withLock { state in state.retired = false }
        runtimePoisoned.withLock { poisoned in poisoned = false }
    }
}
