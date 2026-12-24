import Foundation
import Synchronization

/// One downloadable GGUF: where it comes from, what bytes it must hash to,
/// and how big it is. Artifact identity is its pinned digest; the version and
/// names are display copy. The catalog is compile-time data.
struct ASRModelArtifact: Sendable, Hashable {
    let version: String
    let modelName: String
    let modelID: String
    let ggufFileName: String
    let revision: String
    let pinnedSHA256: String
    let approximateSize: String
    let exactBytes: Int64?

    var downloadURL: URL {
        let string = "https://huggingface.co/cstr/\(modelID)/resolve/\(revision)/\(ggufFileName)"
        guard let url = URL(string: string) else {
            preconditionFailure("malformed model download URL: \(string)")
        }
        return url
    }
}

extension ASRModelArtifact {
    /// SenseVoice-Small q8_0, the Lite target since launch.
    static let senseVoiceSmall = ASRModelArtifact(
        version: "1.0",
        modelName: "SenseVoice-Small",
        modelID: "sensevoice-small-GGUF",
        ggufFileName: "sensevoice-small-q8_0.gguf",
        revision: "e1ad67de9d05137a6a0b02beba1fd66e28df6ae4",
        pinnedSHA256: "6b84003db9da214c129bcdbb1c471d25b211775a905aecb253dd23aebf18b7f4",
        approximateSize: "~250 MB",
        exactBytes: nil
    )

    /// Haas-ja-v1.5 q8_0, the current Balanced target.
    static let haasV15 = ASRModelArtifact(
        version: "1.5",
        modelName: "Haas-ja-v1.5",
        modelID: "Haas-ja-v1.5-GGUF",
        ggufFileName: "haas-ja-v1.5-q8_0.gguf",
        revision: "1b39a6ee9d942bb83f61fb3ef2b1a60cc0068005",
        pinnedSHA256: "f28ef2fb29850a0b9994e7dbfecf180b45a44227f48b065db04d9a5669bb1c55",
        approximateSize: "~650 MB",
        exactBytes: 656_185_632
    )

    /// Haas-ja-v1.0 q8_0, the recognised Balanced legacy artifact.
    static let haasV10 = ASRModelArtifact(
        version: "1.0",
        modelName: "Haas-ja-v1.0",
        modelID: "Haas-ja-v1.0-GGUF",
        ggufFileName: "haas-ja-v1.0-q8_0.gguf",
        revision: "607fa1450398d589643fbb0e8bb1d0424af68d11",
        pinnedSHA256: "630fb47ac99d5111b0f99a7488857405611f05d7acae0fb2ceba4847ae1f9a2c",
        approximateSize: "~650 MB",
        exactBytes: 656_182_656
    )

    /// FunASR-Nano-2512 q8_0, the Full target since launch.
    static let funASRNano2512 = ASRModelArtifact(
        version: "1.0",
        modelName: "FunASR-Nano-2512",
        modelID: "funasr-nano-GGUF",
        ggufFileName: "funasr-nano-2512-q8_0.gguf",
        revision: "5d4346e47c268ba91a332a148a1fd39b766408ac",
        pinnedSHA256: "dac5e1b95659c0a95b2a1dc60083eb17740454a921ec39f9c24e50b930ca31ab",
        approximateSize: "~1.2 GB",
        exactBytes: nil
    )
}

/// A verified model file chosen for a session: which artifact was found,
/// where, and whether the app owns that file.
struct ResolvedASRModel: Sendable, Hashable {
    enum Source: Sendable, Hashable {
        case bundled
        case downloaded
        case debugCheckout
    }

    let choice: ASRModelChoice
    let artifact: ASRModelArtifact
    let url: URL
    let source: Source

    /// Only a file the app downloaded into its own models directory may be
    /// counted as installed, updated, or deleted.
    var isAppOwned: Bool {
        source == .downloaded
    }
}

/// Persisted one-way record that an app-owned Haas v1.5 was installed: once
/// a legacy pin is retired it can never resolve or be offered for update
/// again, even if the v1.5 file is later deleted. Thread-safe because
/// resolution reads it off the main actor. Absent, unknown, or older-schema
/// payloads mean nothing is retired.
final class ModelLegacyRetirement: Sendable {
    static let shared = ModelLegacyRetirement(defaults: .standard)

    /// UserDefaults key holding the encoded payload.
    static let defaultsKey = "asr.model.retiredLegacyArtifacts"

