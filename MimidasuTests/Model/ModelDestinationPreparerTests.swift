import Foundation
@testable import Mimidasu
import Testing

@Suite("ModelDestinationPreparer", Tier2Trait())
struct ModelDestinationPreparerTests {
    private let temporary: TemporaryDirectory

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-preflight")
    }

    @Test("a missing destination is absent and nothing is created")
    func missingDestinationIsAbsent() async {
        let destination = temporary.fileURL("models").appendingPathComponent("missing.gguf")
        let artifact = makeTinyArtifact(pinning: Data("never-written".utf8))

        let result = await ModelDestinationPreparer.prepare(
            destination: destination, artifact: artifact, verdictStore: makeVerdictStore(in: temporary)
        )

        #expect(result == .absent)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!FileManager.default.fileExists(atPath: destination.deletingLastPathComponent().path))
    }

    @Test("a verified destination is already verified and kept")
    func verifiedDestinationIsKept() async throws {
        let data = Data("already-verified".utf8)
        let destination = try temporary.write(data, named: "verified.gguf")
        let artifact = makeTinyArtifact(pinning: data)
        let store = makeVerdictStore(in: temporary)

        let result = await ModelDestinationPreparer.prepare(
            destination: destination, artifact: artifact, verdictStore: store
        )

        #expect(result == .alreadyVerified)
        #expect(try Data(contentsOf: destination) == data, "the verified file is untouched")
    }

    @Test("a recorded pin-aware verdict answers alreadyVerified without hashing the bytes")
    func recordedVerdictAnswersAlreadyVerified() async throws {
        let fileData = Data("not-the-pinned-bytes".utf8)
        let destination = try temporary.write(fileData, named: "recorded.gguf")
        let artifact = makeTinyArtifact(pinning: Data("different-bytes".utf8))
        let store = makeVerdictStore(in: temporary)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let key = try ModelVerifier.CacheKey(
            pin: artifact.pinnedSHA256,
            path: destination.path,
            size: #require(attributes[.size] as? Int64),
            modified: #require(attributes[.modificationDate] as? Date)
        )
        store.record(key)

        let result = await ModelDestinationPreparer.prepare(
            destination: destination, artifact: artifact, verdictStore: store
        )

        #expect(result == .alreadyVerified)
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("an unverified destination is removed and reported absent without touching siblings")
    func unverifiedDestinationIsRemoved() async throws {
        let destination = try temporary.write(Data("corrupt".utf8), named: "corrupt.gguf")
        let sibling = try temporary.write(Data("sibling".utf8), named: "sibling.gguf")
        let artifact = makeTinyArtifact(pinning: Data("expected".utf8), fileName: "corrupt.gguf")

        let result = await ModelDestinationPreparer.prepare(
            destination: destination, artifact: artifact, verdictStore: makeVerdictStore(in: temporary)
        )

        #expect(result == .absent)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path), "only the destination path is touched")
        #expect(try Data(contentsOf: sibling) == Data("sibling".utf8))
    }

    @Test("a destination verified under a different pin is removed")
    func verifiedUnderDifferentPinIsRemoved() async throws {
        let otherData = Data("other-artifact".utf8)
        let destination = try temporary.write(otherData, named: "reused.gguf")
        let firstArtifact = makeTinyArtifact(pinning: otherData)
        let secondArtifact = makeTinyArtifact(pinning: Data("second-artifact".utf8), fileName: "reused.gguf")
        let store = makeVerdictStore(in: temporary)

        // Record a valid verdict for the first artifact, then ask about the
        // second: the pin is part of verdict identity, so the cached verdict
        // cannot approve these bytes and the file is removed.
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let firstKey = try ModelVerifier.CacheKey(
            pin: firstArtifact.pinnedSHA256,
            path: destination.path,
            size: #require(attributes[.size] as? Int64),
            modified: #require(attributes[.modificationDate] as? Date)
        )
        store.record(firstKey)

        let result = await ModelDestinationPreparer.prepare(
            destination: destination, artifact: secondArtifact, verdictStore: store
        )

        #expect(result == .absent)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
}
