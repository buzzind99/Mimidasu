import Foundation
@testable import Mimidasu
import Testing

@Suite("ASRModelChoice", Tier2Trait())
struct ASRModelChoiceTests {
    private let v15 = ASRModelArtifact(
        version: "1.5",
        modelName: "Haas-ja-v1.5",
        modelID: "Haas-ja-v1.5-GGUF",
        ggufFileName: "haas-ja-v1.5-q8_0.gguf",
        revision: "1b39a6ee9d942bb83f61fb3ef2b1a60cc0068005",
        pinnedSHA256: "f28ef2fb29850a0b9994e7dbfecf180b45a44227f48b065db04d9a5669bb1c55",
        approximateSize: "~650 MB",
        exactBytes: 656_185_632
    )

    private let v10 = ASRModelArtifact(
        version: "1.0",
        modelName: "Haas-ja-v1.0",
        modelID: "Haas-ja-v1.0-GGUF",
        ggufFileName: "haas-ja-v1.0-q8_0.gguf",
        revision: "607fa1450398d589643fbb0e8bb1d0424af68d11",
        pinnedSHA256: "630fb47ac99d5111b0f99a7488857405611f05d7acae0fb2ceba4847ae1f9a2c",
        approximateSize: "~650 MB",
        exactBytes: 656_182_656
    )

    @Test("every choice exposes complete display and download metadata")
    func metadataPerChoice() {
        for choice in ASRModelChoice.allCases {
            let artifact = choice.currentArtifact
            #expect(choice.id == choice.rawValue)
            #expect(!choice.displayName.isEmpty)
            #expect(!choice.blurb.isEmpty)
            #expect(!artifact.modelName.isEmpty)
            #expect(!artifact.modelID.isEmpty)
            #expect(!artifact.ggufFileName.isEmpty)
            #expect(!artifact.revision.isEmpty)
            #expect(!artifact.approximateSize.isEmpty)
            #expect(artifact.pinnedSHA256.count == 64)
            #expect(
                artifact.pinnedSHA256.allSatisfy { char in
                    char.isHexDigit && !char.isUppercase
                }
            )
            #expect(artifact.downloadURL.absoluteString.contains(artifact.modelID))
            #expect(artifact.downloadURL.absoluteString.hasSuffix("/\(artifact.ggufFileName)"))
        }

