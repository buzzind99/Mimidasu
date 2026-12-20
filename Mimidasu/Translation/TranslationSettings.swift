import Foundation

/// Outcome of the Settings "Test" button, surfaced inline and persisted so
/// the row survives relaunch. Failure detail strings are provider-agnostic
/// status copy — never key material or raw response bodies.
enum ConnectionTestResult: Equatable {
    case success
    case failure(String)
}

/// How many sentences a whole-session archive run may have airborne at
/// once through an LLM provider. The raw values are the persisted
/// contract: they are what Settings stores and reloads, so they must
/// never be renumbered.
enum ArchiveConcurrencyLevel: Int, CaseIterable, Hashable, Sendable {
    case one = 1, two = 2, four = 4, eight = 8
}

/// Non-secret translation settings: selected provider, per-provider `hasKey`
/// flags (with a last-4 hint for the UI), per-provider model overrides, the
/// compatible-mode cache, and the latest connection-test results. Keys
/// themselves live only in `SecureKeyStoring` (the Keychain in production)
/// and are read on demand when an engine is constructed — never cached here.
///
/// Selection policy: a provider becomes selected only once it's configured —
/// a saved key that passes the connection test (the Settings key card selects
/// it on test success). Apple on-device stays active until then, and an
/// unconfigured selection degrades to Apple at engine construction.
@Observable
@MainActor
final class TranslationSettings {
    private(set) var selectedProvider: TranslationProvider {
        didSet { persist(selectedProvider.rawValue, forKey: Self.selectedKey) }
    }

    /// Per-provider chat-model override, stored trimmed. An empty string
    /// means the provider's catalog default (see `effectiveModel(for:)`).
    private(set) var models: [TranslationProvider: String]

    /// Per-provider fast-mode downgrade memory (non-secret): the effective
    /// model string for which the provider last required compatible mode.
    /// A value only applies while it still matches the provider's current
    /// effective model.
    private(set) var compatibleModes: [TranslationProvider: String]

    /// True when the selected DeepL key came from the free tier (`:fx`
    /// suffix) — drives the "DeepL (Free)" label. Non-secret.
    private(set) var deeplIsFreeTier: Bool {
        didSet { persist(deeplIsFreeTier, forKey: Self.deeplFreeKey) }
    }

    /// The DeepL subscription tier behind the stored key. It stays unknown
    /// while no key is stored — the tier cannot be known until one is — so
    /// the provider row reads plain "DeepL" until then.
    var deepLTier: TranslationTier.DeepLTier {
        guard hasKey(for: .deepl) else { return .unknown }
        return deeplIsFreeTier ? .free : .pro
    }

    /// Selected translation target (the source stays fixed `ja`). Persisted
    /// as the raw BCP-47 code; unknown codes fall back to English on load.
    /// Restart-only: a new target applies at the next session start.
    private(set) var targetLanguage: TargetLanguage {
        didSet { persist(targetLanguage.code, forKey: Self.targetLanguageKey) }
    }

    /// Which engine the transcript row's re-translate button uses. Persisted;
    /// unknown raw values fall back to the session engine on load.
    private(set) var retranslateEngine: RetranslateEngine {
        didSet { persist(retranslateEngine.rawValue, forKey: Self.retranslateEngineKey) }
    }

    /// Whether retried rows render their "· via <engine>" provenance marker.
    /// User-editable (the settings card binds it), persisted.
    var showsRetranslateMarker: Bool {
        didSet { persist(showsRetranslateMarker, forKey: Self.retranslateMarkerKey) }
    }

    /// Airborne-sentence bound for whole-session archive runs only; the
    /// live Queue and the per-row re-translate lane stay serial. Shipped
    /// default four; an absent or invalid stored value loads four.
    var archiveConcurrencyLevel: ArchiveConcurrencyLevel {
        didSet { persist(archiveConcurrencyLevel.rawValue, forKey: Self.archiveConcurrencyKey) }
    }

    /// Observed so views update on `removeKey`/`setTestResult`; dictionary
    /// assignment routes through the property setter, firing observation.
    private(set) var hasKey: [TranslationProvider: Bool]
    private(set) var keyHints: [TranslationProvider: String]
    private(set) var testResults: [TranslationProvider: ConnectionTestResult]

    private let defaults: UserDefaults
    private let keys: SecureKeyStoring

