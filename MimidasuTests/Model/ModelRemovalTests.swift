import Foundation
@testable import Mimidasu
import Testing

/// Tests `ModelRemoval` against scratch models directories: the resolved
/// artifact's URL is authoritative, verdicts are forgotten by path across all
/// pins, deleting the current artifact also best-effort cleans the canonical
/// legacy siblings, and a failed primary unlink leaves every verdict alone.
@Suite("Model removal", Tier2Trait())
struct ModelRemovalTests {

    private let temporary: TemporaryDirectory
    private let modelsDirectory: URL
    private let legacy = ASRModelArtifact.haasV10
    private let current = ASRModelArtifact.haasV15

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-removal")
        modelsDirectory = temporary.url.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    private func recordVerdict(
        at url: URL, pin: String, in store: ModelVerifier.VerdictStore
    ) throws -> ModelVerifier.CacheKey {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let key = try ModelVerifier.CacheKey(
            pin: pin,
            path: url.path,
            size: #require(attributes[.size] as? Int64),
            modified: #require(attributes[.modificationDate] as? Date)
        )
        store.record(key)
        return key
    }

    private func syntheticKey(for url: URL, pin: String) -> ModelVerifier.CacheKey {
        ModelVerifier.CacheKey(
            pin: pin, path: url.path, size: 1, modified: Date(timeIntervalSinceReferenceDate: 1000)
        )
    }

    private var legacyURL: URL {
        modelsDirectory.appendingPathComponent(legacy.ggufFileName)
    }

    private var currentURL: URL {
        modelsDirectory.appendingPathComponent(current.ggufFileName)
    }

    @Test("remove unlinks the resolved file and forgets its verdict across every pin")
    func removeUnlinksAndForgets() throws {
        let file = try temporary.write(Data([0x01]), named: "model.gguf")
        let store = makeVerdictStore(in: temporary)
        let key = try recordVerdict(at: file, pin: "pin-a", in: store)
        let otherPinKey = syntheticKey(for: file, pin: "pin-b")
        store.record(otherPinKey)
        #expect(store.contains(key), "the verdict starts recorded")

        let resolved = makeResolvedModel(
            choice: .lite, artifact: .senseVoiceSmall, url: file, source: .downloaded
        )
        try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)

