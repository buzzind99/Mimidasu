import Foundation
@testable import Mimidasu
import Testing

@Suite("ModelDisplay", Tier2Trait())
struct ModelDisplayTests {
    private let legacy = ASRModelArtifact.haasV10
    private let current = ASRModelArtifact.haasV15
    private let url = URL(fileURLWithPath: "/tmp/display-model.gguf")

    private func resolved(_ choice: ASRModelChoice, _ artifact: ASRModelArtifact) -> ResolvedASRModel {
        makeResolvedModel(choice: choice, artifact: artifact, url: url, source: .downloaded)
    }

    @Test("modelName names the current target when nothing is resolved")
    func modelNameWithoutResolutionNamesCurrentTarget() {
        #expect(ModelDisplay.modelName(for: .lite, resolved: nil) == "SenseVoice-Small")
        #expect(ModelDisplay.modelName(for: .haas, resolved: nil) == "Haas-ja-v1.5")
        #expect(ModelDisplay.modelName(for: .full, resolved: nil) == "FunASR-Nano-2512")
    }

    @Test("modelName names the resolved artifact")
    func modelNameUsesResolvedArtifact() {
        #expect(ModelDisplay.modelName(for: .haas, resolved: resolved(.haas, legacy)) == "Haas-ja-v1.0")
        #expect(ModelDisplay.modelName(for: .haas, resolved: resolved(.haas, current)) == "Haas-ja-v1.5")
        #expect(ModelDisplay.modelName(for: .lite, resolved: resolved(.lite, .senseVoiceSmall)) == "SenseVoice-Small")
        #expect(ModelDisplay.modelName(for: .full, resolved: resolved(.full, .funASRNano2512)) == "FunASR-Nano-2512")
    }

    @Test("installing pins the version-change arrow regardless of resolution or offer")
    func settingsSubtitleInstallingPinsArrow() {
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: nil, isInstalling: true, updateOffered: false
            ) == "Haas-ja-v1.0 → v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, legacy), isInstalling: true, updateOffered: false
            ) == "Haas-ja-v1.0 → v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, current), isInstalling: true, updateOffered: false
            ) == "Haas-ja-v1.0 → v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, legacy), isInstalling: true, updateOffered: true
            ) == "Haas-ja-v1.0 → v1.5"
        )
    }

    @Test("installing on a choice without legacy artifacts uses its current name")
    func settingsSubtitleInstallingWithoutLegacy() {
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .lite, resolved: nil, isInstalling: true, updateOffered: false
            ) == "SenseVoice-Small → v1.0"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .full, resolved: nil, isInstalling: true, updateOffered: false
            ) == "FunASR-Nano-2512 → v1.0"
        )
    }

    @Test("an offered update shows the resolved name arrow to the current version")
    func settingsSubtitleOfferedUpdateShowsArrow() {
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, legacy), isInstalling: false, updateOffered: true
            ) == "Haas-ja-v1.0 → v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, current), isInstalling: false, updateOffered: true
            ) == "Haas-ja-v1.5 → v1.5"
        )
    }

    @Test("otherwise the subtitle is the resolved or current model name")
    func settingsSubtitleFallsBackToModelName() {
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, legacy), isInstalling: false, updateOffered: false
            ) == "Haas-ja-v1.0"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: resolved(.haas, current), isInstalling: false, updateOffered: false
            ) == "Haas-ja-v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: nil, isInstalling: false, updateOffered: false
            ) == "Haas-ja-v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .haas, resolved: nil, isInstalling: false, updateOffered: true
            ) == "Haas-ja-v1.5"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .lite, resolved: nil, isInstalling: false, updateOffered: false
            ) == "SenseVoice-Small"
        )
        #expect(
            ModelDisplay.settingsSubtitle(
                for: .full, resolved: resolved(.full, .funASRNano2512), isInstalling: false, updateOffered: false
            ) == "FunASR-Nano-2512"
        )
    }

    @Test("showsUpdateArrow mirrors the settings subtitle arrow form")
    func showsUpdateArrowMirrorsSubtitle() {
        // Installing pins the arrow regardless of resolution or offer.
        #expect(ModelDisplay.showsUpdateArrow(
            resolved: nil, isInstalling: true, updateOffered: false
        ))
        #expect(ModelDisplay.showsUpdateArrow(
            resolved: resolved(.haas, current), isInstalling: true, updateOffered: false
        ))
        // An offered update over a resolved model shows it.
        #expect(ModelDisplay.showsUpdateArrow(
            resolved: resolved(.haas, legacy), isInstalling: false, updateOffered: true
        ))
        // An offer with nothing resolved, or no offer, falls back to the name.
        #expect(!ModelDisplay.showsUpdateArrow(
            resolved: nil, isInstalling: false, updateOffered: true
        ))
        #expect(!ModelDisplay.showsUpdateArrow(
            resolved: resolved(.haas, legacy), isInstalling: false, updateOffered: false
        ))
        #expect(!ModelDisplay.showsUpdateArrow(
            resolved: nil, isInstalling: false, updateOffered: false
        ))
    }

    @Test("settingsSubtitleParts splits only the arrow suffix from the name")
    func settingsSubtitlePartsSplit() {
        let installing = ModelDisplay.settingsSubtitleParts(
            for: .haas, resolved: nil, isInstalling: true, updateOffered: false
        )
        #expect(installing.prefix == "Haas-ja-v1.0")
        #expect(installing.updateArrowSuffix == " → v1.5")
        let offered = ModelDisplay.settingsSubtitleParts(
            for: .haas, resolved: resolved(.haas, legacy), isInstalling: false, updateOffered: true
        )
        #expect(offered.prefix == "Haas-ja-v1.0")
        #expect(offered.updateArrowSuffix == " → v1.5")
        let plain = ModelDisplay.settingsSubtitleParts(
            for: .haas, resolved: resolved(.haas, current), isInstalling: false, updateOffered: false
        )
        #expect(plain.prefix == "Haas-ja-v1.5")
        #expect(plain.updateArrowSuffix == nil)
        let unresolvedOffer = ModelDisplay.settingsSubtitleParts(
            for: .haas, resolved: nil, isInstalling: false, updateOffered: true
        )
        #expect(unresolvedOffer.prefix == "Haas-ja-v1.5")
        #expect(unresolvedOffer.updateArrowSuffix == nil)
    }
}
