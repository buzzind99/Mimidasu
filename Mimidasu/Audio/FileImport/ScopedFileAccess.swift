import Foundation
import Synchronization

/// One security-scoped access grant for a file URL, held for a bounded
/// span (a probe, or a whole import run) and released exactly once.
///
/// The grant itself is a reference-type token so copies of this value
/// share one start/stop pairing: `stop()` is idempotent, and the token
/// releases on deallocation if the holder forgets. A `false` result from
/// `startAccessingSecurityScopedResource()` is tolerated — plain
/// non-scoped URLs (the unsandboxed development shape) report `false`
/// without being unreadable, so `isActive` simply stays `false`.
public struct ScopedFileAccess: Sendable {

    /// Pairs one start with at most one stop. The stopped flag is
    /// mutex-guarded so concurrent `stop()` calls (and the deinit-time
    /// release racing one) still release the grant exactly once; the
    /// underlying URL call happens outside the lock, once, for the
    /// caller that wins the flip.
    private final class Token: Sendable {
        private let url: URL
        private let started: Bool
        private let stopped = Mutex(false)

        init(url: URL, securityScoped: Bool) {
            self.url = url
            started = securityScoped ? url.startAccessingSecurityScopedResource() : false
        }

        var isActive: Bool {
            started && !stopped.withLock { flag in !flag }
        }

        func stop() {
            let shouldStop = stopped.withLock { flag -> Bool in
                if flag || !started {
                    return false
                }
                flag = true
                return true
            }
            if shouldStop {
                url.stopAccessingSecurityScopedResource()
            }
        }

        deinit {
            stop()
        }
    }

    private let token: Token

    public init(url: URL, securityScoped: Bool) {
        token = Token(url: url, securityScoped: securityScoped)
    }

    public var isActive: Bool {
        token.isActive
    }

    public func stop() {
        token.stop()
    }
}
