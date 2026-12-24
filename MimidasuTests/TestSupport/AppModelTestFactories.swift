import Foundation
@testable import Mimidasu
import Testing

/// An idle `AppModel` over isolated settings for the State suites: fresh
/// `UserDefaults` suites and in-memory stores, a hermetic high-fidelity probe,
/// and a stubbed launch model resolve. Each parameter defaults to the isolated
/// fixture; pass an explicit one where a test needs its own.
/// `dictionaryPreparation` defaults to the process's shared preparation (the
/// `AppModel` default); inject a scoped one to exercise the launch path without
/// the real store. `makeSessionController` injects a scripted session rig
/// (engine/capture doubles) in place of the real factories.
@MainActor
func makeIdleModel(
    suite: String,
    makeSessionController: (
        (LivePartialState, LatencyState, AudioLevelState, TranslationQueue) -> SessionController
    )? = nil,
    translationSettings: TranslationSettings? = nil,
    overlaySettings: OverlaySettings? = nil,
    asrModelSettings: ASRModelSettings? = nil,
    favorites: FavoritesStore? = nil,
    archive: ArchiveStore? = nil,
    translationTransport: HTTPTranslationTransport? = nil,
    highFidelityProbe: @escaping @Sendable (String) async -> Bool = { _ in false },
    jmDictLookup: JMDictLookup? = nil,
    tapLookupResolver: (any TapLookupResolving)? = nil,
    dictionaryPreparation: DictionaryPreparation? = nil,
    initialModelResolve: @escaping @Sendable (ASRModelChoice) -> URL? = { _ in nil },
    initialResolvedModelResolve: (@Sendable (ASRModelChoice) -> ResolvedASRModel?)? = nil,
    modelFilesDirectory: URL = ModelLocator.modelsDirectory,
    modelRemove: @escaping @Sendable (ResolvedASRModel) throws -> Void = { resolved in
        try ModelRemoval.remove(resolved)
    },
    modelVerdictStore: ModelVerifier.VerdictStore? = nil,
    legacyRetirement: ModelLegacyRetirement? = nil,
    modelStagingDirectory: URL? = nil,
    retireWarmEngine: (@Sendable () async -> Void)? = nil,
    willTerminateNotifications: NotificationCenter = .default
) -> AppModel {
    let resolvedModelResolve: @Sendable (ASRModelChoice) -> ResolvedASRModel? = if let initialResolvedModelResolve {
        initialResolvedModelResolve
    } else {
        { choice in
            guard let url = initialModelResolve(choice) else { return nil }
            return ResolvedASRModel(
                choice: choice, artifact: choice.currentArtifact, url: url, source: .downloaded
            )
        }
    }
    let verdictStore = modelVerdictStore ?? ModelVerifier.VerdictStore(
        url: FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-test-verdicts-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("verdicts.json")
    )
    let retirement = legacyRetirement ?? ModelLegacyRetirement(
        defaults: UserDefaults(suiteName: "test.\(suite).retirement.\(UUID().uuidString)")!
    )
    let staging = modelStagingDirectory ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("mimidasu-test-staging-\(UUID().uuidString)", isDirectory: true)
    return AppModel(
        makeSessionController: makeSessionController,
        translationSettings: translationSettings ?? isolatedTranslationSettings(suite: suite),
        overlaySettings: overlaySettings ?? isolatedOverlaySettings(suite: suite),
        asrModelSettings: asrModelSettings ?? isolatedASRModelSettings(suite: suite),
        favorites: favorites ?? isolatedFavorites(),
        archive: archive ?? isolatedArchive(),
        translationTransport: translationTransport,
        highFidelityProbe: highFidelityProbe,
        jmDictLookup: jmDictLookup,
        tapLookupResolver: tapLookupResolver,
        dictionaryPreparation: dictionaryPreparation ?? DictionaryPreparation.shared,
        initialModelResolve: resolvedModelResolve,
        modelFilesDirectory: modelFilesDirectory,
        modelRemove: modelRemove,
        modelVerdictStore: verdictStore,
        legacyRetirement: retirement,
        modelStagingDirectory: staging,
        retireWarmEngine: retireWarmEngine,
        willTerminateNotifications: willTerminateNotifications
    )
}

/// Builds one typed availability entry for tests that seed `modelAvailability`.
func resolvedModel(
    _ choice: ASRModelChoice,
    url: URL,
    source: ResolvedASRModel.Source = .downloaded,
    artifact: ASRModelArtifact? = nil
) -> ResolvedASRModel {
    ResolvedASRModel(
        choice: choice, artifact: artifact ?? choice.currentArtifact, url: url, source: source
    )
}

/// Isolated settings with `provider` stored-keyed and selected (Apple stays
/// selected with no key) — the configured stand-in the engine-selection
/// suites attach engines from.
@MainActor
func configuredSettings(
    _ provider: TranslationProvider, suite: String
) -> TranslationSettings {
    let settings = isolatedTranslationSettings(suite: suite)
    if provider != .apple {
        try? settings.saveKey("test-key-1234", for: provider)
        settings.select(provider)
    }
    return settings
}

/// Transport that always answers with the given HTTP status (a failing
/// engine without retry-inducing latency).
func constantStatusTransport(_ status: Int) -> HTTPTranslationTransport {
    HTTPTranslationTransport(timeout: 5) { request in
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
        )!
        return (Data(), response)
    }
}

/// Tears the model's translation worker down (stop requires a session
/// phase; the queue worker is what actually needs cancelling).
@MainActor
func stopTranslation(_ model: AppModel) async {
    // Quiesce the launch availability pass first: it publishes a phase
    // transition that could otherwise land after the synthetic session's
    // teardown and move an idle model back to `.needsModel`.
    await model.initialModelCheck?.value
    model.phase = .running
    model.stop()
    #expect(
        await pollUntil(timeout: resultTimeout) { model.phase == .idle },
        "stop() winds the phase down to idle"
    )
}

/// A ja sentence with the shape the State suites use.
func makeSentence(index: Int = 0, text: String = "テスト") -> Sentence {
    Sentence(index: index, startS: 0, endS: 1, lang: "ja", text: text)
}
