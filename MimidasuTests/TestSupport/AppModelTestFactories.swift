import Foundation
@testable import Mimidasu

/// An idle `AppModel` over isolated settings for the State suites: fresh
/// `UserDefaults` suites and in-memory stores, a hermetic high-fidelity probe,
/// and a stubbed launch model resolve. Each parameter defaults to the isolated
/// fixture; pass an explicit one where a test needs its own.
/// `dictionaryPreparation` defaults to the process's shared preparation (the
/// `AppModel` default); inject a scoped one to exercise the launch path without
/// the real store.
@MainActor
func makeIdleModel(
    suite: String,
    translationSettings: TranslationSettings? = nil,
    overlaySettings: OverlaySettings? = nil,
    asrModelSettings: ASRModelSettings? = nil,
    favorites: FavoritesStore? = nil,
    archive: ArchiveStore? = nil,
    translationTransport: HTTPTranslationTransport? = nil,
    highFidelityProbe: @escaping @Sendable (String) async -> Bool = { _ in false },
    jmDictLookup: JMDictLookup? = nil,
    dictionaryPreparation: DictionaryPreparation? = nil,
    initialModelResolve: @escaping @Sendable (ASRModelChoice) -> URL? = { _ in nil },
    modelFilesDirectory: URL = ModelLocator.modelsDirectory,
    modelRemove: @escaping @Sendable (ASRModelChoice) throws -> Void = { choice in
        try ModelRemoval.remove(choice)
    },
    willTerminateNotifications: NotificationCenter = .default
) -> AppModel {
    AppModel(
        translationSettings: translationSettings ?? isolatedTranslationSettings(suite: suite),
        overlaySettings: overlaySettings ?? isolatedOverlaySettings(suite: suite),
        asrModelSettings: asrModelSettings ?? isolatedASRModelSettings(suite: suite),
        favorites: favorites ?? isolatedFavorites(),
        archive: archive ?? isolatedArchive(),
        translationTransport: translationTransport,
        highFidelityProbe: highFidelityProbe,
        jmDictLookup: jmDictLookup,
        dictionaryPreparation: dictionaryPreparation ?? DictionaryPreparation.shared,
        initialModelResolve: initialModelResolve,
        modelFilesDirectory: modelFilesDirectory,
        modelRemove: modelRemove,
        willTerminateNotifications: willTerminateNotifications
    )
}

/// A ja sentence with the shape the State suites use.
func makeSentence(index: Int = 0, text: String = "テスト") -> Sentence {
    Sentence(index: index, startS: 0, endS: 1, lang: "ja", text: text)
}
