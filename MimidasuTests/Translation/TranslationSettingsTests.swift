import Foundation
@testable import Mimidasu
import Security
import Testing

/// Tests `TranslationSettings` with an isolated `UserDefaults` suite and an
/// in-memory key store, so parallel tests never share state.
@MainActor
@Suite("TranslationSettings", Tier1Trait())
struct TranslationSettingsTests {

    // MARK: - Helpers

    /// Key store whose save always fails — stands in for Keychain errors
    /// (auth denied, storage failure).
    private struct ThrowingKeyStore: SecureKeyStoring {
        func saveKey(_ key: String, for providerID: String) throws(KeychainStoreError) {
            throw KeychainStoreError(status: errSecAuthFailed)
        }

        func readKey(for providerID: String) -> String? {
            nil
        }

        func deleteKey(for providerID: String) {}
    }

    private func makeSUT(
        defaults: UserDefaults? = nil,
        keys: SecureKeyStoring = InMemoryKeyStore()
    ) throws -> (settings: TranslationSettings, defaults: UserDefaults) {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let allocated = defaults ?? UserDefaults(suiteName: suiteName)
        let defaults = try #require(allocated)
        return (TranslationSettings(defaults: defaults, keys: keys), defaults)
    }

    // MARK: - Defaults

    @Test("fresh settings default to Apple with no keys")
    func freshDefaults() throws {
        let (settings, _) = try makeSUT()

        #expect(settings.selectedProvider == .apple)
        #expect(!settings.hasKey(for: .google))
        #expect(settings.key(for: .google) == nil)
        #expect(settings.model(for: .openrouter).isEmpty)
    }

    @Test("previously persisted selection and model load back")
    func persistedStateLoads() throws {
        let (first, defaults) = try makeSUT()
        first.select(.openrouter)
        first.setModel("tencent/hy-mt2-30b-a3b", for: .openrouter)

        let (second, _) = try makeSUT(defaults: defaults)

        #expect(second.selectedProvider == .openrouter)
        #expect(second.model(for: .openrouter) == "tencent/hy-mt2-30b-a3b")
    }

    @Test("invalid persisted provider raw value degrades to Apple")
    func invalidPersistedProviderDegradesToApple() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("not-a-provider", forKey: "translation.selectedProvider")

        let (settings, _) = try makeSUT(defaults: defaults)

