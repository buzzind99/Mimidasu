import CryptoKit
import Foundation
@testable import Mimidasu

/// A fresh verdict store at a temporary URL (never the shared one).
func makeVerdictStore(
    in temporary: TemporaryDirectory, name: String = "verdicts.json"
) -> ModelVerifier.VerdictStore {
    ModelVerifier.VerdictStore(url: temporary.fileURL(name))
}

/// Hex SHA-256 of arbitrary test bytes.
func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { byte in String(format: "%02x", byte) }.joined()
}

/// A tiny artifact whose pin is the digest of `data`, so tiny temp files can
/// pass real pin verification without cloning a multi-hundred-MB fixture.
func makeTinyArtifact(
    pinning data: Data,
    fileName: String = "tiny.gguf",
    version: String = "1.0",
    modelName: String = "Tiny"
) -> ASRModelArtifact {
    ASRModelArtifact(
        version: version,
        modelName: modelName,
        modelID: "tiny-GGUF",
        ggufFileName: fileName,
        revision: "revision",
        pinnedSHA256: sha256Hex(data),
        approximateSize: "~1 KB",
        exactBytes: Int64(data.count)
    )
}

/// A resolved model for pure rule tests.
func makeResolvedModel(
    choice: ASRModelChoice,
    artifact: ASRModelArtifact? = nil,
    url: URL,
    source: ResolvedASRModel.Source = .downloaded
) -> ResolvedASRModel {
    ResolvedASRModel(
        choice: choice, artifact: artifact ?? choice.currentArtifact, url: url, source: source
    )
}

/// A fresh `UserDefaults` suite for persistence tests.
func makeIsolatedDefaults(_ scope: String) -> UserDefaults {
    UserDefaults(suiteName: "test.\(scope).\(UUID().uuidString)")!
}

/// A retirement store over an isolated defaults suite (or an injected one).
func makeRetirement(
    defaults: UserDefaults? = nil, scope: String = "ModelLegacyRetirement"
) -> ModelLegacyRetirement {
    let suite = defaults ?? makeIsolatedDefaults(scope)
    return ModelLegacyRetirement(defaults: suite)
}
