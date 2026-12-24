import Foundation
@testable import Mimidasu
import Testing

@Suite("ModelUpdatePolicy", Tier2Trait())
struct ModelUpdatePolicyTests {
    private let temporary: TemporaryDirectory
    private let modelsDirectory: URL
    private let legacy = ASRModelArtifact.haasV10
    private let current = ASRModelArtifact.haasV15

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-update-policy")
        modelsDirectory = temporary.url.appendingPathComponent("models", isDirectory: true)
    }

    private var legacyURL: URL {
        modelsDirectory.appendingPathComponent(legacy.ggufFileName)
    }

    private func resolvedLegacy(
        source: ResolvedASRModel.Source = .downloaded,
        url: URL? = nil,
        choice: ASRModelChoice = .haas,
        artifact: ASRModelArtifact? = nil
    ) -> ResolvedASRModel {
        makeResolvedModel(
            choice: choice,
            artifact: artifact ?? legacy,
            url: url ?? legacyURL,
            source: source
        )
    }

    private func offered(
        _ resolved: ResolvedASRModel?,
        choice: ASRModelChoice = .haas,
        settled: Bool = true,
        checking: Bool = false,
        retirement: ModelLegacyRetirement? = nil
    ) -> Bool {
        ModelUpdatePolicy.isUpdateOffered(
            choice: choice,
            resolved: resolved,
            modelsDirectory: modelsDirectory,
            hasSettledAvailability: settled,
            isChecking: checking,
            retirement: retirement ?? makeRetirement()
        )
    }

    @Test("an update is offered for a settled, app-owned verified legacy download")
    func offeredForSettledAppOwnedLegacy() {
        #expect(offered(resolvedLegacy()))
        #expect(offered(resolvedLegacy(), retirement: makeRetirement()))
    }

    @Test("no update is offered before availability settles or while checking")
    func notOfferedWhileUnsettledOrChecking() {
        #expect(!offered(resolvedLegacy(), settled: false, checking: false))
        #expect(!offered(resolvedLegacy(), settled: true, checking: true))
        #expect(!offered(resolvedLegacy(), settled: false, checking: true))
    }

    @Test("no update is offered without a resolved model")
    func notOfferedWithoutResolvedModel() {
        #expect(!offered(nil))
        #expect(!offered(nil, settled: false))
    }

    @Test("only legacy artifacts of a choice with legacy artifacts can offer an update")
    func notOfferedForCurrentOrLegacylessChoices() {
        let resolvedCurrent = makeResolvedModel(
            choice: .haas,
            artifact: current,
            url: modelsDirectory.appendingPathComponent(current.ggufFileName),
            source: .downloaded
        )
        #expect(!offered(resolvedCurrent))

        let resolvedLite = makeResolvedModel(
            choice: .lite,
            artifact: .senseVoiceSmall,
            url: modelsDirectory.appendingPathComponent(ASRModelChoice.lite.currentArtifact.ggufFileName),
            source: .downloaded
        )
        #expect(!offered(resolvedLite, choice: .lite))

        let resolvedFull = makeResolvedModel(
            choice: .full,
            artifact: .funASRNano2512,
            url: modelsDirectory.appendingPathComponent(ASRModelChoice.full.currentArtifact.ggufFileName),
            source: .downloaded
        )
        #expect(!offered(resolvedFull, choice: .full))

        // A legacy-shaped artifact under a choice without legacy artifacts.
        #expect(!offered(resolvedLegacy(choice: .lite), choice: .lite))
        #expect(!offered(resolvedLegacy(choice: .full), choice: .full))
    }

    @Test("only the app-owned downloaded source offers an update")
    func notOfferedForNonAppOwnedSources() {
        #expect(!offered(resolvedLegacy(source: .bundled)))
        #expect(!offered(resolvedLegacy(source: .debugCheckout)))
    }

    @Test("the resolved URL must sit directly inside the app models directory")
    func notOfferedForURLOutsideModelsDirectory() {
        let nested = modelsDirectory
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent(legacy.ggufFileName)
        let sibling = temporary.url.appendingPathComponent(legacy.ggufFileName)
        #expect(!offered(resolvedLegacy(url: nested)))
        #expect(!offered(resolvedLegacy(url: sibling)))
    }

    @Test("a retired legacy artifact never offers an update again")
    func notOfferedWhenRetired() {
        let retirement = makeRetirement()
        retirement.retire(legacy, for: .haas)

        #expect(!offered(resolvedLegacy(), retirement: retirement))
    }

    @Test("a resolution whose choice differs from the queried choice does not offer an update")
    func notOfferedWhenResolvedChoiceDiffers() {
        #expect(!offered(resolvedLegacy(choice: .lite), choice: .haas))
    }

    @Test("the default retirement store is consulted for non-legacy resolutions")
    func defaultRetirementStoreIsConsulted() {
        let resolvedCurrent = makeResolvedModel(
            choice: .haas,
            artifact: current,
            url: modelsDirectory.appendingPathComponent(current.ggufFileName),
            source: .downloaded
        )

        #expect(
            !ModelUpdatePolicy.isUpdateOffered(
                choice: .haas,
                resolved: resolvedCurrent,
                modelsDirectory: modelsDirectory,
                hasSettledAvailability: true,
                isChecking: false
            )
        )
    }
}