        #expect(settings.selectedProvider == .apple)
    }

    // MARK: - Key save / remove

    @Test("saving a key stores it in the secure store and sets the flag")
    func savingKeyStoresAndFlags() throws {
        let (settings, _) = try makeSUT()

        try settings.saveKey("sk-google-1234", for: .google)

        #expect(settings.hasKey(for: .google))
        #expect(settings.key(for: .google) == "sk-google-1234")
        #expect(settings.keyHint(for: .google) == "1234")
    }

    @Test("saving a key leaves the selection alone")
    func savingKeyDoesNotSwitchSelection() throws {
        let (settings, _) = try makeSUT()

        try settings.saveKey("sk-deepl", for: .deepl)

        // Selection moves only on a verified key: the Settings key card
        // selects the provider when the post-save connection test succeeds.
        #expect(settings.selectedProvider == .apple)
    }

    @Test("saving a DeepL free-tier key records the tier")
    func deeplFreeTierDetected() throws {
        let (settings, _) = try makeSUT()

        try settings.saveKey("abc123:fx", for: .deepl)
        settings.select(.deepl)

        #expect(settings.deeplIsFreeTier)
        let target = TargetLanguage.english.displayName
        #expect(settings.activeEngineDescription(fallbackActive: false) == "DeepL (Free) → \(target)")
    }

    @Test("removing a free-tier DeepL key clears the tier marker")
    func removingDeeplKeyClearsFreeTier() throws {
        let (settings, defaults) = try makeSUT()
        try settings.saveKey("abc123:fx", for: .deepl)

        settings.removeKey(for: .deepl)

        #expect(!settings.deeplIsFreeTier)
        let (reloaded, _) = try makeSUT(defaults: defaults)
        #expect(!reloaded.deeplIsFreeTier)
    }

    @Test("removing a key clears the flag, hint, key, and test result")
    func removingKeyClearsEverything() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-google-9999", for: .google)
        settings.setTestResult(.success, for: .google)

        settings.removeKey(for: .google)

        #expect(!settings.hasKey(for: .google))
        #expect(settings.key(for: .google) == nil)
        #expect(settings.keyHint(for: .google) == nil)
        #expect(settings.testResult(for: .google) == nil)
        #expect(!settings.isConfigured(for: .google))
    }

    @Test("removing the selected provider's key falls back to Apple", Tier0Trait())
    func removingSelectedProviderKeyFallsBackToApple() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-google-9999", for: .google)
        settings.select(.google)

        settings.removeKey(for: .google)

        // An unconfigured provider can't stay active: the settings view's
        // selection observer re-attaches the Apple engine on this change.
        #expect(settings.selectedProvider == .apple)
    }

    @Test("removing a non-selected provider's key keeps the selection")
    func removingOtherProviderKeyKeepsSelection() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-google-9999", for: .google)
        settings.select(.google)
        try settings.saveKey("sk-deepl-9999", for: .deepl)

        settings.removeKey(for: .deepl)

        #expect(settings.selectedProvider == .google)
    }

    @Test("a stored hasKey flag without a backing key degrades to no key", Tier0Trait())
    func staleFlagWithoutKeyDegrades() throws {
        let (first, defaults) = try makeSUT()
        try first.saveKey("sk-google", for: .google)

        // Rebuild with a store that has nothing for google.
        let (second, _) = try makeSUT(defaults: defaults, keys: InMemoryKeyStore())

        #expect(!second.hasKey(for: .google))
    }

    @Test("a failed key save surfaces the error and mutates nothing")
    func failedSaveSurfacesErrorAndMutatesNothing() throws {
        let (settings, _) = try makeSUT(keys: ThrowingKeyStore())

        #expect(throws: KeychainStoreError.self) {
            try settings.saveKey("sk-google", for: .google)
        }
        #expect(!settings.hasKey(for: .google))
        #expect(settings.keyHint(for: .google) == nil)
        #expect(settings.testResult(for: .google) == nil)
        #expect(settings.selectedProvider == .apple)
    }

    // MARK: - Observation

    /// Locks in that `hasKey`/`keyHints`/`testResults` mutations are observed
    /// by tracking readers: views must update on `setTestResult`/`removeKey`.
    /// Each recorder pins the dictionary property the UI actually reads, and
    /// each mutation's gate is the recorded value it must produce.
    @Test("mutating keys and test results is observed by tracking readers")
    func mutationsAreObserved() async throws {
        let (settings, _) = try makeSUT()
        let hasKeyRecorder = ObservedValuesRecorder(read: { settings.hasKey[.google] ?? false })
        let keyHintsRecorder = ObservedValuesRecorder(read: { settings.keyHints[.google] })
        let testResultsRecorder = ObservedValuesRecorder(read: { settings.testResult(for: .google) })

        settings.setTestResult(.success, for: .google)
        #expect(await pollUntil { testResultsRecorder.values == [.success] })
        #expect(hasKeyRecorder.values.isEmpty)
        #expect(keyHintsRecorder.values.isEmpty)

        try settings.saveKey("sk-google-1234", for: .google)
        #expect(await pollUntil { hasKeyRecorder.values == [true] })
        #expect(await pollUntil { keyHintsRecorder.values == ["1234"] })

        settings.removeKey(for: .google)
        #expect(await pollUntil { hasKeyRecorder.values == [true, false] })
        #expect(await pollUntil { keyHintsRecorder.values == ["1234", nil] })
    }

    // MARK: - Target language

    @Test("target language defaults to English")
    func targetLanguageDefaultsToEnglish() throws {
        let (settings, _) = try makeSUT()

        #expect(settings.targetLanguage == .english)
    }

    @Test("select persists the target language choice")
    func selectPersistsTargetLanguage() throws {
        let (first, defaults) = try makeSUT()
        first.select(TargetLanguage(code: "zh-Hans"))

        let (second, _) = try makeSUT(defaults: defaults)

        #expect(second.targetLanguage.code == "zh-Hans")
    }

    @Test("an unknown persisted target code falls back to English")
    func unknownPersistedTargetFallsBackToEnglish() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("xx-Unknown", forKey: "translation.targetLanguage")

        let (settings, _) = try makeSUT(defaults: defaults)

        #expect(settings.targetLanguage == .english)
    }

    enum DescriptionRow {
        case appleEnglish
        case appleZhHans
        case appleHighFidelity
        case googleFallback
    }

    @Test("active engine description", arguments: [
        DescriptionRow.appleEnglish,
        .appleZhHans,
        .appleHighFidelity,
        .googleFallback
    ])
    func activeEngineDescription(row: DescriptionRow) throws {
        let (settings, _) = try makeSUT()
        let target = TargetLanguage.english.displayName

        switch row {
        case .appleEnglish:
            #expect(
                settings.activeEngineDescription(fallbackActive: false)
                    == "Apple (NMT) → \(target)"
            )
        case .appleZhHans:
            settings.select(TargetLanguage(code: "zh-Hans"))
            let zhHans = TargetLanguage(code: "zh-Hans")
            #expect(
                settings.activeEngineDescription(fallbackActive: false)
                    == "Apple (NMT) → \(zhHans.displayName)"
            )
        case .appleHighFidelity:
            #expect(settings.activeEngineDescription(fallbackActive: false) == "Apple (NMT) → \(target)")
            #expect(
                settings.activeEngineDescription(fallbackActive: false, appleHighFidelity: true)
                    == "Apple Intelligence → \(target)"
            )
        case .googleFallback:
            try settings.saveKey("sk-google", for: .google)
            settings.select(.google)
            #expect(settings.activeEngineDescription(fallbackActive: true) == "Google Translate → \(target) — fallback active")
        }
    }

    // MARK: - Test results

    @Test("test results persist across relaunch")
    func resultsPersist() throws {
        let (first, defaults) = try makeSUT()
        first.setTestResult(.success, for: .google)
        first.setTestResult(.failure("Invalid API key"), for: .deepl)

        let (second, _) = try makeSUT(defaults: defaults)

        #expect(second.testResult(for: .google) == .success)
        #expect(second.testResult(for: .deepl) == .failure("Invalid API key"))
    }

    // MARK: - Active engine description

    // MARK: - Re-translate engine

    @Test("re-translate engine defaults to the session engine, marker on")
    func retranslateDefaults() throws {
        let (settings, _) = try makeSUT()

        #expect(settings.retranslateEngine == .session)
        #expect(settings.showsRetranslateMarker, "the provenance marker is on by default")
    }

    @Test(
        "re-translate selection and marker toggle persist",
        arguments: [RetranslateEngine.appleFast, .appleHighFidelity, .opencodeConsole]
    )
    func retranslateSelectionAndMarkerPersist(engine: RetranslateEngine) throws {
        let (first, defaults) = try makeSUT()
        first.selectRetranslate(engine)
        first.showsRetranslateMarker = false

        let (second, _) = try makeSUT(defaults: defaults)

        #expect(second.retranslateEngine == engine)
        #expect(!second.showsRetranslateMarker)
    }

    @Test("unknown persisted re-translate engine falls back to the session engine")
    func unknownPersistedRetranslateEngineFallsBackToSession() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("not-an-engine", forKey: "translation.retranslateEngine")

        let (settings, _) = try makeSUT(defaults: defaults)

        #expect(settings.retranslateEngine == .session)
    }

    @Test(
        "removing a provider's key resets a provider-named re-translate engine",
        arguments: [TranslationProvider.deepl, .opencodeConsole]
    )
    func removingProviderKeyResetsRetranslateEngine(provider: TranslationProvider) throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-\(provider.rawValue)", for: provider)
        let engine = try #require(RetranslateEngine(provider: provider))
        settings.selectRetranslate(engine)

        settings.removeKey(for: provider)

        #expect(settings.retranslateEngine == .session)
    }

    @Test("removing another provider's key keeps the re-translate engine")
    func removingOtherProviderKeyKeepsRetranslateEngine() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-deepl", for: .deepl)
        try settings.saveKey("sk-google", for: .google)
        settings.selectRetranslate(.deepl)

        settings.removeKey(for: .google)

        #expect(settings.retranslateEngine == .deepl)
    }

    // MARK: - Provider metadata

    /// Raw values are Keychain account names and UserDefaults keys — this
    /// locks them (and the picker labels) against accidental renames.
    @Test("provider raw values and display names stay stable")
    func providerIdentityAndDisplayNames() {
        let expectedIDs = [
            "apple", "google", "deepl", "openrouter", "openai",
            "anthropic", "moonshot", "zai", "deepseek", "xai", "opencodeGo", "opencodeConsole"
        ]
        #expect(TranslationProvider.allCases.map(\.id) == expectedIDs)
        #expect(TranslationProvider.apple.displayName == "Apple (NMT)")
        #expect(TranslationProvider.google.displayName == "Google Translate")
        #expect(TranslationProvider.deepl.displayName == "DeepL")
        #expect(TranslationProvider.openrouter.displayName == "OpenRouter")
    }

    @Test("provider presentation metadata covers every provider")
    func providerPresentationMetadata() {
        #expect(TranslationProvider.allCases.allSatisfy { provider in
            !provider.settingsIcon.isEmpty
                && !provider.settingsDetail(configured: false).isEmpty
                && !provider.settingsName(deepLTier: .unknown).isEmpty
                && !provider.shortName.isEmpty
        })
    }

    // MARK: - Short keys

    @Test("an empty key clears any stale hint")
    func emptyKeyClearsStaleHint() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-google-9999", for: .google)
        #expect(settings.keyHint(for: .google) == "9999")

        try settings.saveKey("", for: .google)

        #expect(settings.keyHint(for: .google) == nil)
    }

    @Test("a key shorter than four characters keeps its whole hint")
    func shortKeyKeepsWholeHint() throws {
        let (settings, _) = try makeSUT()

        try settings.saveKey("abc", for: .google)

        #expect(settings.keyHint(for: .google) == "abc")
    }

    // MARK: - Debug key store

    #if DEBUG
        /// A DEBUG build's default key store is the dev no-op: saves are
        /// discarded and reads always return nil, so dev builds pin to the
        /// Apple on-device engine and never prompt for Keychain access.
        @Test("the debug no-op key store discards saves and deletes")
        func devNoopKeyStoreDiscardsSavesAndDeletes() throws {
            let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let settings = TranslationSettings(defaults: defaults)

            try settings.saveKey("sk-google-1234", for: .google)
            #expect(settings.key(for: .google) == nil, "the dev store never returns the saved key")

            let reloaded = TranslationSettings(defaults: defaults)
            #expect(!reloaded.hasKey(for: .google), "a reload re-checks the flag against the empty store")

            settings.removeKey(for: .google)
            #expect(settings.key(for: .google) == nil, "deleting is a safe no-op")
        }
    #endif

    // MARK: - Garbage persistence

    @Test("a garbage persisted test result degrades to nil")
    func garbageTestResultDegrades() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("garbage", forKey: "translation.testResult.google")

        let (settings, _) = try makeSUT(defaults: defaults)

        #expect(settings.testResult(for: .google) == nil)
    }

    nonisolated static var llmProviders: [TranslationProvider] {
        TranslationProvider.allCases.filter { provider in provider.isLLM }
    }
}