    private struct DefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
    }

    private struct Payload: Codable {
        let version: Int
        let retired: [String]
    }

    private static let schemaVersion = 1

    private let box: DefaultsBox
    private let lock = Mutex(0)

    init(defaults: UserDefaults) {
        box = DefaultsBox(defaults: defaults)
    }

    func isRetired(_ artifact: ASRModelArtifact, for choice: ASRModelChoice) -> Bool {
        guard isLegacy(artifact, of: choice) else { return false }
        return retiredPins().contains(artifact.pinnedSHA256)
    }

    func retire(_ artifact: ASRModelArtifact, for choice: ASRModelChoice) {
        guard isLegacy(artifact, of: choice) else { return }
        lock.withLock { _ in
            var pins = loadPins()
            guard pins.insert(artifact.pinnedSHA256).inserted else { return }
            store(pins)
        }
    }

    /// Persists every legacy pin for the choice. Idempotent.
    func retireLegacyArtifacts(of choice: ASRModelChoice) {
        let legacyPins = choice.legacyArtifacts.map(\.pinnedSHA256)
        guard !legacyPins.isEmpty else { return }
        lock.withLock { _ in
            var pins = loadPins()
            let before = pins.count
            pins.formUnion(legacyPins)
            guard pins.count != before else { return }
            store(pins)
        }
    }

    func resetForTesting() {
        lock.withLock { _ in
            box.defaults.removeObject(forKey: Self.defaultsKey)
        }
    }

    private func isLegacy(_ artifact: ASRModelArtifact, of choice: ASRModelChoice) -> Bool {
        choice.legacyArtifacts.contains { legacy in
            legacy.pinnedSHA256 == artifact.pinnedSHA256
        }
    }

    private func retiredPins() -> Set<String> {
        lock.withLock { _ in
            loadPins()
        }
    }

    private func loadPins() -> Set<String> {
        guard let data = box.defaults.data(forKey: Self.defaultsKey),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.version == Self.schemaVersion
        else { return [] }
        return Set(payload.retired)
    }

    private func store(_ pins: Set<String>) {
        let payload = Payload(version: Self.schemaVersion, retired: pins.sorted())
        guard let data = try? JSONEncoder().encode(payload) else { return }
        box.defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Whether the Balanced card should offer its one-way update to the current
/// target. Only a verified, app-owned legacy artifact directly in the app
/// models directory, after availability has settled, and before the legacy
/// pin has been retired qualifies.
enum ModelUpdatePolicy {
    static func isUpdateOffered(
        choice: ASRModelChoice,
        resolved: ResolvedASRModel?,
        modelsDirectory: URL,
        hasSettledAvailability: Bool,
        isChecking: Bool,
        retirement: ModelLegacyRetirement = .shared
    ) -> Bool {
        guard hasSettledAvailability, !isChecking, !choice.legacyArtifacts.isEmpty,
              let resolved, resolved.choice == choice,
              resolved.source == .downloaded,
              choice.legacyArtifacts.contains(resolved.artifact),
              ModelInventory.isAppOwned(resolved.url, modelsDirectory: modelsDirectory)
        else { return false }
        return !retirement.isRetired(resolved.artifact, for: choice)
    }
}

/// Resolved-model display strings shared by every surface that names the
/// model. Unresolved choices name the current target; installed legacy
/// models keep their own name; an offered or in-progress update shows the
/// version-change arrow.
enum ModelDisplay {
    static func modelName(for choice: ASRModelChoice, resolved: ResolvedASRModel?) -> String {
        resolved?.artifact.modelName ?? choice.currentArtifact.modelName
    }

    static func settingsSubtitle(
        for choice: ASRModelChoice,
        resolved: ResolvedASRModel?,
        isInstalling: Bool,
        updateOffered: Bool
    ) -> String {
        let parts = settingsSubtitleParts(
            for: choice, resolved: resolved, isInstalling: isInstalling,
            updateOffered: updateOffered
        )
        return parts.prefix + (parts.updateArrowSuffix ?? "")
    }

    /// The Settings subtitle as its two tinting parts: the installed-name
    /// prefix and, for the version-change arrow form, the ` → v<target>`
    /// suffix the card tints in the shared engine-text color. Plain
    /// subtitles have no suffix.
    static func settingsSubtitleParts(
        for choice: ASRModelChoice,
        resolved: ResolvedASRModel?,
        isInstalling: Bool,
        updateOffered: Bool
    ) -> (prefix: String, updateArrowSuffix: String?) {
        if showsUpdateArrow(resolved: resolved, isInstalling: isInstalling, updateOffered: updateOffered) {
            let suffix = " → v\(choice.currentArtifact.version)"
            if isInstalling {
                let legacyName = choice.legacyArtifacts.first?.modelName ?? choice.currentArtifact.modelName
                return (legacyName, suffix)
            }
            if let resolved {
                return (resolved.artifact.modelName, suffix)
            }
        }
        return (modelName(for: choice, resolved: resolved), nil)
    }

    /// Whether the Settings subtitle takes the version-change arrow form:
    /// pinned while installing, or for an offered update over a resolved
    /// model. `settingsSubtitleParts` routes through this predicate, so
    /// the string, its suffix split, and the card tint cannot drift apart.
    static func showsUpdateArrow(
        resolved: ResolvedASRModel?,
        isInstalling: Bool,
        updateOffered: Bool
    ) -> Bool {
        isInstalling || (updateOffered && resolved != nil)
    }
}