        let current = ASRModelChoice.allCases.map(\.currentArtifact)
        #expect(Set(ASRModelChoice.allCases.map(\.displayName)).count == ASRModelChoice.allCases.count)
        #expect(Set(current.map(\.modelName)).count == ASRModelChoice.allCases.count)
        #expect(Set(current.map(\.approximateSize)).count == ASRModelChoice.allCases.count)
        #expect(Set(ASRModelChoice.allCases.map(\.blurb)).count == ASRModelChoice.allCases.count)
        #expect(Set(current.map(\.ggufFileName)).count == ASRModelChoice.allCases.count)
        #expect(Set(current.map(\.modelID)).count == ASRModelChoice.allCases.count)
        #expect(Set(current.map(\.downloadURL)).count == ASRModelChoice.allCases.count)
        #expect(Set(current.map(\.pinnedSHA256)).count == ASRModelChoice.allCases.count)
    }

    @Test("the three choices read as Lite, Balanced and Full in order")
    func displayNamesAndOrder() {
        #expect(ASRModelChoice.lite.displayName == "Lite")
        #expect(ASRModelChoice.haas.displayName == "Balanced")
        #expect(ASRModelChoice.full.displayName == "Full")
        #expect(ASRModelChoice.allCases == [.lite, .haas, .full])
    }

    @Test("Haas targets the v1.5 q8_0 artifact exactly")
    func haasCurrentTarget() {
        let choice = ASRModelChoice.haas
        let artifact = choice.currentArtifact

        #expect(artifact == v15)
        #expect(artifact.version == "1.5")
        #expect(artifact.modelName == "Haas-ja-v1.5")
        #expect(artifact.modelID == "Haas-ja-v1.5-GGUF")
        #expect(artifact.ggufFileName == "haas-ja-v1.5-q8_0.gguf")
        #expect(artifact.revision == "1b39a6ee9d942bb83f61fb3ef2b1a60cc0068005")
        #expect(
            artifact.pinnedSHA256
                == "f28ef2fb29850a0b9994e7dbfecf180b45a44227f48b065db04d9a5669bb1c55"
        )
        #expect(artifact.exactBytes == 656_185_632)
        #expect(artifact.approximateSize == "~650 MB")
        #expect(
            artifact.downloadURL.absoluteString
                == "https://huggingface.co/cstr/Haas-ja-v1.5-GGUF/resolve/"
                + "1b39a6ee9d942bb83f61fb3ef2b1a60cc0068005/haas-ja-v1.5-q8_0.gguf"
        )

        // Forwarding properties describe the current target.
        #expect(choice.ggufFileName == artifact.ggufFileName)
        #expect(choice.modelID == artifact.modelID)
        #expect(choice.revision == artifact.revision)
        #expect(choice.pinnedSHA256 == artifact.pinnedSHA256)
        #expect(choice.downloadURL == artifact.downloadURL)
        #expect(choice.approximateSize == artifact.approximateSize)
    }

    @Test("Haas recognises v1.0 as its legacy artifact with the old fingerprint")
    func haasLegacyArtifact() {
        let choice = ASRModelChoice.haas

        #expect(choice.legacyArtifacts == [v10])
        let artifact = v10
        #expect(artifact.version == "1.0")
        #expect(artifact.modelName == "Haas-ja-v1.0")
        #expect(artifact.modelID == "Haas-ja-v1.0-GGUF")
        #expect(artifact.ggufFileName == "haas-ja-v1.0-q8_0.gguf")
        #expect(artifact.revision == "607fa1450398d589643fbb0e8bb1d0424af68d11")
        #expect(
            artifact.pinnedSHA256
                == "630fb47ac99d5111b0f99a7488857405611f05d7acae0fb2ceba4847ae1f9a2c"
        )
        #expect(artifact.exactBytes == 656_182_656)
        #expect(artifact.approximateSize == "~650 MB")
        #expect(
            artifact.downloadURL.absoluteString
                == "https://huggingface.co/cstr/Haas-ja-v1.0-GGUF/resolve/"
                + "607fa1450398d589643fbb0e8bb1d0424af68d11/haas-ja-v1.0-q8_0.gguf"
        )
    }

    @Test("artifacts are the current target followed by legacy newest-first")
    func artifactOrder() {
        #expect(ASRModelChoice.haas.artifacts == [v15, v10])
        #expect(ASRModelChoice.haas.artifacts.first == ASRModelChoice.haas.currentArtifact)

        for choice in [ASRModelChoice.lite, .full] {
            #expect(choice.legacyArtifacts.isEmpty)
            #expect(choice.artifacts == [choice.currentArtifact])
        }
    }

    @Test("Lite and Full are unchanged and carry no legacy artifacts")
    func liteAndFullUnchanged() {
        let lite = ASRModelChoice.lite.currentArtifact
        #expect(lite.version == "1.0")
        #expect(lite.modelName == "SenseVoice-Small")
        #expect(lite.modelID == "sensevoice-small-GGUF")
        #expect(lite.ggufFileName == "sensevoice-small-q8_0.gguf")
        #expect(lite.revision == "e1ad67de9d05137a6a0b02beba1fd66e28df6ae4")
        #expect(
            lite.pinnedSHA256
                == "6b84003db9da214c129bcdbb1c471d25b211775a905aecb253dd23aebf18b7f4"
        )
        #expect(lite.approximateSize == "~250 MB")
        #expect(lite.exactBytes == nil)
        #expect(
            lite.downloadURL.absoluteString
                == "https://huggingface.co/cstr/sensevoice-small-GGUF/resolve/"
                + "e1ad67de9d05137a6a0b02beba1fd66e28df6ae4/sensevoice-small-q8_0.gguf"
        )

        let full = ASRModelChoice.full.currentArtifact
        #expect(full.version == "1.0")
        #expect(full.modelName == "FunASR-Nano-2512")
        #expect(full.modelID == "funasr-nano-GGUF")
        #expect(full.ggufFileName == "funasr-nano-2512-q8_0.gguf")
        #expect(full.revision == "5d4346e47c268ba91a332a148a1fd39b766408ac")
        #expect(
            full.pinnedSHA256
                == "dac5e1b95659c0a95b2a1dc60083eb17740454a921ec39f9c24e50b930ca31ab"
        )
        #expect(full.approximateSize == "~1.2 GB")
        #expect(full.exactBytes == nil)
        #expect(
            full.downloadURL.absoluteString
                == "https://huggingface.co/cstr/funasr-nano-GGUF/resolve/"
                + "5d4346e47c268ba91a332a148a1fd39b766408ac/funasr-nano-2512-q8_0.gguf"
        )
    }

    @Test("only Balanced carries a recognised legacy artifact")
    func onlyHaasHasLegacy() {
        #expect(ASRModelChoice.allCases.filter { choice in !choice.legacyArtifacts.isEmpty } == [.haas])
    }

    @Test("raw values stay stable for persisted selections")
    func rawValuesAreStable() {
        #expect(ASRModelChoice(rawValue: "lite") == .lite)
        #expect(ASRModelChoice(rawValue: "haas") == .haas)
        #expect(ASRModelChoice(rawValue: "full") == .full)
    }
}