// MARK: - Per-provider models and compatible modes

@MainActor
extension TranslationSettingsTests {
    @Test("per-provider model overrides persist across instances")
    func perProviderModelsPersist() throws {
        let (first, defaults) = try makeSUT()
        first.setModel("gpt-custom", for: .openai)
        let (second, _) = try makeSUT(defaults: defaults)
        #expect(second.model(for: .openai) == "gpt-custom")
        #expect(second.effectiveModel(for: .openai) == "gpt-custom")
        #expect(second.model(for: .openrouter).isEmpty)
    }

    @Test("an empty stored model resolves to the catalog default")
    func emptyStoredModelResolvesToCatalogDefault() throws {
        let (settings, _) = try makeSUT()
        #expect(settings.model(for: .openai).isEmpty)
        #expect(settings.effectiveModel(for: .openai) == TranslationProvider.openai.defaultModel)
        #expect(settings.effectiveModel(for: .openai) == ProviderCatalog.spec(for: .openai).llm?.defaultModel)
    }

    @Test("a legacy OpenRouter model migrates to the per-provider key once")
    func legacyOpenRouterModelMigratesOnce() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("legacy/model", forKey: "translation.openRouterModel")

        let (first, _) = try makeSUT(defaults: defaults)
        #expect(first.model(for: .openrouter) == "legacy/model")
        #expect(first.effectiveModel(for: .openrouter) == "legacy/model")
        #expect(defaults.string(forKey: "translation.openRouterModel") == nil)
        #expect(defaults.string(forKey: "translation.model.openrouter") == "legacy/model")

