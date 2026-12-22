import Foundation
import OSLog

private let asrLog = Logger(subsystem: "mimidasu.app", category: "asr")

/// Builds the right engine for one attempt: native when the runtime + model
/// resolve, otherwise the build's mock policy decides between a stand-in and
/// no engine at all. Residency, caching, eviction, and retirement belong to
/// `ResidentASREngine`; this type is only the pure build/fallback policy.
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
            do {
                return try ASREngineBuild(engine: makeNative(modelURL))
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
}
