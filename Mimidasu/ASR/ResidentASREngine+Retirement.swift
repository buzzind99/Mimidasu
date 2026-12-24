import Foundation

/// Quit-time retirement of the resident engine: closing and releasing the
/// cached engine, skipping the runtime shutdown after a leaked close or a
/// poisoned runtime, and the latch-without-close path for an abandoned run.
extension ResidentASREngine {
    /// Permanently closes the cached engine, clears the cache and warmed
    /// path, and latches retirement before any suspension so a concurrent
    /// warm-up, checkout, or retirement sees the retired owner immediately.
    /// Only a concrete `CrispASREngine` owns runtime resources: it is closed
    /// off the main actor, and the runtime shutdown runs only when that close
    /// drained cleanly on an unpoisoned runtime. Any other cached engine is
    /// simply dropped. `shutdownRuntime` is injectable so tests do not free
    /// the process VAD cache under parallel live suites.
    func retireWarmEngine(shutdownRuntime: (() -> Void)? = nil) async {
        guard !hasActiveLease else {
            latchRetiredWithoutClose()
            return
        }
        let nativeEngine = cachedEngine as? CrispASREngine
        retired = true
        cachedEngine = nil
        cachedPath = nil
        warmedModelPath = nil
        guard let nativeEngine else { return }
        let drainedCleanly = await Task.detached(priority: .userInitiated) {
            nativeEngine.close()
        }.value
        if !drainedCleanly {
            runtimePoisoned = true
            quarantine.latch()
            return
        }
        guard !runtimeQuarantined else { return }
        if let shutdownRuntime {
            shutdownRuntime()
        } else {
            (try? CrispASRLibrary.open())?.shutdown()
        }
    }

    /// Latches retirement and poisons the runtime without closing the
    /// cached engine; references are dropped and the abandoned engine and
    /// session leak to process exit. The latch holds for this owner and
    /// latches the process-wide runtime quarantine.
    func latchRetiredWithoutClose() {
        retired = true
        runtimePoisoned = true
        quarantine.latch()
        cachedEngine = nil
        cachedPath = nil
        warmedModelPath = nil
    }

    /// Clears the retirement latch and the poisoned-runtime flag on this
    /// owner. Test-only: both are meant to hold for the rest of the process.
    func rearmWarmCacheForTesting() {
        retired = false
        runtimePoisoned = false
    }
}