        let (second, _) = try makeSUT(defaults: defaults)
        #expect(second.model(for: .openrouter) == "legacy/model")
        #expect(defaults.string(forKey: "translation.openRouterModel") == nil)
    }

    @Test("removing a key clears the provider's compatible-mode cache")
    func removingKeyClearsCompatibleMode() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-openai-1234", for: .openai)
        settings.setCompatibleMode(for: .openai, model: settings.effectiveModel(for: .openai))
        #expect(settings.isCompatibleMode(for: .openai))

        settings.removeKey(for: .openai)

        #expect(settings.compatibleModes[.openai] == nil)
        #expect(!settings.isCompatibleMode(for: .openai))
    }

    @Test("changing the effective model retires a compatible-mode cache for the old model")
    func changingEffectiveModelRetiresCompatibleMode() throws {
        let (settings, defaults) = try makeSUT()
        settings.setModel("old/model", for: .openai)
        settings.setCompatibleMode(for: .openai, model: "old/model")
        #expect(settings.isCompatibleMode(for: .openai))

        settings.setModel("new/model", for: .openai)

        #expect(settings.compatibleModes[.openai] == nil)
        #expect(!settings.isCompatibleMode(for: .openai))
        #expect(defaults.string(forKey: "translation.compatibleMode.openai") == nil)
    }

    @Test("a compatible mode recorded for the new effective model survives the change")
    func compatibleModeRecordedBeforeModelPersists() throws {
        let (settings, _) = try makeSUT()

        // The probe can land before the model override is saved.
        settings.setCompatibleMode(for: .openai, model: "new/model")
        settings.setModel("new/model", for: .openai)

        #expect(settings.isCompatibleMode(for: .openai))
    }

    @Test("clearing a compatible mode conditionally only removes a matching model")
    func clearCompatibleModeOnlyForMatchingModel() throws {
        let (settings, defaults) = try makeSUT()
        settings.setCompatibleMode(for: .openai, model: "old/model")

        settings.clearCompatibleMode(for: .openai, ifModelMatches: "other/model")
        #expect(settings.compatibleModes[.openai] == "old/model")

        settings.clearCompatibleMode(for: .openai, ifModelMatches: "old/model")
        #expect(settings.compatibleModes[.openai] == nil)
        #expect(defaults.string(forKey: "translation.compatibleMode.openai") == nil)
    }

    @Test("model overrides are trimmed before they reach the wire")
    func modelOverridesAreTrimmed() throws {
        let (settings, _) = try makeSUT()
        settings.setModel("  gpt-custom  ", for: .openai)
        #expect(settings.model(for: .openai) == "gpt-custom")
        #expect(settings.effectiveModel(for: .openai) == "gpt-custom")

        settings.setModel("   ", for: .openai)
        #expect(settings.model(for: .openai).isEmpty)
        #expect(settings.effectiveModel(for: .openai) == TranslationProvider.openai.defaultModel)
    }

    @Test("a persisted compatible mode loads back")
    func persistedCompatibleModeLoads() throws {
        let (first, defaults) = try makeSUT()
        first.setCompatibleMode(for: .openai, model: first.effectiveModel(for: .openai))

        let (second, _) = try makeSUT(defaults: defaults)

        #expect(second.compatibleModes[.openai] == second.effectiveModel(for: .openai))
        #expect(second.isCompatibleMode(for: .openai))
        #expect(
            defaults.string(forKey: "translation.compatibleMode.openai")
                == second.effectiveModel(for: .openai)
        )
    }

    @Test("whitespace-padded persisted model and compatible mode load trimmed")
    func paddedPersistedValuesLoadTrimmed() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("  gpt-6-sol  ", forKey: "translation.model.openai")
        defaults.set("  gpt-6-sol  ", forKey: "translation.compatibleMode.openai")

        let (settings, _) = try makeSUT(defaults: defaults)

        #expect(settings.model(for: .openai) == "gpt-6-sol")
        #expect(settings.effectiveModel(for: .openai) == "gpt-6-sol")
        #expect(settings.isCompatibleMode(for: .openai))
    }

    @Test("an absent compatible-mode key stays absent")
    func absentCompatibleModeStaysAbsent() throws {
        let (settings, _) = try makeSUT()

        #expect(settings.compatibleModes[.openai] == nil)
        #expect(!settings.isCompatibleMode(for: .openai))
    }

    @Test("a live downgrade lands while the probed key is still stored")
    func liveCompatibleModeRecordsForTheProbedKey() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-openai-1", for: .openai)
        let model = settings.effectiveModel(for: .openai)

        settings.recordLiveCompatibleMode(for: .openai, model: model, probedKey: "sk-openai-1")

        #expect(settings.compatibleModes[.openai] == model)
    }

    @Test("a late live downgrade from a rotated-out key writes nothing")
    func liveCompatibleModeDroppedAfterKeyRotation() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-openai-1", for: .openai)
        let model = settings.effectiveModel(for: .openai)
        settings.recordLiveCompatibleMode(for: .openai, model: model, probedKey: "sk-openai-1")
        settings.clearCompatibleMode(for: .openai)

        try settings.saveKey("sk-openai-2", for: .openai)
        settings.recordLiveCompatibleMode(for: .openai, model: model, probedKey: "sk-openai-1")

        #expect(
            settings.compatibleModes[.openai] == nil,
            "the rotated-out credential cannot resurrect the cache"
        )
    }

    @Test("a late live downgrade after key removal writes nothing")
    func liveCompatibleModeDroppedAfterKeyRemoval() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-openai-1", for: .openai)
        let model = settings.effectiveModel(for: .openai)
        settings.removeKey(for: .openai)

        settings.recordLiveCompatibleMode(for: .openai, model: model, probedKey: "sk-openai-1")

        #expect(
            settings.compatibleModes[.openai] == nil,
            "a removed credential cannot resurrect the cache"
        )
    }

    @Test("a live downgrade for a model that is no longer effective writes nothing")
    func liveCompatibleModeDroppedForStaleModel() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-openai-1", for: .openai)
        settings.setModel("gpt-custom", for: .openai)

        settings.recordLiveCompatibleMode(
            for: .openai, model: "old/model", probedKey: "sk-openai-1"
        )

        #expect(settings.compatibleModes[.openai] == nil)
    }

    @Test("removing the selected provider's key also clears its test result")
    func removingSelectedProviderKeyClearsTestResult() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-openai-9999", for: .openai)
        settings.select(.openai)
        settings.setTestResult(.success, for: .openai)
        settings.setCompatibleMode(for: .openai, model: settings.effectiveModel(for: .openai))

        settings.removeKey(for: .openai)

        #expect(settings.selectedProvider == .apple)
        #expect(settings.testResult(for: .openai) == nil)
        #expect(!settings.isCompatibleMode(for: .openai))
    }
}

