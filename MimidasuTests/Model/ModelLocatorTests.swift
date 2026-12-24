import Foundation
@testable import Mimidasu
import Testing

/// Tests `ModelLocator`'s artifact path composition and `resolve(for:)`'s
/// source order — app-owned downloaded files outrank bundled artifacts, which
/// outrank the DEBUG dev checkout — with the current artifact tried before
/// legacy artifacts in every layer. Candidates, existence, verification, and
/// the retirement marker are injected, so no real model location is touched.
@Suite("ModelLocator", Tier2Trait())
struct ModelLocatorTests {

    private let temporary: TemporaryDirectory

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-locator")
    }

    private var modelsDirectory: URL {
        temporary.url.appendingPathComponent("models", isDirectory: true)
    }

    private func downloaded(_ artifact: ASRModelArtifact) -> URL {
        modelsDirectory.appendingPathComponent(artifact.ggufFileName)
    }
}

extension ModelLocatorTests {

    // MARK: - Path composition

    @Test("modelsDirectory composes the Application Support path")
    func modelsDirectoryPath() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

        #expect(ModelLocator.modelsDirectory == base.appendingPathComponent("Mimidasu/models", isDirectory: true))
        #expect(ModelLocator.modelsDirectory.lastPathComponent == "models")
    }

    @Test("downloadedURL composes each artifact's file name inside the models directory")
    func downloadedURLPath() {
        for choice in ASRModelChoice.allCases {
            for artifact in choice.artifacts {
                #expect(
                    ModelLocator.downloadedURL(for: artifact)
                        == ModelLocator.modelsDirectory.appendingPathComponent(artifact.ggufFileName)
                )
                #expect(ModelLocator.downloadedURL(for: artifact).lastPathComponent == artifact.ggufFileName)
                #expect(
                    ModelLocator.downloadedURL(for: artifact).deletingLastPathComponent()
                        == ModelLocator.modelsDirectory,
                    "every artifact lives in the shared models directory"
                )
                #expect(
                    ModelLocator.downloadedURL(for: artifact, in: modelsDirectory)
                        == modelsDirectory.appendingPathComponent(artifact.ggufFileName)
                )
            }
        }
        let artifacts = ASRModelChoice.allCases.flatMap(\.artifacts)
        let downloadedURLs = Set(artifacts.map { artifact in ModelLocator.downloadedURL(for: artifact) })
        #expect(downloadedURLs.count == artifacts.count, "every artifact has a distinct side-by-side path")

        let haas = ASRModelChoice.haas
        #expect(haas.currentArtifact.ggufFileName != haas.legacyArtifacts[0].ggufFileName)
        #expect(
            ModelLocator.downloadedURL(for: haas.currentArtifact)
                != ModelLocator.downloadedURL(for: haas.legacyArtifacts[0])
        )
    }

    @Test("downloadURL points at the HuggingFace model file for each artifact")
    func downloadURLPointsAtHuggingFace() {
        for artifact in ASRModelChoice.allCases.flatMap(\.artifacts) {
            #expect(
                artifact.downloadURL.absoluteString ==
                    "https://huggingface.co/cstr/\(artifact.modelID)/resolve/\(artifact.revision)/\(artifact.ggufFileName)"
            )
        }
    }

    // MARK: - bundledURL

    /// The app bundle ships no model resource; bundling is a packaging concern.
    @Test("bundledURL is nil when the test host bundle ships no model")
    func bundledURLNilInTestHost() {
        for artifact in ASRModelChoice.allCases.flatMap(\.artifacts) {
            #expect(ModelLocator.bundledURL(for: artifact) == nil)
        }
    }

    // MARK: - resolve (real environment)

    @Test(
        "resolve returns the downloaded Lite model when it is verified",
        .enabled(if: ModelVerifier.VerdictStore.sharedReadOnly.isVerified(
            ModelLocator.downloadedURL(for: ASRModelChoice.lite.currentArtifact),
            for: ASRModelChoice.lite.currentArtifact
        ))
    )
    func resolveReturnsVerifiedDownloaded() {
        let resolved = ModelLocator.resolve(for: .lite)

        #expect(resolved?.url == ModelLocator.downloadedURL(for: ASRModelChoice.lite.currentArtifact))
        #expect(resolved?.artifact == ASRModelChoice.lite.currentArtifact)
        #expect(resolved?.source == .downloaded)
    }

    @Test("the default lookup over the real environment returns nil or a verified artifact")
    func defaultResolveIsSelfConsistent() {
        for choice in ASRModelChoice.allCases {
            let resolved = ModelLocator.resolve(for: choice)

            if let resolved {
                #expect(FileManager.default.fileExists(atPath: resolved.url.path))
                #expect(ModelVerifier.VerdictStore.sharedReadOnly.isVerified(resolved.url, for: resolved.artifact))
                #expect(resolved.choice == choice)
                #expect(choice.artifacts.contains(resolved.artifact))
            }
        }
    }

    // MARK: - resolve (injected candidates)

    @Test("a verified app-owned download outranks a verified bundled copy and dev fallback")
    func downloadedOutranksBundledAndDev() {
        let bundledURL = URL(fileURLWithPath: "/tmp/mimidasu-bundled.gguf")
        let devURL = URL(fileURLWithPath: "/tmp/mimidasu-dev.gguf")

        let resolved = ModelLocator.resolve(
            for: .lite,
            bundled: { _ in bundledURL },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in devURL },
            fileExists: { _ in true },
            isVerified: { _, _ in true },
            retirement: makeRetirement()
        )

        #expect(
            resolved == makeResolvedModel(
                choice: .lite, artifact: .senseVoiceSmall, url: downloaded(.senseVoiceSmall), source: .downloaded
            )
        )
        #expect(resolved?.isAppOwned == true)
    }

    @Test("a verified bundled copy wins over the dev fallback when no download verifies")
    func bundledWinsOverDev() {
        let bundledURL = URL(fileURLWithPath: "/tmp/mimidasu-bundled.gguf")
        let devURL = URL(fileURLWithPath: "/tmp/mimidasu-dev.gguf")

        let resolved = ModelLocator.resolve(
            for: .lite,
            bundled: { _ in bundledURL },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in devURL },
            fileExists: { _ in true },
            isVerified: { url, _ in url == bundledURL },
            retirement: makeRetirement()
        )

        #expect(
            resolved == makeResolvedModel(
                choice: .lite, artifact: .senseVoiceSmall, url: bundledURL, source: .bundled
            )
        )
        #expect(resolved?.isAppOwned == false)
    }

    @Test("an unverified download falls through to a verified bundled copy")
    func unverifiedDownloadedFallsThroughToBundled() {
        let bundledURL = URL(fileURLWithPath: "/tmp/mimidasu-bundled.gguf")

        let resolved = ModelLocator.resolve(
            for: .lite,
            bundled: { _ in bundledURL },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { url, _ in url == bundledURL },
            retirement: makeRetirement()
        )

        #expect(resolved?.url == bundledURL)
        #expect(resolved?.source == .bundled)
        #expect(resolved?.artifact == .senseVoiceSmall)
    }

    @Test("the dev checkout is the last-resort source and is never app-owned")
    func devIsLastResort() {
        let devURL = URL(fileURLWithPath: "/tmp/mimidasu-dev/models/model.gguf")

        let resolved = ModelLocator.resolve(
            for: .lite,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in devURL },
            fileExists: { _ in true },
            isVerified: { url, _ in url == devURL },
            retirement: makeRetirement()
        )

        #expect(
            resolved == makeResolvedModel(
                choice: .lite, artifact: .senseVoiceSmall, url: devURL, source: .debugCheckout
            )
        )
        #expect(resolved?.isAppOwned == false)
    }

    @Test("resolve is nil when no candidate exists or verifies")
    func nothingResolves() {
        let resolved = ModelLocator.resolve(
            for: .full,
            bundled: { _ in URL(fileURLWithPath: "/tmp/mimidasu-bundled.gguf") },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in URL(fileURLWithPath: "/tmp/mimidasu-dev.gguf") },
            fileExists: { _ in false },
            isVerified: { _, _ in false },
            retirement: makeRetirement()
        )

        #expect(resolved == nil)
    }

    @Test("a verified candidate that does not exist never resolves")
    func existenceGatesEveryLayer() {
        let resolved = ModelLocator.resolve(
            for: .full,
            bundled: { _ in URL(fileURLWithPath: "/tmp/mimidasu-bundled.gguf") },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in URL(fileURLWithPath: "/tmp/mimidasu-dev.gguf") },
            fileExists: { _ in false },
            isVerified: { _, _ in true },
            retirement: makeRetirement()
        )

        #expect(resolved == nil)
    }

    @Test("resolve composes each choice's current artifact per choice")
    func resolveUsesChoiceArtifacts() {
        let resolvedLite = ModelLocator.resolve(
            for: .lite,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { _, _ in true },
            retirement: makeRetirement()
        )
        let resolvedFull = ModelLocator.resolve(
            for: .full,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { _, _ in true },
            retirement: makeRetirement()
        )

        #expect(resolvedLite?.artifact == ASRModelChoice.lite.currentArtifact)
        #expect(resolvedLite?.url == downloaded(ASRModelChoice.lite.currentArtifact))
        #expect(resolvedFull?.artifact == ASRModelChoice.full.currentArtifact)
        #expect(resolvedFull?.url == downloaded(ASRModelChoice.full.currentArtifact))
    }

    @Test("within a layer the current target is tried before legacy, then bundled, then dev")
    func currentBeforeLegacyAndLayerOrder() {
        let haas = ASRModelChoice.haas
        let current = haas.currentArtifact
        let legacy = haas.legacyArtifacts[0]
        let bundledURL = URL(fileURLWithPath: "/tmp/bundled/models.gguf")
        let devURL = URL(fileURLWithPath: "/tmp/dev/models.gguf")
        var verifiedChecks: [String] = []

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in bundledURL },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in devURL },
            fileExists: { _ in true },
            isVerified: { _, artifact in
                verifiedChecks.append(artifact.ggufFileName)
                return false
            },
            retirement: makeRetirement()
        )

        #expect(resolved == nil)
        #expect(verifiedChecks == [
            current.ggufFileName, legacy.ggufFileName,
            current.ggufFileName, legacy.ggufFileName,
            current.ggufFileName, legacy.ggufFileName
        ])
    }

    @Test("a verified current v1.5 download wins over legacy and reports its own identity")
    func currentV15WinsOverLegacy() {
        let haas = ASRModelChoice.haas
        let legacy = haas.legacyArtifacts[0]
        let current = haas.currentArtifact

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { _, _ in true },
            retirement: makeRetirement()
        )

        #expect(resolved?.artifact == current)
        #expect(resolved?.artifact.modelID == "Haas-ja-v1.5-GGUF")
        #expect(resolved?.url == downloaded(current))
        #expect(resolved?.source == .downloaded)
        #expect(resolved?.artifact != legacy)
    }

    @Test("an app-owned verified legacy v1.0 resolves when v1.5 is missing or unverified")
    func verifiedLegacyResolvesWhenCurrentMissing() {
        let haas = ASRModelChoice.haas
        let legacy = haas.legacyArtifacts[0]
        let currentURL = downloaded(haas.currentArtifact)
        let legacyURL = downloaded(legacy)

        let missingCurrent = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { path in path == legacyURL.path },
            isVerified: { _, _ in true },
            retirement: makeRetirement()
        )
        #expect(missingCurrent?.artifact == legacy)
        #expect(missingCurrent?.url == legacyURL)
        #expect(missingCurrent?.source == .downloaded)
        #expect(missingCurrent?.isAppOwned == true)
        #expect(missingCurrent?.artifact.modelID == "Haas-ja-v1.0-GGUF")

        let corruptCurrent = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { url, _ in url == legacyURL },
            retirement: makeRetirement()
        )
        #expect(corruptCurrent?.artifact == legacy)
        #expect(corruptCurrent?.url == legacyURL)
        #expect(corruptCurrent?.url != currentURL)
    }

    @Test("a corrupt legacy file with no usable current target resolves to nil")
    func corruptLegacyResolvesNil() {
        let haas = ASRModelChoice.haas
        let legacyURL = downloaded(haas.legacyArtifacts[0])

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { path in path == legacyURL.path },
            isVerified: { _, _ in false },
            retirement: makeRetirement()
        )

        #expect(resolved == nil)
    }

    @Test("wrong bytes at the v1.5 path are rejected, never resolved as v1.5")
    func wrongV15BytesRejected() {
        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { _, _ in false },
            retirement: makeRetirement()
        )

        #expect(resolved == nil)
    }

    @Test("a retired legacy pin is skipped in every layer, even if its file verifies")
    func retiredLegacyIsSkipped() {
        let haas = ASRModelChoice.haas
        let legacy = haas.legacyArtifacts[0]
        let defaults = makeIsolatedDefaults("ModelLocatorRetirement")
        let retirement = ModelLegacyRetirement(defaults: defaults)
        retirement.retire(legacy, for: .haas)
        var seenByDownloaded: [String] = []
        var seenByBundled: [String] = []

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { artifact in
                seenByBundled.append(artifact.ggufFileName)
                return downloaded(artifact)
            },
            downloaded: { artifact in
                seenByDownloaded.append(artifact.ggufFileName)
                return downloaded(artifact)
            },
            dev: { artifact in downloaded(artifact) },
            fileExists: { _ in true },
            isVerified: { _, artifact in artifact == legacy },
            // A fresh instance over the same defaults sees the persisted marker.
            retirement: ModelLegacyRetirement(defaults: defaults)
        )

        #expect(resolved == nil, "no layer may resolve the retired legacy artifact")
        #expect(seenByDownloaded == [haas.currentArtifact.ggufFileName])
        #expect(seenByBundled == [haas.currentArtifact.ggufFileName])
    }

    @Test("a dev-checkout v1.5 copy never hides a verified app-owned legacy v1.0")
    func devV15DoesNotHideDownloadedLegacy() {
        let haas = ASRModelChoice.haas
        let legacy = haas.legacyArtifacts[0]
        let legacyDownloaded = downloaded(legacy)
        let devDirectory = temporary.url.appendingPathComponent("dev-models", isDirectory: true)
        let currentDownloaded = downloaded(haas.currentArtifact)
        let currentDev = devDirectory.appendingPathComponent(haas.currentArtifact.ggufFileName)

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { artifact in devDirectory.appendingPathComponent(artifact.ggufFileName) },
            fileExists: { path in
                path == legacyDownloaded.path || path == currentDev.path
            },
            isVerified: { url, _ in
                url == legacyDownloaded || url == currentDev
            },
            retirement: makeRetirement()
        )

        #expect(resolved?.artifact == legacy)
        #expect(resolved?.url == legacyDownloaded)
        #expect(resolved?.source == .downloaded)
        #expect(resolved?.url != currentDev)
        #expect(resolved?.url != currentDownloaded)
    }

    @Test("a dev-only legacy artifact resolves as non-app-owned debug fallback")
    func devOnlyLegacyIsNotAppOwned() {
        let haas = ASRModelChoice.haas
        let legacy = haas.legacyArtifacts[0]
        let devDirectory = temporary.url.appendingPathComponent("dev-models", isDirectory: true)
        let devLegacy = devDirectory.appendingPathComponent(legacy.ggufFileName)

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { _ in nil },
            downloaded: { artifact in downloaded(artifact) },
            dev: { artifact in devDirectory.appendingPathComponent(artifact.ggufFileName) },
            fileExists: { path in path == devLegacy.path },
            isVerified: { url, _ in url == devLegacy },
            retirement: makeRetirement()
        )

        #expect(resolved?.artifact == legacy)
        #expect(resolved?.url == devLegacy)
        #expect(resolved?.source == .debugCheckout)
        #expect(resolved?.isAppOwned == false)
    }

    @Test("an app-owned legacy does not fall back to a bundled legacy when retired")
    func retiredLegacySkipsBundledFallback() {
        let haas = ASRModelChoice.haas
        let legacy = haas.legacyArtifacts[0]
        let retirement = makeRetirement()
        retirement.retireLegacyArtifacts(of: .haas)

        let resolved = ModelLocator.resolve(
            for: .haas,
            bundled: { artifact in downloaded(artifact) },
            downloaded: { artifact in downloaded(artifact) },
            dev: { _ in nil },
            fileExists: { _ in true },
            isVerified: { url, artifact in
                artifact == legacy && url == downloaded(legacy)
            },
            retirement: retirement
        )

        #expect(resolved == nil)
    }

    // MARK: - default closures

    @Test("the default candidate locators fall through to nil when nothing exists")
    func defaultClosuresFallThroughToNil() {
        let resolved = ModelLocator.resolve(
            for: .full, fileExists: { _ in false }, retirement: makeRetirement()
        )

        #expect(resolved == nil)
    }

    /// Skipping the bundled and dev candidates drives the default
    /// verification gate against the real downloaded-model candidate: a
    /// missing/uninstalled file fails the pinned-digest check, so nothing
    /// resolves.
    @Test(
        "the default verification gate consults the real verifier",
        .enabled(if: !ModelVerifier.VerdictStore.sharedReadOnly.isVerified(
            ModelLocator.downloadedURL(for: ASRModelChoice.full.currentArtifact),
            for: ASRModelChoice.full.currentArtifact
        ))
    )
    func defaultIsVerifiedGateConsultsRealVerifier() {
        let resolved = ModelLocator.resolve(
            for: .full,
            bundled: { _ in URL(fileURLWithPath: "/tmp/mimidasu-missing.gguf") },
            dev: { _ in nil },
            fileExists: { _ in true },
            retirement: makeRetirement()
        )

        #expect(resolved == nil, "only an authentic model passes the default gate")
    }

    @Test("the dev checkout points at the repo-relative models directory")
    func devCheckoutURLIsRepoRelative() {
        for artifact in ASRModelChoice.allCases.flatMap(\.artifacts) {
            let url = ModelLocator.devCheckoutURL(for: artifact)

            #expect(url?.path.hasSuffix("models/\(artifact.ggufFileName)") == true)
        }
    }
}