        #expect(!FileManager.default.fileExists(atPath: file.path), "the file is gone")
        #expect(!store.contains(key), "a deleted file must not keep a verdict")
        #expect(!store.contains(otherPinKey), "forgetting by path drops every pin")
    }

    @Test("a failed primary unlink throws and leaves every verdict in place")
    func failedUnlinkKeepsVerdict() {
        let missing = modelsDirectory.appendingPathComponent("missing.gguf")
        let store = makeVerdictStore(in: temporary)
        let key = syntheticKey(for: missing, pin: "pin-a")
        let otherKey = syntheticKey(for: missing, pin: "pin-b")
        store.record(key)
        store.record(otherKey)

        let resolved = makeResolvedModel(
            choice: .lite, artifact: .senseVoiceSmall, url: missing, source: .downloaded
        )
        #expect(throws: (any Error).self) {
            try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)
        }

        #expect(store.contains(key), "a failed unlink must not forget a file that still exists")
        #expect(store.contains(otherKey))
    }

    @Test("deleting a resolved legacy v1.0 removes it even with a corrupt v1.5 sibling present")
    func deletingResolvedLegacyKeepsCurrentSibling() throws {
        try Data("legacy".utf8).write(to: legacyURL)
        try Data("corrupt-v1.5".utf8).write(to: currentURL)
        let store = makeVerdictStore(in: temporary)
        let legacyKey = try recordVerdict(at: legacyURL, pin: legacy.pinnedSHA256, in: store)
        let currentKey = try recordVerdict(at: currentURL, pin: current.pinnedSHA256, in: store)

        let resolved = makeResolvedModel(
            choice: .haas, artifact: legacy, url: legacyURL, source: .downloaded
        )
        try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)

        #expect(!FileManager.default.fileExists(atPath: legacyURL.path), "the resolved legacy file is removed")
        #expect(!store.contains(legacyKey), "its verdict is forgotten")
        #expect(FileManager.default.fileExists(atPath: currentURL.path), "the corrupt v1.5 sibling is not touched")
        #expect(store.contains(currentKey), "the sibling keeps its verdict entry")
    }

    @Test("deleting a resolved current v1.5 also cleans the canonical legacy sibling and its verdict")
    func deletingCurrentCleansLegacySibling() throws {
        try Data("current".utf8).write(to: currentURL)
        try Data("legacy".utf8).write(to: legacyURL)
        let outsideDirectory = temporary.url.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        let outsideLegacy = outsideDirectory.appendingPathComponent(legacy.ggufFileName)
        try Data("outside".utf8).write(to: outsideLegacy)

        let store = makeVerdictStore(in: temporary)
        let currentKey = try recordVerdict(at: currentURL, pin: current.pinnedSHA256, in: store)
        let legacyKey = try recordVerdict(at: legacyURL, pin: legacy.pinnedSHA256, in: store)
        let outsideKey = try recordVerdict(at: outsideLegacy, pin: legacy.pinnedSHA256, in: store)

        let resolved = makeResolvedModel(
            choice: .haas, artifact: current, url: currentURL, source: .downloaded
        )
        try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)

        #expect(!FileManager.default.fileExists(atPath: currentURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path), "the recognized legacy sibling is removed")
        #expect(!store.contains(currentKey))
        #expect(!store.contains(legacyKey), "the legacy sibling's verdict is forgotten too")
        #expect(FileManager.default.fileExists(atPath: outsideLegacy.path), "a same-named file outside is never touched")
        #expect(store.contains(outsideKey))
    }

    @Test("deleting current v1.5 forgets a legacy verdict path even when the sibling file is missing")
    func deletingCurrentForgetsMissingLegacyVerdict() throws {
        try Data("current".utf8).write(to: currentURL)
        let store = makeVerdictStore(in: temporary)
        let staleLegacyKey = syntheticKey(for: legacyURL, pin: legacy.pinnedSHA256)
        store.record(staleLegacyKey)

        let resolved = makeResolvedModel(
            choice: .haas, artifact: current, url: currentURL, source: .downloaded
        )
        try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)

        #expect(!FileManager.default.fileExists(atPath: currentURL.path))
        #expect(!store.contains(staleLegacyKey))
    }

    @Test("a failed primary unlink of current v1.5 leaves the legacy sibling and its verdict untouched")
    func failedCurrentUnlinkLeavesLegacyUntouched() throws {
        try Data("legacy".utf8).write(to: legacyURL)
        let store = makeVerdictStore(in: temporary)
        let legacyKey = try recordVerdict(at: legacyURL, pin: legacy.pinnedSHA256, in: store)
        let missingCurrentKey = syntheticKey(for: currentURL, pin: current.pinnedSHA256)
        store.record(missingCurrentKey)

        let resolved = makeResolvedModel(
            choice: .haas, artifact: current, url: currentURL, source: .downloaded
        )
        #expect(throws: (any Error).self) {
            try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)
        }

        #expect(store.contains(missingCurrentKey), "the primary verdict survives a failed unlink")
        #expect(FileManager.default.fileExists(atPath: legacyURL.path), "legacy cleanup never runs after a failed primary unlink")
        #expect(store.contains(legacyKey))
    }

    @Test("deleting choices without legacy artifacts never touches a similarly named sibling")
    func deletingChoiceWithoutLegacyDoesNotCleanSiblings() throws {
        let liteURL = modelsDirectory.appendingPathComponent(ASRModelChoice.lite.currentArtifact.ggufFileName)
        try Data("lite".utf8).write(to: liteURL)
        try Data("legacy".utf8).write(to: legacyURL)
        let store = makeVerdictStore(in: temporary)
        let legacyKey = try recordVerdict(at: legacyURL, pin: legacy.pinnedSHA256, in: store)

        let resolved = makeResolvedModel(
            choice: .lite,
            artifact: ASRModelChoice.lite.currentArtifact,
            url: liteURL,
            source: .downloaded
        )
        try ModelRemoval.remove(resolved, modelsDirectory: modelsDirectory, verdicts: store)

        #expect(!FileManager.default.fileExists(atPath: liteURL.path))
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(store.contains(legacyKey))
    }
}