// MARK: - Configured status

@MainActor
extension TranslationSettingsTests {
    @Test("a provider is configured only after a successful probe")
    func configuredRequiresSuccessfulProbe() throws {
        let (settings, _) = try makeSUT()

        try settings.saveKey("sk-google-1234", for: .google)
        #expect(!settings.isConfigured(for: .google))

        settings.setTestResult(.failure("Invalid API key"), for: .google)
        #expect(!settings.isConfigured(for: .google))

        settings.setTestResult(.success, for: .google)
        #expect(settings.isConfigured(for: .google))
    }

    @Test("saving a new key clears the previous verified status")
    func savingKeyClearsVerifiedStatus() throws {
        let (settings, _) = try makeSUT()
        try settings.saveKey("sk-google-1234", for: .google)
        settings.setTestResult(.success, for: .google)
        #expect(settings.isConfigured(for: .google))

        try settings.saveKey("sk-google-5678", for: .google)

        #expect(settings.hasKey(for: .google))
        #expect(settings.testResult(for: .google) == nil)
        #expect(!settings.isConfigured(for: .google))
    }
}

// MARK: - Archive concurrency

@MainActor
extension TranslationSettingsTests {
    @Test("archive concurrency defaults to four when the key is absent")
    func archiveConcurrencyDefaultsToFourWhenAbsent() throws {
        let (settings, _) = try makeSUT()

        #expect(settings.archiveConcurrencyLevel == .four)
    }

