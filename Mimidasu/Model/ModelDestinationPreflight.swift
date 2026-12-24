import Foundation

/// The result of inspecting a canonical destination before a transfer starts.
enum ModelDestinationPreflight: Equatable, Sendable {
    /// The destination does not exist, or an unverified/corrupt file there
    /// was removed.
    case absent
    /// A verified artifact already sits at the destination, so the fresh
    /// transfer is already satisfied.
    case alreadyVerified
}

/// Off-main preflight for every registry-started transfer (fresh, retry, or
/// update): hashing a multi-hundred-MB candidate must never block the main
/// actor. Only the given canonical destination path is ever inspected or
/// removed.
enum ModelDestinationPreparer {
    static func prepare(
        destination: URL,
        artifact: ASRModelArtifact,
        verdictStore: ModelVerifier.VerdictStore = .shared
    ) async -> ModelDestinationPreflight {
        await Task.detached(priority: .utility) { () -> ModelDestinationPreflight in
            let fm = FileManager.default
            guard fm.fileExists(atPath: destination.path) else { return .absent }
            if verdictStore.isVerified(destination, for: artifact) {
                return .alreadyVerified
            }
            try? fm.removeItem(at: destination)
            return .absent
        }.value
    }
}
