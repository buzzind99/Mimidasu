import Foundation
@testable import Mimidasu
import Testing

@Suite("ModelLegacyRetirement", Tier2Trait())
struct ModelLegacyRetirementTests {
    private let legacy = ASRModelArtifact.haasV10
    private let current = ASRModelArtifact.haasV15

    @Test("a fresh store retires nothing")
    func freshStoreRetiresNothing() {
        let retirement = makeRetirement()

        for choice in ASRModelChoice.allCases {
            for artifact in choice.artifacts {
                #expect(!retirement.isRetired(artifact, for: choice))
            }
        }
    }

    @Test("retire marks only that legacy pin of that choice")
    func retireMarksOnlyThatLegacyPinOfThatChoice() {
        let retirement = makeRetirement()

        retirement.retire(legacy, for: .haas)

        #expect(retirement.isRetired(legacy, for: .haas))
        #expect(!retirement.isRetired(current, for: .haas), "the current v1.5 target is never retired")
        #expect(!retirement.isRetired(legacy, for: .lite), "another choice's store is unaffected")
        #expect(!retirement.isRetired(legacy, for: .full))
        #expect(!retirement.isRetired(.senseVoiceSmall, for: .lite))
        #expect(!retirement.isRetired(.funASRNano2512, for: .full))
    }

    @Test("retiring a current or non-legacy artifact is a no-op")
    func retiringNonLegacyIsNoOp() {
        let retirement = makeRetirement()

        retirement.retire(current, for: .haas)
        retirement.retire(.senseVoiceSmall, for: .lite)
        retirement.retire(legacy, for: .lite)
        retirement.retire(legacy, for: .full)

        #expect(!retirement.isRetired(legacy, for: .haas))
        #expect(!retirement.isRetired(current, for: .haas))
        #expect(!retirement.isRetired(.senseVoiceSmall, for: .lite))
        #expect(!retirement.isRetired(.funASRNano2512, for: .full))
    }

    @Test("retireLegacyArtifacts is idempotent and only records choices with legacy artifacts")
    func retireLegacyArtifactsIsIdempotentAndScoped() {
        let defaults = makeIsolatedDefaults("ModelLegacyRetirement")
        let retirement = ModelLegacyRetirement(defaults: defaults)

        retirement.retireLegacyArtifacts(of: .haas)
        #expect(retirement.isRetired(legacy, for: .haas))
        #expect(!retirement.isRetired(current, for: .haas))
        let firstPayload = defaults.data(forKey: ModelLegacyRetirement.defaultsKey)

        retirement.retireLegacyArtifacts(of: .haas)
        #expect(retirement.isRetired(legacy, for: .haas))
        #expect(defaults.data(forKey: ModelLegacyRetirement.defaultsKey) == firstPayload, "repeat is a no-op")

        retirement.retireLegacyArtifacts(of: .lite)
        retirement.retireLegacyArtifacts(of: .full)
        #expect(!retirement.isRetired(.senseVoiceSmall, for: .lite))
        #expect(!retirement.isRetired(.funASRNano2512, for: .full))
        #expect(defaults.data(forKey: ModelLegacyRetirement.defaultsKey) == firstPayload)
    }

    @Test("the marker persists for a new instance on the same defaults")
    func persistsAcrossInstances() {
        let defaults = makeIsolatedDefaults("ModelLegacyRetirement")
        let first = ModelLegacyRetirement(defaults: defaults)
        first.retire(legacy, for: .haas)

        let second = ModelLegacyRetirement(defaults: defaults)
        #expect(second.isRetired(legacy, for: .haas))

        let bulkDefaults = makeIsolatedDefaults("ModelLegacyRetirementBulk")
        let bulk = ModelLegacyRetirement(defaults: bulkDefaults)
        bulk.retireLegacyArtifacts(of: .haas)
        #expect(ModelLegacyRetirement(defaults: bulkDefaults).isRetired(legacy, for: .haas))
    }

    @Test("the persisted payload is versioned and carries the sorted retired pins")
    func payloadIsVersioned() throws {
        let defaults = makeIsolatedDefaults("ModelLegacyRetirement")
        let retirement = ModelLegacyRetirement(defaults: defaults)

        retirement.retire(legacy, for: .haas)

        let data = try #require(defaults.data(forKey: ModelLegacyRetirement.defaultsKey))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["version"] as? Int == 1)
        #expect(json["retired"] as? [String] == [legacy.pinnedSHA256])
    }

