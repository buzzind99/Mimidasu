import Foundation

/// Launch/idle cleanup for model files the one-way marker has retired.
enum ModelHousekeeping {
    /// For each legacy artifact of `choice` that the retirement marker says
    /// is retired, best-effort removes its canonical path inside
    /// `modelsDirectory` and forgets that path's verdicts. A missing file is
    /// fine; failure to unlink is ignored. Never touches paths outside the
    /// canonical legacy paths in `modelsDirectory`.
    static func removeRetiredLegacyArtifacts(
        of choice: ASRModelChoice,
        in modelsDirectory: URL,
        retirement: ModelLegacyRetirement = .shared,
        verdicts: ModelVerifier.VerdictStore = .shared
    ) {
        let fm = FileManager.default
        for artifact in choice.legacyArtifacts where retirement.isRetired(artifact, for: choice) {
            let canonical = modelsDirectory.appendingPathComponent(artifact.ggufFileName)
            try? fm.removeItem(at: canonical)
            verdicts.forget(path: canonical.path)
        }
    }
}
