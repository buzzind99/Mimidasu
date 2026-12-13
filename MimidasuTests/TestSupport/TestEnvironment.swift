import Foundation
@testable import Mimidasu
import Testing
@preconcurrency import Translation

/// Machine-environment availability probes shared by suites that gate tests
/// on prerequisites no test can control (native runtime, dev fixtures, OS
/// translation packs). Read-only facts about the environment, so statics are
/// safe; suites express them as `.enabled(if:)` traits or
/// `try Test.cancel("…")` so every skip is written once with a canonical
/// reason instead of each suite re-deriving the check.
enum TestEnvironment {

    /// Cancels the calling test when macOS 26.4 is unavailable — the
    /// availability guard suites repeat before driving strategy-API-only
    /// paths. Call as a statement in a throwing test:
    /// `try TestEnvironment.requireMacOS26_4("…")`.
    static func requireMacOS26_4(_ comment: Comment? = nil) throws {
        guard #available(macOS 26.4, *) else {
            try Test.cancel(comment)
        }
    }

    /// Cancels the calling test when macOS 26.0 is unavailable. See
    /// `requireMacOS26_4(_:)`.
    static func requireMacOS26_0(_ comment: Comment? = nil) throws {
        guard #available(macOS 26.0, *) else {
            try Test.cancel(comment)
        }
    }

    /// True when the OS ja→en translation pack is installed (implies macOS
    /// 26+). Async — the availability query can consult the on-demand
    /// resources service.
    static func jaToENPackInstalled() async -> Bool {
        guard #available(macOS 26.0, *) else { return false }
        let availability = LanguageAvailability()
        return await availability.status(
            from: Locale.Language(identifier: "ja"),
            to: Locale.Language(identifier: "en")
        ) == .installed
    }

    /// True when the native ASR dylib can bind (probed once per process).
    /// Mirrors the factory: `CrispASREngine.init` binds the dylib but never
    /// touches the model file (existence is `prepare`'s job), so a
    /// nonexistent path probes dylib availability without side effects.
    static let nativeASRDylibAvailable: Bool = {
        let probe = URL(fileURLWithPath: "/tmp/mimidasu-dylib-probe-missing.gguf")
        return (try? CrispASREngine(modelPath: probe)) != nil
    }()

    /// True when the repo checkout's pinned-digest dev GGUF is present — the
    /// only file that can pass `ModelVerifier`'s SHA-256 pin. See
    /// `ModelTestFixtures` for cloning it into a private temp directory.
    static var repoDevModelInstalled: Bool {
        ModelTestFixtures.repoModelURL != nil
    }

    /// True when the full live-ASR runtime is usable: the native dylib binds
    /// AND the repo dev model is installed. Compound probe for the live-ASR
    /// suite (mirrors `LiveDictionaryRuntime.isAvailable`) so the gate is
    /// written once; the fake-library suite runs everywhere and needs only
    /// `nativeASRDylibAvailable`'s absence. The VAD model is deliberately not
    /// part of the gate: when it is missing the engine degrades to the
    /// forced-final cap, which is itself an arm to cover.
    static var crispRuntimeAvailable: Bool {
        nativeASRDylibAvailable && repoDevModelInstalled
    }
}
