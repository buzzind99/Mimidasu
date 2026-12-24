import Foundation
import Observation

/// Process-lifetime latch for a poisoned ASR runtime. Once a native engine
/// close leaks its session, every ASR entry point refuses to build, borrow,
/// warm, or check out another engine until the app relaunches. Shared
/// process-wide; tests inject or reset their own instance.
@Observable
@MainActor
final class ASRRuntimeQuarantine {
    /// The restart instruction surfaced wherever ASR use is refused.
    nonisolated static let restartMessage = "Restart Mimidasu to use speech models again."

    /// The one process-wide quarantine.
    static let shared = ASRRuntimeQuarantine()

    private(set) var isQuarantined = false

    /// Latches the quarantine for the rest of the process.
    func latch() {
        isQuarantined = true
    }

    /// Clears the latch. Test-only: a real process never un-quarantines.
    func resetForTesting() {
        isQuarantined = false
    }
}