    private static let selectedKey = "translation.selectedProvider"
    private static let legacyOpenRouterModelKey = "translation.openRouterModel"
    private static let deeplFreeKey = "translation.deeplFreeTier"
    private static let targetLanguageKey = "translation.targetLanguage"
    private static let retranslateEngineKey = "translation.retranslateEngine"
    private static let retranslateMarkerKey = "translation.retranslateMarker"
    private static let archiveConcurrencyKey = "translation.archiveConcurrency"
    /// The one per-provider defaults-key template: every per-provider
    /// field persists under `translation.<kind>.<providerRawValue>`. The
    /// kind strings are the persisted-key contract and must not change.
    private static func key(_ kind: String, provider: TranslationProvider) -> String {
        "translation.\(kind).\(provider.rawValue)"
    }

    /// Writes one non-secret value to defaults. The single funnel for
    /// persisted settings writes outside `init` (where `self` is not yet
    /// fully initialized), so a field's in-memory and persisted forms
    /// cannot drift apart.
    private func persist(_ value: String, forKey key: String) {
        defaults.set(value, forKey: key)
    }

    private func persist(_ value: Bool, forKey key: String) {
        defaults.set(value, forKey: key)
    }

    private func persist(_ value: Int, forKey key: String) {
        defaults.set(value, forKey: key)
    }