    @Test("missing, corrupt, unknown-version, or non-data payloads mean nothing is retired")
    func unknownPayloadsMeanNothingRetired() throws {
        let legacyPin = legacy.pinnedSHA256

        let missing = makeIsolatedDefaults("ModelLegacyRetirement")
        #expect(!ModelLegacyRetirement(defaults: missing).isRetired(legacy, for: .haas))

        let corrupt = makeIsolatedDefaults("ModelLegacyRetirement")
        corrupt.set(Data("not json".utf8), forKey: ModelLegacyRetirement.defaultsKey)
        #expect(!ModelLegacyRetirement(defaults: corrupt).isRetired(legacy, for: .haas))

        let wrongVersion = makeIsolatedDefaults("ModelLegacyRetirement")
        let wrongVersionPayload: [String: Any] = ["version": 2, "retired": [legacyPin]]
        let wrongVersionData = try JSONSerialization.data(withJSONObject: wrongVersionPayload)
        wrongVersion.set(wrongVersionData, forKey: ModelLegacyRetirement.defaultsKey)
        #expect(!ModelLegacyRetirement(defaults: wrongVersion).isRetired(legacy, for: .haas))

        let wrongShape = makeIsolatedDefaults("ModelLegacyRetirement")
        wrongShape.set(Data("{}".utf8), forKey: ModelLegacyRetirement.defaultsKey)
        #expect(!ModelLegacyRetirement(defaults: wrongShape).isRetired(legacy, for: .haas))

        let stringPayload = makeIsolatedDefaults("ModelLegacyRetirement")
        stringPayload.set("not data", forKey: ModelLegacyRetirement.defaultsKey)
        #expect(!ModelLegacyRetirement(defaults: stringPayload).isRetired(legacy, for: .haas))

        let unrelatedPin = makeIsolatedDefaults("ModelLegacyRetirement")
        let unrelatedPayload: [String: Any] = [
            "version": 1,
            "retired": [String(repeating: "f", count: 64)]
        ]
        let unrelatedData = try JSONSerialization.data(withJSONObject: unrelatedPayload)
        unrelatedPin.set(unrelatedData, forKey: ModelLegacyRetirement.defaultsKey)
        #expect(!ModelLegacyRetirement(defaults: unrelatedPin).isRetired(legacy, for: .haas))

        let valid = makeIsolatedDefaults("ModelLegacyRetirement")
        let validPayload: [String: Any] = ["version": 1, "retired": [legacyPin]]
        let validData = try JSONSerialization.data(withJSONObject: validPayload)
        valid.set(validData, forKey: ModelLegacyRetirement.defaultsKey)
        #expect(ModelLegacyRetirement(defaults: valid).isRetired(legacy, for: .haas))
    }

    @Test("resetForTesting clears the persisted marker")
    func resetClearsMarker() {
        let defaults = makeIsolatedDefaults("ModelLegacyRetirement")
        let retirement = ModelLegacyRetirement(defaults: defaults)
        retirement.retireLegacyArtifacts(of: .haas)
        #expect(retirement.isRetired(legacy, for: .haas))

        retirement.resetForTesting()
        #expect(!retirement.isRetired(legacy, for: .haas))
        #expect(defaults.data(forKey: ModelLegacyRetirement.defaultsKey) == nil)
        #expect(!ModelLegacyRetirement(defaults: defaults).isRetired(legacy, for: .haas))

        retirement.resetForTesting()
        #expect(!retirement.isRetired(legacy, for: .haas))
    }

    @Test("the shared store answers non-legacy queries without writing")
    func sharedStoreAnswersNonLegacyQueries() {
        let shared = ModelLegacyRetirement.shared

        #expect(!shared.isRetired(.senseVoiceSmall, for: .lite))
        #expect(!shared.isRetired(current, for: .haas))
    }

    @Test("retire and read work off the main actor")
    func offMainRetireAndRead() async {
        let retirement = makeRetirement()
        let legacy = ASRModelArtifact.haasV10

        await Task.detached {
            retirement.retire(legacy, for: .haas)
        }.value

        let retired = await Task.detached {
            retirement.isRetired(legacy, for: .haas)
        }.value
        #expect(retired)
    }
}
