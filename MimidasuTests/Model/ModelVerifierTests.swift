import Foundation
@testable import Mimidasu
import Testing

/// Tests `ModelVerifier` against pinned SHA-256 digests and the pin-aware
/// `VerdictStore`: positive verdicts keyed by (pin, path, size, mtime),
/// versioned persisted JSON, in-memory digest-mismatch rejection memory, and
/// read-only behaviour. Tiny files are verified through artifacts whose pin is
/// computed from the test bytes; the cache and read-error tests need no large
/// fixture, while the repo-clone tests stay `.enabled(if:)`-gated.
@Suite("ModelVerifier", Tier1Trait())
struct ModelVerifierTests {

    private let temporary: TemporaryDirectory

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-verify")
    }

    /// The cache key for a file at its current size and modification date.
    private func cacheKey(
        for file: URL, pin: String = ASRModelChoice.lite.currentArtifact.pinnedSHA256
    ) throws -> ModelVerifier.CacheKey {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try ModelVerifier.CacheKey(
            pin: pin,
            path: file.path,
            size: #require(attributes[.size] as? Int64),
            modified: #require(attributes[.modificationDate] as? Date)
        )
    }

    private func fileAttributes(_ file: URL) throws -> (size: Int64, modified: Date) {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = try #require(attributes[.size] as? Int64)
        let modified = try #require(attributes[.modificationDate] as? Date)
        return (size: size, modified: modified)
    }

    private func persistedJSON(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func persistedEntries(at url: URL) throws -> [[String: Any]] {
        try #require(try persistedJSON(at: url)["entries"] as? [[String: Any]])
    }

    private struct LegacyEntry: Codable {
        let size: Int64
        let mtime: Date
    }
}

extension ModelVerifierTests {

    // MARK: - isVerified

    @Test("a missing file is not verified")
    func missingFileIsUnverified() {
        let url = temporary.fileURL("missing-\(UUID().uuidString).gguf")

        #expect(!makeVerdictStore(in: temporary).isVerified(url, for: .lite))
    }

    @Test("verify on a missing file reports a read failure with the cause")
    func verifyMissingFileThrowsReadFailure() throws {
        let url = temporary.fileURL("missing-verify-\(UUID().uuidString).gguf")

        let error = #expect(throws: ModelVerifier.VerificationError.self) {
            try ModelVerifier.verify(url, for: .lite)
        }
        let failure = try #require(error)

