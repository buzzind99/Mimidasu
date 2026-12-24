import Foundation
@testable import Mimidasu
import Testing

@Suite("ModelHousekeeping", Tier2Trait())
struct ModelHousekeepingTests {
    private let temporary: TemporaryDirectory
    private let modelsDirectory: URL
    private let legacy = ASRModelArtifact.haasV10
    private let current = ASRModelArtifact.haasV15

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-housekeeping")
        modelsDirectory = temporary.url.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    private var canonicalLegacyURL: URL {
        modelsDirectory.appendingPathComponent(legacy.ggufFileName)
    }

    private func recordVerdict(at url: URL, pin: String, in store: ModelVerifier.VerdictStore) throws -> ModelVerifier.CacheKey {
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
        ModelVerifier.CacheKey(pin: pin, path: url.path, size: 1, modified: Date(timeIntervalSinceReferenceDate: 1000))
    }

    @Test("a retired legacy file is removed and its verdict forgotten")
    func removesRetiredLegacyFile() throws {
        try Data("legacy".utf8).write(to: canonicalLegacyURL)
        let store = makeVerdictStore(in: temporary)
        let key = try recordVerdict(at: canonicalLegacyURL, pin: legacy.pinnedSHA256, in: store)
        let retirement = makeRetirement()
        retirement.retire(legacy, for: .haas)

        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .haas, in: modelsDirectory, retirement: retirement, verdicts: store
        )

        #expect(!FileManager.default.fileExists(atPath: canonicalLegacyURL.path))
        #expect(!store.contains(key), "the canonical legacy path's verdict is forgotten")
        #expect(!ModelVerifier.VerdictStore(url: store.url).contains(key), "the removal is persisted")
    }

    @Test("a non-retired legacy file and its verdict are left alone")
    func leavesNonRetiredLegacyFile() throws {
        try Data("legacy".utf8).write(to: canonicalLegacyURL)
        let store = makeVerdictStore(in: temporary)
        let key = try recordVerdict(at: canonicalLegacyURL, pin: legacy.pinnedSHA256, in: store)

        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .haas, in: modelsDirectory, retirement: makeRetirement(), verdicts: store
        )

        #expect(FileManager.default.fileExists(atPath: canonicalLegacyURL.path))
        #expect(store.contains(key))
    }

    @Test("only canonical legacy paths inside the given models directory are touched")
    func onlyCanonicalLegacyPathsInsideModelsDirectory() throws {
        try Data("legacy".utf8).write(to: canonicalLegacyURL)
        let currentURL = modelsDirectory.appendingPathComponent(current.ggufFileName)
        try Data("current".utf8).write(to: currentURL)

        let outsideDirectory = temporary.url.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        let outsideURL = outsideDirectory.appendingPathComponent(legacy.ggufFileName)
        try Data("outside".utf8).write(to: outsideURL)

        let store = makeVerdictStore(in: temporary)
        let insideLegacyKey = try recordVerdict(at: canonicalLegacyURL, pin: legacy.pinnedSHA256, in: store)
        let outsideKey = try recordVerdict(at: outsideURL, pin: legacy.pinnedSHA256, in: store)
        let currentKey = try recordVerdict(at: currentURL, pin: current.pinnedSHA256, in: store)
        let retirement = makeRetirement()
        retirement.retire(legacy, for: .haas)

        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .haas, in: modelsDirectory, retirement: retirement, verdicts: store
        )

        #expect(!FileManager.default.fileExists(atPath: canonicalLegacyURL.path))
        #expect(!store.contains(insideLegacyKey))
        #expect(FileManager.default.fileExists(atPath: outsideURL.path), "a same-named file outside the directory is never touched")
        #expect(store.contains(outsideKey))
        #expect(FileManager.default.fileExists(atPath: currentURL.path), "the current target is not legacy housekeeping")
        #expect(store.contains(currentKey))
    }

    @Test("a missing legacy file is fine and its stale verdict is still forgotten")
    func missingLegacyStillForgetsVerdict() {
        let store = makeVerdictStore(in: temporary)
        let key = syntheticKey(for: canonicalLegacyURL, pin: legacy.pinnedSHA256)
        store.record(key)
        let retirement = makeRetirement()
        retirement.retire(legacy, for: .haas)

        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .haas, in: modelsDirectory, retirement: retirement, verdicts: store
        )

        #expect(!store.contains(key))
        #expect(!FileManager.default.fileExists(atPath: canonicalLegacyURL.path))
    }

    @Test("choices without legacy artifacts have nothing to housekeep")
    func choicesWithoutLegacyAreUntouched() throws {
        let liteURL = modelsDirectory.appendingPathComponent(ASRModelChoice.lite.currentArtifact.ggufFileName)
        let fullURL = modelsDirectory.appendingPathComponent(ASRModelChoice.full.currentArtifact.ggufFileName)
        try Data("lite".utf8).write(to: liteURL)
        try Data("full".utf8).write(to: fullURL)
        let retirement = makeRetirement()
        retirement.retireLegacyArtifacts(of: .lite)
        retirement.retireLegacyArtifacts(of: .full)

        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .lite, in: modelsDirectory, retirement: retirement, verdicts: makeVerdictStore(in: temporary)
        )
        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .full, in: modelsDirectory, retirement: retirement, verdicts: makeVerdictStore(in: temporary)
        )

        #expect(FileManager.default.fileExists(atPath: liteURL.path))
        #expect(FileManager.default.fileExists(atPath: fullURL.path))
    }

    @Test("a failed unlink is ignored and the verdict path is still forgotten")
    func failedUnlinkIsBestEffort() throws {
        try Data("legacy".utf8).write(to: canonicalLegacyURL)
        let store = makeVerdictStore(in: temporary)
        let key = syntheticKey(for: canonicalLegacyURL, pin: legacy.pinnedSHA256)
        store.record(key)
        let retirement = makeRetirement()
        retirement.retire(legacy, for: .haas)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: modelsDirectory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: modelsDirectory.path)
        }
        guard !FileManager.default.isWritableFile(atPath: modelsDirectory.path) else {
            Issue.record("test must run as a user for whom a read-only directory blocks unlink")
            return
        }

        ModelHousekeeping.removeRetiredLegacyArtifacts(
            of: .haas, in: modelsDirectory, retirement: retirement, verdicts: store
        )

        #expect(FileManager.default.fileExists(atPath: canonicalLegacyURL.path), "the unlink failure is swallowed")
        #expect(!store.contains(key), "the verdict is forgotten regardless of unlink success")
    }
}
