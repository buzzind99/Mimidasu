import Foundation
@testable import Mimidasu

/// An `OverlaySettings` pinned to a fresh `UserDefaults` suite. The default
/// `OverlaySettings()` reads the test host's `UserDefaults.standard`, where
/// a manual app run's persisted overlay placement leaks into tests —
/// isolate every overlay test through this fixture. The suite name is
/// unique per call, so parallel tests never share persisted state; callers
/// pass a `test.<Scope>` prefix so stray suites remain attributable in
/// `~/Library/Preferences`.
@MainActor
func isolatedOverlaySettings(suite: String) -> OverlaySettings {
    let defaults = UserDefaults(suiteName: "\(suite).\(UUID().uuidString)")!
    return OverlaySettings(defaults: defaults)
}