    @Test(
        "archive concurrency level persists across instances",
        arguments: [ArchiveConcurrencyLevel.one, .two, .four, .eight]
    )
    func archiveConcurrencyLevelPersists(level: ArchiveConcurrencyLevel) throws {
        let (first, defaults) = try makeSUT()
        first.archiveConcurrencyLevel = level

        let (second, _) = try makeSUT(defaults: defaults)

        #expect(second.archiveConcurrencyLevel == level)
    }

    @Test("an invalid persisted archive concurrency raw value falls back to four")
    func invalidArchiveConcurrencyFallsBackToFour() throws {
        let suiteName = "test.TranslationSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(99, forKey: "translation.archiveConcurrency")

        let (settings, _) = try makeSUT(defaults: defaults)

        #expect(settings.archiveConcurrencyLevel == .four)
    }
}

// MARK: - Engine description

/// The Settings SESSION card's Translation row description: which engine the
/// app names, and — for the cloud providers — which subscription tier it is
/// standing on. The DeepL tier is a provider fact: unknown while no key is
/// stored, so the row must never claim a tier the app cannot know. And the
/// base label follows the attached engine, not the picker.
@MainActor
extension TranslationSettingsTests {
    @Test("the DeepL description names the subscription tier only once a key is stored")
    func deeplDescriptionNamesTheTierOnlyWithAKey() throws {
        let (settings, _) = try makeSUT()
        let target = TargetLanguage.english.displayName

        // No key: the tier is unknown, and the row must not claim one.
        settings.select(.deepl)
        #expect(settings.activeEngineDescription(fallbackActive: false) == "DeepL → \(target)")

        try settings.saveKey("abc123", for: .deepl)
        #expect(settings.activeEngineDescription(fallbackActive: false) == "DeepL (Pro) → \(target)")

        try settings.saveKey("abc123:fx", for: .deepl)
        #expect(settings.activeEngineDescription(fallbackActive: false) == "DeepL (Free) → \(target)")

        settings.removeKey(for: .deepl)
        #expect(
            settings.activeEngineDescription(fallbackActive: false) == "Apple (NMT) → \(target)",
            "removing the selected provider's key falls the selection back to Apple"
        )
    }

    @Test("the description names the attached engine, not the picker")
    func descriptionPrefersTheAttachedProvider() throws {
        let (settings, _) = try makeSUT()
        let target = TargetLanguage.english.displayName
        try settings.saveKey("sk-google", for: .google)

        // The picker says Google; the running engine is DeepL (attached).
        settings.select(.google)
        #expect(settings.activeEngineDescription(fallbackActive: false) == "Google Translate → \(target)")
        #expect(
            settings.activeEngineDescription(fallbackActive: false, attachedProvider: .deepl)
                == "DeepL → \(target)",
            "the attached engine wins over the picker — the row must not name an engine that is not running"
        )
    }

    @Test(
        "every LLM description appends the effective model",
        arguments: TranslationSettingsTests.llmProviders
    )
    func llmDescriptionAppendsEffectiveModel(provider: TranslationProvider) throws {
        let (settings, _) = try makeSUT()
        let target = TargetLanguage.english.displayName
        settings.select(provider)

        #expect(
            settings.activeEngineDescription(fallbackActive: false)
                == "\(provider.tier().name) · \(provider.defaultModel) → \(target)"
        )

        settings.setModel("custom/model", for: provider)

        #expect(
            settings.activeEngineDescription(fallbackActive: false)
                == "\(provider.tier().name) · custom/model → \(target)"
        )
    }
}