        #expect(failure.message.contains("could not be read"))
        #expect(!failure.isDigestMismatch, "a read failure is not a digest mismatch")
    }

    @Test("a file that mismatches the pinned digest is not verified", Tier0Trait())
    func mismatchedDigestIsUnverified() throws {
        let file = try temporary.write(Data([0x00, 0x01, 0x02]), named: "mismatch.gguf")

        #expect(!makeVerdictStore(in: temporary).isVerified(file, for: .lite))
    }

    @Test("a tiny pinned file verifies against its computed digest")
    func tinyPinnedFileVerifies() throws {
        let data = Data("verified-bytes".utf8)
        let file = try temporary.write(data, named: "tiny.gguf")
        let artifact = makeTinyArtifact(pinning: data)

        try ModelVerifier.verify(file, for: artifact)
        #expect(makeVerdictStore(in: temporary).isVerified(file, for: artifact))
    }

    @Test("a mismatching file records no persisted verdict")
    func mismatchRecordsNoVerdict() throws {
        let file = try temporary.write(Data([0x00, 0x01, 0x02]), named: "mismatch-persist.gguf")
        let store = makeVerdictStore(in: temporary)

        #expect(!store.isVerified(file, for: .lite))

        // Only positive verdicts are recorded: the store file is never created.
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    /// A same-size content mutation bumps the file's mtime, so the (pin,
    /// path, size, mtime) key no longer matches the recorded verdict and a
    /// re-hash runs, catching the corruption.
    @Test(
        "a size or mtime change invalidates the verdict and forces a re-hash",
        .enabled(if: TestEnvironment.repoDevModelInstalled)
    )
    func sizeOrMtimeChangeForcesRehash() throws {
        let file = try #require(try ModelTestFixtures.cloneRepoModel())
        let store = makeVerdictStore(in: temporary)
        #expect(
            store.isVerified(file, for: .lite),
            "first call hashes and caches the verdict"
        )

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data([0x5A])) // mutate content, same size — mtime changes

        #expect(
            !store.isVerified(file, for: .lite),
            "same-size mutation changes the mtime, forcing a re-hash"
        )
    }

    /// A persisted verdict must be trusted by a fresh store (simulated
    /// relaunch) without a re-hash. Observable because the content is
    /// corrupted before the relaunch: a re-hash would mismatch, so `true`
    /// can only come from the persisted record.
    @Test(
        "a persisted verdict survives a relaunch without re-hashing",
        .enabled(if: TestEnvironment.repoDevModelInstalled)
    )
    func persistedVerdictSurvivesRelaunch() throws {
        let file = try #require(try ModelTestFixtures.cloneRepoModel())
        let store = makeVerdictStore(in: temporary)
        #expect(store.isVerified(file, for: .lite), "first launch hashes and records")

        let recordedMtime = try fileAttributes(file).modified
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([0x5A])) // corrupt content, same size
        try handle.close()
        // Restore the recorded mtime so the persisted key still matches —
        // the known residual risk of a `cp -p` replacement.
        try FileManager.default.setAttributes([.modificationDate: recordedMtime], ofItemAtPath: file.path)

        let relaunched = ModelVerifier.VerdictStore(url: store.url)
        #expect(
            relaunched.isVerified(file, for: .lite),
            "fresh store (relaunch) trusts the persisted verdict"
        )
    }

    // MARK: - Pin identity

    @Test("a positive verdict is keyed by its pin and never answers another pin")
    func positiveVerdictIsPinKeyed() throws {
        let matching = Data("pin-matching".utf8)
        let file = try temporary.write(matching, named: "pinned.gguf")
        let matchingArtifact = makeTinyArtifact(pinning: matching)
        let otherArtifact = ASRModelArtifact(
            version: "9.9",
            modelName: "Other",
            modelID: "other-GGUF",
            ggufFileName: "other.gguf",
            revision: "rev",
            pinnedSHA256: String(repeating: "a", count: 64),
            approximateSize: "~1 KB",
            exactBytes: Int64(matching.count)
        )
        let store = makeVerdictStore(in: temporary)

        // A verdict for a different pin at the same path/size/mtime.
        let otherKey = try cacheKey(for: file, pin: otherArtifact.pinnedSHA256)
        store.record(otherKey)
        let matchingKey = try cacheKey(for: file, pin: matchingArtifact.pinnedSHA256)
        #expect(!store.contains(matchingKey), "the other pin's verdict is not this pin's")

        // Verifying against the real pin hashes the bytes (the cached other
        // pin cannot approve them) and records its own verdict.
        #expect(store.isVerified(file, for: matchingArtifact))
        #expect(store.contains(matchingKey))
        #expect(store.contains(otherKey), "the unrelated pin's verdict is untouched")

        // Conversely, a positive verdict under one pin is not trusted under
        // another pin even when the bytes do not match it.
        let cold = makeVerdictStore(in: temporary, name: "cold-verdicts.json")
        cold.record(matchingKey)
        #expect(cold.isVerified(file, for: matchingArtifact), "the recorded pin answers")
        #expect(
            !cold.isVerified(file, for: otherArtifact),
            "a verdict under the good pin cannot approve the other pin's bytes"
        )
        #expect(
            !cold.contains(otherKey),
            "the rejection writes no positive verdict for the other pin"
        )
    }

    @Test("persisted JSON is versioned and round-trips pin, path, size, and mtime")
    func persistedJSONIncludesPin() throws {
        let file = try temporary.write(Data([0x09, 0x08]), named: "roundtrip.gguf")
        let pin = String(repeating: "b", count: 64)
        let key = try cacheKey(for: file, pin: pin)
        let store = makeVerdictStore(in: temporary)
        store.record(key)

        let json = try persistedJSON(at: store.url)
        #expect(json["version"] as? Int == 1)
        let entries = try persistedEntries(at: store.url)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry["pin"] as? String == pin)
        #expect(entry["path"] as? String == file.path)
        #expect((entry["size"] as? NSNumber)?.int64Value == key.size)
        #expect((entry["mtime"] as? NSNumber) != nil)

        let reloaded = ModelVerifier.VerdictStore(url: store.url)
        #expect(reloaded.contains(key), "the pin, path, size, and mtime survive the round-trip")
        #expect(
            !reloaded.contains(
                ModelVerifier.CacheKey(
                    pin: "different-pin", path: key.path, size: key.size, modified: key.modified
                )
            )
        )
    }

    @Test("multiple pins for the same path coexist until the path is forgotten")
    func multiplePinsPerPath() throws {
        let first = try temporary.write(Data([0x01]), named: "one.gguf")
        let second = try temporary.write(Data([0x02, 0x03]), named: "two.gguf")
        let pinA = String(repeating: "a", count: 64)
        let pinB = String(repeating: "b", count: 64)
        let firstA = try cacheKey(for: first, pin: pinA)
        let firstB = try cacheKey(for: first, pin: pinB)
        let secondB = try cacheKey(for: second, pin: pinB)
        let store = makeVerdictStore(in: temporary)
        store.record(firstB)
        store.record(firstA)
        store.record(secondB)

        let reloaded = ModelVerifier.VerdictStore(url: store.url)
        #expect(reloaded.contains(firstA))
        #expect(reloaded.contains(firstB))
        #expect(reloaded.contains(secondB))
        let entries = try persistedEntries(at: store.url)
        #expect(entries.count == 3)

        reloaded.forget(path: first.path)
        #expect(!reloaded.contains(firstA))
        #expect(!reloaded.contains(firstB), "forget drops every pin for the path")
        #expect(reloaded.contains(secondB), "other paths keep their verdicts")
        let afterForget = ModelVerifier.VerdictStore(url: store.url)
        #expect(!afterForget.contains(firstA))
        #expect(!afterForget.contains(firstB))
        #expect(afterForget.contains(secondB))
    }

    @Test("older pin-blind schema entries are ignored, rehashed once, and re-recorded with the pin")
    func oldSchemaIsIgnoredAndRehashed() throws {
        let data = Data("old-schema-bytes".utf8)
        let file = try temporary.write(data, named: "legacy-cache.gguf")
        let artifact = makeTinyArtifact(pinning: data)
        let attributes = try fileAttributes(file)

        // The previous persisted shape: path → (size, mtime), no pin/version.
        let legacy = [file.path: LegacyEntry(size: attributes.size, mtime: attributes.modified)]
        let store = makeVerdictStore(in: temporary)
        try JSONEncoder().encode(legacy).write(to: store.url)

        let pinnedKey = try cacheKey(for: file, pin: artifact.pinnedSHA256)
        #expect(!store.contains(pinnedKey), "a pin-blind entry cannot satisfy a pinned key")

        #expect(store.isVerified(file, for: artifact), "the bytes are rehashed and accepted once")

        let json = try persistedJSON(at: store.url)
        #expect(json["version"] as? Int == 1)
        let reencoded = try #require(json["entries"] as? [[String: Any]])
        #expect(reencoded.contains { entry in entry["pin"] as? String == artifact.pinnedSHA256 })
        let reloaded = ModelVerifier.VerdictStore(url: store.url)
        #expect(reloaded.contains(pinnedKey), "the re-recorded verdict carries the pin")

        // The re-recorded verdict is now trusted without rehashing: corrupt
        // the bytes at the same size/mtime and it still answers from cache.
        try Data(repeating: 0x5A, count: data.count).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: attributes.modified], ofItemAtPath: file.path)
        #expect(reloaded.isVerified(file, for: artifact))
    }

    @Test("an unknown schema version is treated as nothing persisted")
    func unknownSchemaVersionIsIgnored() throws {
        let file = try temporary.write(Data([0x07]), named: "schema.gguf")
        let key = try cacheKey(for: file, pin: String(repeating: "c", count: 64))
        let store = makeVerdictStore(in: temporary)
        let payload: [String: Any] = [
            "version": 99,
            "entries": [[
                "pin": key.pin,
                "path": key.path,
                "size": key.size,
                "mtime": key.modified.timeIntervalSinceReferenceDate
            ]]
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: store.url)

        #expect(!store.contains(key), "entries from an unknown version are ignored")
    }

    // MARK: - Negative rejection memory

    @Test("a digest mismatch is remembered for identical attributes and cleared by forget")
    func mismatchRejectionRememberedUntilForgotten() throws {
        let wrong = Data("AAAA".utf8)
        let right = Data("BBBB".utf8)
        let artifact = makeTinyArtifact(pinning: right, fileName: "reject.gguf")
        let file = try temporary.write(wrong, named: "reject.gguf")
        let original = try fileAttributes(file)
        let store = makeVerdictStore(in: temporary)

        #expect(!store.isVerified(file, for: artifact), "first check hashes and rejects")
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "rejections are never persisted")

        // Swap in the matching bytes with the same size and mtime: the key is
        // identical, so the remembered rejection answers without hashing.
        try right.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: original.modified], ofItemAtPath: file.path)
        #expect(
            !store.isVerified(file, for: artifact),
            "the remembered rejection short-circuits the second hash"
        )

        store.forget(path: file.path)
        #expect(store.isVerified(file, for: artifact), "forget clears the rejection and the bytes now hash true")
        let pinnedKey = try cacheKey(for: file, pin: artifact.pinnedSHA256)
        #expect(store.contains(pinnedKey), "the accepted verdict is recorded")
    }

    @Test("a size or mtime change invalidates a remembered rejection")
    func sizeOrMtimeChangeInvalidatesRejection() throws {
        let wrong = Data("AAAA".utf8)
        let right = Data("BBBB".utf8)
        let artifact = makeTinyArtifact(pinning: right, fileName: "changed.gguf")
        let file = try temporary.write(wrong, named: "changed.gguf")
        let original = try fileAttributes(file)
        let store = makeVerdictStore(in: temporary)

        #expect(!store.isVerified(file, for: artifact))
        try right.write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: original.modified.addingTimeInterval(10)], ofItemAtPath: file.path
        )
        #expect(
            store.isVerified(file, for: artifact),
            "new mtime is a new key, so the mismatch rejection no longer applies"
        )
    }

    @Test("a rejection for stale attributes is pruned when the same pin and path reject a new key")
    func rejectionMemoryStaysBoundedPerPinAndPath() throws {
        let wrong = Data("AAAA".utf8)
        let right = Data("BBBB".utf8)
        let artifact = makeTinyArtifact(pinning: right, fileName: "bounded.gguf")
        let file = try temporary.write(wrong, named: "bounded.gguf")
        let original = try fileAttributes(file)
        let store = makeVerdictStore(in: temporary)

        #expect(!store.isVerified(file, for: artifact), "first attributes hash and reject")
        try FileManager.default.setAttributes(
            [.modificationDate: original.modified.addingTimeInterval(50)], ofItemAtPath: file.path
        )
        #expect(!store.isVerified(file, for: artifact), "the new attributes hash and reject again")

        // Back to the original attributes with the matching bytes: the first
        // rejection was pruned when the new key replaced it, so the bytes are
        // hashed fresh and accepted.
        try right.write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: original.modified], ofItemAtPath: file.path
        )
        #expect(
            store.isVerified(file, for: artifact),
            "the stale rejection was pruned, so the original attributes hash again"
        )
    }

    @Test("a read failure is not remembered as a digest mismatch")
    func readFailureIsNotCachedAsRejection() throws {
        let wrong = Data("CCCC".utf8)
        let right = Data("DDDD".utf8)
        let artifact = makeTinyArtifact(pinning: right, fileName: "unreadable.gguf")
        let file = try temporary.write(wrong, named: "unreadable.gguf")
        let original = try fileAttributes(file)
        let store = makeVerdictStore(in: temporary)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }
        guard !FileManager.default.isReadableFile(atPath: file.path) else {
            Issue.record("test must run as a user for whom mode 000 is unreadable")
            return
        }

        #expect(!store.isVerified(file, for: artifact), "the unreadable file cannot be verified")
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "no verdict or rejection is persisted")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try right.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: original.modified], ofItemAtPath: file.path)
        #expect(
            store.isVerified(file, for: artifact),
            "the later readable check hashes and accepts; the read failure was never cached"
        )
    }

    @Test("recordVerified records live attributes and clears a remembered rejection")
    func recordVerifiedClearsRejection() throws {
        let wrong = Data("AAAA".utf8)
        let right = Data("BBBB".utf8)
        let artifact = makeTinyArtifact(pinning: right, fileName: "recorded.gguf")
        let file = try temporary.write(wrong, named: "recorded.gguf")
        let pinnedKey = try cacheKey(for: file, pin: artifact.pinnedSHA256)
        let store = makeVerdictStore(in: temporary)

        #expect(!store.isVerified(file, for: artifact), "the bytes are cached as a rejection")

        store.recordVerified(file, for: artifact)

        #expect(store.contains(pinnedKey), "recording reads live attributes and persists the positive verdict")
        #expect(store.isVerified(file, for: artifact), "the positive verdict wins over the earlier rejection")
        let reloaded = ModelVerifier.VerdictStore(url: store.url)
        #expect(reloaded.isVerified(file, for: artifact), "a relaunch trusts the recorded positive")
        #expect(reloaded.contains(pinnedKey))
    }

    @Test("recordVerified on a missing file records nothing")
    func recordVerifiedMissingFileRecordsNothing() {
        let missing = temporary.fileURL("never-written.gguf")
        let store = makeVerdictStore(in: temporary)

        store.recordVerified(missing, for: .lite)

        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(!store.isVerified(missing, for: .lite))
    }

    // MARK: - VerdictStore

    /// Store-tier tests run on tiny arbitrary files — recording and matching
    /// need no digest, so no fixture is required.
    @Test("record makes the key visible in a fresh store instance on the same URL")
    func recordedVerdictSurvivesFreshInstance() throws {
        let file = try temporary.write(Data([0x01]), named: "model.gguf")
        let key = try cacheKey(for: file)
        let store = makeVerdictStore(in: temporary)
        #expect(!store.contains(key), "nothing recorded yet")

        store.record(key)

        #expect(
            ModelVerifier.VerdictStore(url: store.url).contains(key),
            "a fresh instance on the same URL loads the persisted record"
        )
    }

    @Test("a mtime or size change invalidates the persisted key")
    func persistedKeyInvalidatedByAttributeChange() throws {
        let file = try temporary.write(Data([0x01]), named: "model.gguf")
        let key = try cacheKey(for: file)
        let store = makeVerdictStore(in: temporary)
        store.record(key)

        #expect(!store.contains(ModelVerifier.CacheKey(
            pin: key.pin, path: key.path, size: key.size + 1, modified: key.modified
        )), "size change invalidates")
        #expect(!store.contains(ModelVerifier.CacheKey(
            pin: key.pin, path: key.path, size: key.size, modified: key.modified.addingTimeInterval(0.001)
        )), "mtime change invalidates")
    }

    /// A persisted hit is promoted to the hot set, and the hot set answers
    /// the next `isVerified` call before the persisted entries are consulted.
    @Test("a hot verdict answers a repeat call without re-consulting the store")
    func hotVerdictShortCircuitsRepeatCall() throws {
        let file = try temporary.write(Data([0x01]), named: "hot.gguf")
        let key = try cacheKey(for: file, pin: ASRModelChoice.lite.currentArtifact.pinnedSHA256)
        let store = makeVerdictStore(in: temporary)
        store.record(key)

        #expect(store.isVerified(file, for: .lite), "the persisted record is trusted without a re-hash")
        #expect(store.isVerified(file, for: .lite), "the promoted hot set answers the repeat call")
    }

    @Test("a corrupt store file degrades to empty", Tier0Trait())
    func corruptStoreDegradesToEmpty() throws {
        let storeURL = temporary.fileURL("corrupt-verdicts.json")
        try Data("not json".utf8).write(to: storeURL)

        let store = ModelVerifier.VerdictStore(url: storeURL)
        let key = ModelVerifier.CacheKey(pin: "pin", path: "/any", size: 1, modified: Date())

        #expect(!store.contains(key), "corrupt store reads as empty, not a crash")
        // The store stays usable: recording after a corrupt load persists.
        store.record(key)
        #expect(ModelVerifier.VerdictStore(url: storeURL).contains(key))
    }

    @Test("cache keys round-trip through microsecond-rounded dates")
    func cacheKeyDateRoundingIsStable() {
        // Sub-microsecond precision must not survive the round-trip: two
        // keys differing only below the microsecond must compare equal.
        let base = Date(timeIntervalSinceReferenceDate: 700_000_000.123_456)
        let rounded = Date(timeIntervalSinceReferenceDate: 700_000_000.123_456_4)

        #expect(
            ModelVerifier.CacheKey(pin: "pin", path: "/m", size: 1, modified: base)
                == ModelVerifier.CacheKey(pin: "pin", path: "/m", size: 1, modified: rounded)
        )
        #expect(
            ModelVerifier.CacheKey(pin: "pin", path: "/m", size: 1, modified: base)
                != ModelVerifier.CacheKey(pin: "other", path: "/m", size: 1, modified: base)
        )
    }

    /// `forget` drops the path from both cache tiers and rewrites the store.
    /// The hot tier is only reachable through a verification hit, so the keys
    /// describe real (tiny) files: the persisted verdict answers first and
    /// promotes the key without re-hashing.
    @Test("forget evicts both tiers and persists the removal")
    func forgetEvictsBothTiersAndPersists() throws {
        let forgottenFile = try temporary.write(Data([0x01, 0x02]), named: "forgotten.gguf")
        let keptFile = try temporary.write(Data([0x01, 0x02, 0x03]), named: "kept.gguf")
        let forgottenKey = try cacheKey(for: forgottenFile)
        let keptKey = try cacheKey(for: keptFile)
        let store = makeVerdictStore(in: temporary)
        store.record(forgottenKey)
        store.record(keptKey)
        #expect(store.isVerified(forgottenFile, for: .lite), "the persisted verdict answers without a re-hash")
        #expect(store.isVerified(keptFile, for: .lite), "the persisted verdict answers without a re-hash")
        store.forget(path: forgottenKey.path)

        #expect(
            !store.isVerified(forgottenFile, for: .lite),
            "the forgotten path no longer verifies from either tier"
        )
        #expect(!store.contains(forgottenKey), "the persisted tier dropped the forgotten path")
        #expect(store.isVerified(keptFile, for: .lite), "the unrelated path still verifies from cache")
        #expect(store.contains(keptKey), "the persisted tier keeps the unrelated path")

        let reloaded = ModelVerifier.VerdictStore(url: store.url)
        #expect(!reloaded.contains(forgottenKey), "the removal was written to disk")
        #expect(reloaded.contains(keptKey), "the surviving verdict is still on disk")
    }

    @Test("forget on an unknown path changes nothing")
    func forgetOnUnknownPathChangesNothing() throws {
        let file = try temporary.write(Data([0x04, 0x05, 0x06, 0x07]), named: "recorded.gguf")
        let key = try cacheKey(for: file)
        let store = makeVerdictStore(in: temporary)
        store.record(key)
        #expect(store.isVerified(file, for: .lite), "the persisted verdict answers without a re-hash")

        store.forget(path: "~/Mimidasu/models/never-recorded.gguf")

        #expect(store.isVerified(file, for: .lite), "the recorded key still verifies without a re-hash")
        #expect(store.contains(key), "the persisted tier still holds the recorded key")
        #expect(
            ModelVerifier.VerdictStore(url: store.url).contains(key),
            "the store file still holds the recorded key"
        )
    }

    @Test("a read-only store reads but never persists, records, or forgets")
    func readOnlyStoreNeverWrites() throws {
        let file = try temporary.write(Data([0x08]), named: "read-only.gguf")
        let key = try cacheKey(for: file)
        let writable = makeVerdictStore(in: temporary)
        writable.record(key)

        let readOnly = ModelVerifier.VerdictStore(url: writable.url, recordsVerdicts: false)
        #expect(readOnly.contains(key), "a read-only store still reads the persisted verdicts")

        let unreported = ModelVerifier.CacheKey(
            pin: "pin", path: "~/Mimidasu/models/never-recorded.gguf", size: 1, modified: Date()
        )
        readOnly.record(unreported)
        readOnly.forget(path: key.path)

        let reloaded = ModelVerifier.VerdictStore(url: writable.url)
        #expect(!reloaded.contains(unreported), "a read-only store never records")
        #expect(reloaded.contains(key), "a read-only store never forgets")

        // A fresh read-only store over an empty URL verifies by hashing but
        // never creates the persisted file or a persisted entry.
        let emptyURL = temporary.fileURL("read-only-fresh.json")
        let freshReadOnly = ModelVerifier.VerdictStore(url: emptyURL, recordsVerdicts: false)
        let data = Data("read-only-bytes".utf8)
        let pinned = try temporary.write(data, named: "read-only-fresh.gguf")
        let artifact = makeTinyArtifact(pinning: data)
        #expect(freshReadOnly.isVerified(pinned, for: artifact), "hash hits return true in memory")
        #expect(freshReadOnly.isVerified(pinned, for: artifact), "the hot positive answers the repeat")
        #expect(!FileManager.default.fileExists(atPath: emptyURL.path), "a read-only store never persists a positive")
        freshReadOnly.recordVerified(pinned, for: artifact)
        #expect(!FileManager.default.fileExists(atPath: emptyURL.path))
        let pinnedKey = try cacheKey(for: pinned, pin: artifact.pinnedSHA256)
        #expect(!freshReadOnly.contains(pinnedKey))
        #expect(!readOnly.contains(unreported), "a read-only store does not hold the unreported key")
    }

    // MARK: - verify

    @Test("verify rejects a mismatching file with the pinned message", Tier0Trait())
    func verifyRejectsMismatch() throws {
        let file = try temporary.write(Data([0xFF]), named: "mismatch-verify.gguf")

        let error = #expect(throws: ModelVerifier.VerificationError.self) {
            try ModelVerifier.verify(file, for: .lite)
        }
        let failure = try #require(error)

        #expect(failure.message == ModelVerifier.checksumMismatchMessage)
        #expect(failure.errorDescription == failure.message)
        #expect(failure.isDigestMismatch, "a hashed mismatch is flagged for rejection memory")
    }

    @Test(
        "verify accepts a digest-matching file",
        .enabled(if: TestEnvironment.repoDevModelInstalled)
    )
    func verifyAcceptsMatch() throws {
        let file = try #require(try ModelTestFixtures.cloneRepoModel())

        try ModelVerifier.verify(file, for: .lite)
    }
}