    /// - Parameters:
    ///   - defaults: injectable for tests (unique suite per test).
    ///   - keys: injectable for tests (in-memory stand-in for the Keychain).
    ///     Nil (production default) uses the Keychain in release builds; dev
    ///     builds get a no-op store instead — the dev-signed binary can't
    ///     read items saved by the release app, so every Keychain read would
    ///     pop an access prompt. With no readable key, dev always runs the
    ///     Apple on-device engine.
    init(defaults: UserDefaults = .standard, keys: (any SecureKeyStoring)? = nil) {
        self.defaults = defaults
        #if DEBUG
            self.keys = keys ?? DevNoopKeyStore()
        #else
            self.keys = keys ?? KeychainStore()
        #endif

        // One-time migration from the single OpenRouter model field: seed
        // the per-provider key, then drop the legacy key so later launches
        // never resurrect a stale value.
        if defaults.object(forKey: Self.key("model", provider: .openrouter)) == nil,
           let legacyModel = defaults.string(forKey: Self.legacyOpenRouterModelKey)
        {
            defaults.set(legacyModel, forKey: Self.key("model", provider: .openrouter))
            defaults.removeObject(forKey: Self.legacyOpenRouterModelKey)
        }

        let selected = defaults.string(forKey: Self.selectedKey)
            .flatMap(TranslationProvider.init(rawValue:)) ?? .apple
        selectedProvider = selected
        deeplIsFreeTier = defaults.bool(forKey: Self.deeplFreeKey)
        targetLanguage = defaults.string(forKey: Self.targetLanguageKey)
            .map(TargetLanguage.init(code:)) ?? .english
        retranslateEngine = defaults.string(forKey: Self.retranslateEngineKey)
            .flatMap(RetranslateEngine.init(rawValue:)) ?? .session
        showsRetranslateMarker = (defaults.object(forKey: Self.retranslateMarkerKey) as? Bool) ?? true
        archiveConcurrencyLevel = (defaults.object(forKey: Self.archiveConcurrencyKey) as? Int)
            .flatMap(ArchiveConcurrencyLevel.init(rawValue:)) ?? .four

        var hasKey: [TranslationProvider: Bool] = [:]
        var keyHints: [TranslationProvider: String] = [:]
        var testResults: [TranslationProvider: ConnectionTestResult] = [:]
        var loadedModels: [TranslationProvider: String] = [:]
        var loadedCompatibleModes: [TranslationProvider: String] = [:]
        for provider in TranslationProvider.allCases {
            let stored = defaults.bool(forKey: Self.key("hasKey", provider: provider))
            // Cross-check the flag against the actual key store: a flag
            // without a key (or vice versa) degrades to the truth.
            hasKey[provider] = stored && self.keys.readKey(for: provider.rawValue) != nil
            keyHints[provider] = defaults.string(forKey: Self.key("keyHint", provider: provider))
            if let raw = defaults.string(forKey: Self.key("testResult", provider: provider)) {
                testResults[provider] = Self.decodeTestResult(raw)
            }
            loadedModels[provider] = (defaults.string(forKey: Self.key("model", provider: provider)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let storedMode = defaults.string(forKey: Self.key("compatibleMode", provider: provider)) {
                loadedCompatibleModes[provider] = storedMode
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        self.hasKey = hasKey
        self.keyHints = keyHints
        self.testResults = testResults
        models = loadedModels
        compatibleModes = loadedCompatibleModes
    }

    // MARK: - Provider models

    /// The stored model override for `provider`; empty means the provider's
    /// catalog default (see `effectiveModel(for:)`).
    func model(for provider: TranslationProvider) -> String {
        models[provider] ?? ""
    }

    /// Stores a model override. A change to the *effective* model retires
    /// the provider's compatible-mode memory unless that memory already
    /// names the new effective model.
    func setModel(_ model: String, for provider: TranslationProvider) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousEffective = effectiveModel(for: provider)
        models[provider] = trimmed
        persist(trimmed, forKey: Self.key("model", provider: provider))
        let newEffective = effectiveModel(for: provider)
        guard newEffective != previousEffective,
              compatibleModes[provider] != newEffective
        else { return }
        clearCompatibleMode(for: provider)
    }

    /// The model the engine actually sends: the stored override, or the
    /// provider's catalog default when the override is empty. Trimming here
    /// keeps the wire model and the reasoning-policy match identical even for
    /// a legacy value written before the field was normalized.
    func effectiveModel(for provider: TranslationProvider) -> String {
        let stored = model(for: provider)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? provider.defaultModel : stored
    }

    /// True only while the cached downgrade still names the provider's
    /// current effective model — a model change invalidates the memory.
    func isCompatibleMode(for provider: TranslationProvider) -> Bool {
        compatibleModes[provider] == effectiveModel(for: provider)
    }

    /// Records that `model` required the compatible (reasoning-free)
    /// request shape for `provider`. Persisted, non-secret.
    func setCompatibleMode(for provider: TranslationProvider, model: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        compatibleModes[provider] = trimmed
        persist(trimmed, forKey: Self.key("compatibleMode", provider: provider))
    }

    /// Persists a downgrade discovered by a live engine. The engine may
    /// outlive the settings it was built from, so the fact only lands while
    /// its captured credential is still stored and its model is still the
    /// effective one — a late completion must not resurrect a removed cache
    /// or clobber a newer entry after a key rotation.
    func recordLiveCompatibleMode(
        for provider: TranslationProvider, model: String, probedKey: String
    ) {
        guard key(for: provider) == probedKey,
              effectiveModel(for: provider) == model
        else { return }
        setCompatibleMode(for: provider, model: model)
    }

    /// Removes the provider's compatible-mode memory.
    func clearCompatibleMode(for provider: TranslationProvider) {
        compatibleModes[provider] = nil
        defaults.removeObject(forKey: Self.key("compatibleMode", provider: provider))
    }

    /// Removes the provider's compatible-mode memory only while it names
    /// `model` — a fast-mode success is evidence for that model alone.
    func clearCompatibleMode(
        for provider: TranslationProvider, ifModelMatches model: String
    ) {
        guard compatibleModes[provider] == model else { return }
        clearCompatibleMode(for: provider)
    }

    // MARK: - Key management

    func hasKey(for provider: TranslationProvider) -> Bool {
        hasKey[provider] ?? false
    }

    /// A provider is configured only once its stored key has passed the
    /// connection probe. A key that was never probed or whose latest probe
    /// failed reads as unconfigured even though it stays stored for retry.
    func isConfigured(for provider: TranslationProvider) -> Bool {
        hasKey(for: provider) && testResult(for: provider) == .success
    }

    /// Last-4 hint shown after saving ("•••• ab12"). Nil until a key is
    /// saved; nil again on removal.
    func keyHint(for provider: TranslationProvider) -> String? {
        keyHints[provider]
    }

    /// Reads the key from the secure store on demand (engine construction,
    /// connection tests). Never cached.
    func key(for provider: TranslationProvider) -> String? {
        guard hasKey(for: provider) else { return nil }
        return keys.readKey(for: provider.rawValue)
    }

    /// Writes the key to the secure store and records the non-secret
    /// `hasKey` flag + last-4 hint. Selection is unchanged — the Settings
    /// key card selects the provider when the post-save connection test
    /// succeeds.
    func saveKey(_ key: String, for provider: TranslationProvider) throws(KeychainStoreError) {
        try keys.saveKey(key, for: provider.rawValue)
        hasKey[provider] = true
        let suffix = key.suffix(4)
        keyHints[provider] = suffix.isEmpty ? nil : String(suffix)
        persist(true, forKey: Self.key("hasKey", provider: provider))
        if suffix.isEmpty {
            defaults.removeObject(forKey: Self.key("keyHint", provider: provider))
        } else {
            persist(String(suffix), forKey: Self.key("keyHint", provider: provider))
        }
        if provider == .deepl {
            deeplIsFreeTier = DeepLEngine.isFreeTier(key)
        }
        // The new key starts unverified; its probe owns the configured status.
        setTestResult(nil, for: provider)
    }

    /// Removes the key and its non-secret traces. Removing the selected
    /// provider's key falls back to Apple — an unconfigured provider can't
    /// stay active, and the settings view's selection observer re-attaches
    /// the on-device engine immediately.
    func removeKey(for provider: TranslationProvider) {
        keys.deleteKey(for: provider.rawValue)
        hasKey[provider] = false
        keyHints[provider] = nil
        if provider == .deepl {
            deeplIsFreeTier = false
        }
        persist(false, forKey: Self.key("hasKey", provider: provider))
        defaults.removeObject(forKey: Self.key("keyHint", provider: provider))
        clearCompatibleMode(for: provider)
        setTestResult(nil, for: provider)
        if selectedProvider == provider {
            select(.apple)
        }
        // The persisted re-translate selection must stay resolvable in
        // Settings (only configured providers are listed there); click-time
        // unavailability is then only the Apple-fast cold start.
        if retranslateEngine.provider == provider {
            selectRetranslate(.session)
        }
    }

    // MARK: - Selection

    /// Persists the picker selection.
    func select(_ provider: TranslationProvider) {
        selectedProvider = provider
    }

    /// Persists the re-translate engine selection (the settings card).
    /// Deliberately not a `select` overload: the two enums share case names
    /// (`google`, `deepl`), which would make every `.google` call site
    /// ambiguous.
    func selectRetranslate(_ engine: RetranslateEngine) {
        retranslateEngine = engine
    }

    /// Persists the target-language picker selection. Restart-only: engines
    /// and the Apple config read the value at the next session start; no
    /// mid-session re-translation is wired.
    func select(_ target: TargetLanguage) {
        targetLanguage = target
    }

    // MARK: - Connection tests

    func testResult(for provider: TranslationProvider) -> ConnectionTestResult? {
        testResults[provider]
    }

    /// Records the latest Test-button outcome (nil clears it).
    func setTestResult(_ result: ConnectionTestResult?, for provider: TranslationProvider) {
        testResults[provider] = result
        if let raw = result.map(Self.encodeTestResult) {
            persist(raw, forKey: Self.key("testResult", provider: provider))
        } else {
            defaults.removeObject(forKey: Self.key("testResult", provider: provider))
        }
    }

    // MARK: - Active-engine description

    /// Truthful description of the engine currently in use, including the
    /// Apple-fallback latch ("DeepL (Free) — fallback active") and the
    /// selected target ("Apple (NMT) → English"; "Apple Intelligence →
    /// English" once the probe reports the strategy installed). The Apple
    /// label names Apple Intelligence only while the OS reported the
    /// high-fidelity strategy installed for the current pair
    /// (`appleHighFidelity`); otherwise it names the on-device model. The
    /// base label prefers the attached provider (`attachedProvider`) over
    /// the picker so it never names an engine that isn't actually running;
    /// nil (nothing external attached, or no session yet) falls back to the
    /// picker selection. Driven by published state
    /// (`translationFallbackActive`, `activeExternalProvider`), never
    /// re-derived from the picker alone.
    func activeEngineDescription(
        fallbackActive: Bool,
        attachedProvider: TranslationProvider? = nil,
        appleHighFidelity: Bool = false
    ) -> String {
        let provider = attachedProvider ?? selectedProvider
        // The subscription tier is a **provider** fact, and it stays
        // unknown while no key is stored — the row must never claim a
        // tier the app cannot know. (`deeplIsFreeTier` alone cannot
        // tell "no key" from "a pro key": both are false.)
        var label = provider.tier(
            appleHighFidelity: appleHighFidelity, deepLTier: deepLTier
        ).name
        if provider.isLLM {
            label += " · \(effectiveModel(for: provider))"
        }
        label += " → \(targetLanguage.displayName)"
        if fallbackActive, provider.isExternal {
            label += " — fallback active"
        }
        return label
    }

    // MARK: - Test-result persistence (non-secret)

    private static func encodeTestResult(_ result: ConnectionTestResult) -> String {
        switch result {
        case .success: "success"
        case let .failure(message): "failure:\(message)"
        }
    }

    private static func decodeTestResult(_ raw: String) -> ConnectionTestResult? {
        if raw == "success" {
            return .success
        }
        if raw.hasPrefix("failure:") {
            return .failure(String(raw.dropFirst("failure:".count)))
        }
        return nil
    }
}

#if DEBUG
    /// Dev-only `SecureKeyStoring` that never touches the Keychain: saves are
    /// discarded and reads always return nil, so dev builds pin translation to
    /// the Apple on-device engine and no Keychain access prompt ever fires.
    private struct DevNoopKeyStore: SecureKeyStoring {
        func saveKey(_ key: String, for providerID: String) {}

        func readKey(for providerID: String) -> String? {
            nil
        }

        func deleteKey(for providerID: String) {}
    }
#endif
