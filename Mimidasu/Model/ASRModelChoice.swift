import Foundation

/// Which ASR GGUF the app uses. Raw values are the UserDefaults payload
/// (`"asr.model"`), so they must stay stable.
enum ASRModelChoice: String, CaseIterable, Identifiable {
    /// SenseVoice-Small q8_0 — the lightest: small download, fast start.
    case lite
    /// Haas-ja q8_0 — the default: mid-size model with near-Full accuracy at
    /// a fraction of the decode cost, so it sits between Lite and Full.
    case haas
    /// FunASR-Nano 2512 q8_0 — the original full model, kept for existing
    /// installs and as the largest accuracy reference.
    case full

    var id: String {
        rawValue
    }

    /// UI-facing name (Settings rows, onboarding cards).
    var displayName: String {
        switch self {
        case .lite: "Lite"
        case .haas: "Balanced"
        case .full: "Full"
        }
    }

    /// The artifact the app downloads and prefers for this choice.
    var currentArtifact: ASRModelArtifact {
        switch self {
        case .lite: .senseVoiceSmall
        case .haas: .haasV15
        case .full: .funASRNano2512
        }
    }

    /// Older artifacts still recognised when they are already installed,
    /// newest first. Lite and Full have never changed their artifact.
    var legacyArtifacts: [ASRModelArtifact] {
        switch self {
        case .lite, .full: []
        case .haas: [.haasV10]
        }
    }

    /// Every artifact this choice may resolve, current target first.
    var artifacts: [ASRModelArtifact] {
        [currentArtifact] + legacyArtifacts
    }

    /// GGUF file name of the current target inside the shared models
    /// directory (every artifact lives side-by-side, so switching never
    /// re-downloads).
    var ggufFileName: String {
        currentArtifact.ggufFileName
    }

    /// Hugging Face repo id of the current target — also the session-metadata
    /// `model` value.
    var modelID: String {
        currentArtifact.modelID
    }

    /// Upstream repo revision of the current target. Pinning a commit SHA
    /// (instead of `main`) keeps shipped builds on bytes that can never
    /// change: later upstream pushes only move `main`.
    var revision: String {
        currentArtifact.revision
    }

    /// Hugging Face resolve URL for the current target's pinned GGUF file.
    var downloadURL: URL {
        currentArtifact.downloadURL
    }

    /// Pinned SHA-256 of the current target (release-time integrity check).
    var pinnedSHA256: String {
        currentArtifact.pinnedSHA256
    }

    /// Approximate download size of the current target for UI copy.
    var approximateSize: String {
        currentArtifact.approximateSize
    }

    /// One-line tradeoff copy for the onboarding cards and Settings rows.
    var blurb: String {
        switch self {
        case .lite:
            "Smallest download & memory usage, fastest inference — a lightweight pick for everyday transcription."
        case .haas:
            "Medium download & memory usage, fast and accurate — "
                + "the recommended default for most Macs. (Recommended)"
        case .full:
            "Largest download & memory usage, slowest inference — for potentially more accurate transcription."
        }
    }
}
