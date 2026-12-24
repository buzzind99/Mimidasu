import Foundation

/// The app's corner of Application Support: every persisted app file lives
/// under this one directory.
enum AppSupport {
    static var mimidasuDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Mimidasu", isDirectory: true)
    }
}

/// Resolves the ASR GGUF for a chosen `ASRModelChoice` in priority order:
///   1. Downloaded: `~/Library/Application Support/Mimidasu/models/` (the
///      app-owned files the user installed by downloading)
///   2. Bundled: `Bundle.main` → `models/` (if ever shipped)
///   3. Dev checkout: `<repo>/models/` (DEBUG only)
/// Within each source layer the current target is tried first, then legacy
/// artifacts newest first; a legacy artifact retired by the one-way marker is
/// skipped entirely. Every candidate is gated on existence and verification
/// against that artifact's own pin. All artifacts live side-by-side in the
/// shared models directory.
enum ModelLocator {
    static var modelsDirectory: URL {
        AppSupport.mimidasuDirectory.appendingPathComponent("models", isDirectory: true)
    }

    static func bundledURL(for artifact: ASRModelArtifact) -> URL? {
        Bundle.main.url(forResource: artifact.ggufFileName, withExtension: nil, subdirectory: "models")
            ?? Bundle.main.url(forResource: artifact.ggufFileName, withExtension: nil)
    }

    static func downloadedURL(
        for artifact: ASRModelArtifact, in directory: URL = ModelLocator.modelsDirectory
    ) -> URL {
        directory.appendingPathComponent(artifact.ggufFileName)
    }

    /// Development checkout candidate: the dev GGUF is downloaded manually
    /// into <repo>/models/. Debug-only so release never depends on the
    /// checkout; anchored to the repo root rather than the cwd because the
    /// working directory is not the checkout under `xcodebuild test` —
    /// mirrors `DictionaryStore.debugRepoURL` (same directory depth).
    static func devCheckoutURL(for artifact: ASRModelArtifact) -> URL? {
        #if DEBUG
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // Model/
                .deletingLastPathComponent() // Mimidasu/
                .deletingLastPathComponent() // checkout root
            return repoRoot.appendingPathComponent("models/\(artifact.ggufFileName)")
        #else
            return nil
        #endif
    }

    /// Resolve the model for a session; nil means the onboarding/downloader
    /// must run first (or the user drops a GGUF in manually). Candidates,
    /// existence, verification, and the retirement marker are injectable so
    /// tests can pin the search order without touching the real model
    /// locations; the defaults drive the downloaded → bundled → dev lookup.
    static func resolve(
        for choice: ASRModelChoice,
        modelsDirectory: URL = ModelLocator.modelsDirectory,
        bundled: (ASRModelArtifact) -> URL? = { artifact in ModelLocator.bundledURL(for: artifact) },
        downloaded: (ASRModelArtifact) -> URL = { artifact in
            ModelLocator.downloadedURL(for: artifact, in: modelsDirectory)
        },
        dev: (ASRModelArtifact) -> URL? = { artifact in ModelLocator.devCheckoutURL(for: artifact) },
        fileExists: (String) -> Bool = { path in FileManager.default.fileExists(atPath: path) },
        isVerified: (URL, ASRModelArtifact) -> Bool = { url, artifact in
            ModelVerifier.VerdictStore.shared.isVerified(url, for: artifact)
        },
        retirement: ModelLegacyRetirement = .shared
    ) -> ResolvedASRModel? {
        let candidates = choice.artifacts.filter { artifact in
            !retirement.isRetired(artifact, for: choice)
        }
        for artifact in candidates {
            let url = downloaded(artifact)
            if fileExists(url.path), isVerified(url, artifact) {
                return ResolvedASRModel(choice: choice, artifact: artifact, url: url, source: .downloaded)
            }
        }
        for artifact in candidates {
            if let url = bundled(artifact), fileExists(url.path), isVerified(url, artifact) {
                return ResolvedASRModel(choice: choice, artifact: artifact, url: url, source: .bundled)
            }
        }
        for artifact in candidates {
            if let url = dev(artifact), fileExists(url.path), isVerified(url, artifact) {
                return ResolvedASRModel(
                    choice: choice, artifact: artifact, url: url, source: .debugCheckout
                )
            }
        }
        return nil
    }
}
