import Foundation
@testable import Mimidasu
import Testing

/// Tests the engine-identity types behind the re-translate lane: the
/// selection↔provider mapping, the canonical kind mapping, and the raw
/// values that are load-bearing (persisted selection and JSON export).
@Suite("Retranslate engine identity", Tier2Trait())
struct RetranslateEngineTests {

    @Test("raw values are stable — they are the persisted selection and the JSON export")
    func rawValuesAreStable() {
        #expect(RetranslateEngine.session.rawValue == "session")
        #expect(RetranslateEngine.appleFast.rawValue == "appleFast")
        #expect(RetranslateEngine.appleHighFidelity.rawValue == "appleHighFidelity")
        #expect(RetranslateEngine.google.rawValue == "google")
        #expect(RetranslateEngine.deepl.rawValue == "deepl")
        #expect(RetranslateEngine.openrouter.rawValue == "openrouter")
        #expect(RetranslateEngine.openai.rawValue == "openai")
        #expect(RetranslateEngine.anthropic.rawValue == "anthropic")
        #expect(RetranslateEngine.moonshot.rawValue == "moonshot")
        #expect(RetranslateEngine.zai.rawValue == "zai")
        #expect(RetranslateEngine.deepseek.rawValue == "deepseek")
        #expect(RetranslateEngine.xai.rawValue == "xai")
        #expect(RetranslateEngine.opencodeGo.rawValue == "opencodeGo")
        #expect(RetranslateEngine.opencodeConsole.rawValue == "opencodeConsole")

        #expect(TranslationEngineKind.appleHighFidelity.rawValue == "appleHighFidelity")
        #expect(TranslationEngineKind.appleFast.rawValue == "appleFast")
        #expect(TranslationEngineKind.google.rawValue == "google")
        #expect(TranslationEngineKind.deepl.rawValue == "deepl")
        #expect(TranslationEngineKind.openrouter.rawValue == "openrouter")
        #expect(TranslationEngineKind.openai.rawValue == "openai")
        #expect(TranslationEngineKind.anthropic.rawValue == "anthropic")
        #expect(TranslationEngineKind.moonshot.rawValue == "moonshot")
        #expect(TranslationEngineKind.zai.rawValue == "zai")
        #expect(TranslationEngineKind.deepseek.rawValue == "deepseek")
        #expect(TranslationEngineKind.xai.rawValue == "xai")
        #expect(TranslationEngineKind.opencodeGo.rawValue == "opencodeGo")
        #expect(TranslationEngineKind.opencodeConsole.rawValue == "opencodeConsole")
    }

    @Test("the gateway raw values round-trip through Codable", arguments: [
        (RetranslateEngine.opencodeGo, TranslationEngineKind.opencodeGo, #""opencodeGo""#),
        (RetranslateEngine.opencodeConsole, TranslationEngineKind.opencodeConsole, #""opencodeConsole""#)
    ])
    func gatewayCodableRoundTrip(
        selection: RetranslateEngine, kind: TranslationEngineKind, raw: String
    ) throws {
        let decodedSelection = try JSONDecoder().decode(
            RetranslateEngine.self, from: Data(raw.utf8)
        )
        #expect(decodedSelection == selection)
        let decodedKind = try JSONDecoder().decode(
            TranslationEngineKind.self, from: Data(raw.utf8)
        )
        #expect(decodedKind == kind)
        let encoded = try #require(
            try String(
                bytes: JSONEncoder().encode(decodedSelection),
                encoding: .utf8
            )
        )
        #expect(encoded == raw)
    }

    @Test("the on-device selections name no provider")
    func onDeviceSelectionsNameNoProvider() {
        #expect(RetranslateEngine.session.provider == nil)
        #expect(RetranslateEngine.appleFast.provider == nil)
        #expect(RetranslateEngine.appleHighFidelity.provider == nil)
    }

    @Test("external selections map to their provider and back")
    func externalSelectionsMapToProviders() {
        #expect(RetranslateEngine.google.provider == .google)
        #expect(RetranslateEngine.deepl.provider == .deepl)
        #expect(RetranslateEngine.openrouter.provider == .openrouter)
        #expect(RetranslateEngine.openai.provider == .openai)
        #expect(RetranslateEngine.anthropic.provider == .anthropic)
        #expect(RetranslateEngine.moonshot.provider == .moonshot)
        #expect(RetranslateEngine.zai.provider == .zai)
        #expect(RetranslateEngine.deepseek.provider == .deepseek)
        #expect(RetranslateEngine.xai.provider == .xai)
        #expect(RetranslateEngine.opencodeGo.provider == .opencodeGo)
        #expect(RetranslateEngine.opencodeConsole.provider == .opencodeConsole)

        #expect(RetranslateEngine(provider: .apple) == nil)
        #expect(RetranslateEngine(provider: .google) == .google)
        #expect(RetranslateEngine(provider: .deepl) == .deepl)
        #expect(RetranslateEngine(provider: .openrouter) == .openrouter)
        #expect(RetranslateEngine(provider: .openai) == .openai)
        #expect(RetranslateEngine(provider: .anthropic) == .anthropic)
        #expect(RetranslateEngine(provider: .moonshot) == .moonshot)
        #expect(RetranslateEngine(provider: .zai) == .zai)
        #expect(RetranslateEngine(provider: .deepseek) == .deepseek)
        #expect(RetranslateEngine(provider: .xai) == .xai)
        #expect(RetranslateEngine(provider: .opencodeGo) == .opencodeGo)
        #expect(RetranslateEngine(provider: .opencodeConsole) == .opencodeConsole)
    }

    @Test("kind mapping names no kind for Apple — the live Apple identity is probed")
    func kindMappingSkipsApple() {
        #expect(TranslationEngineKind(provider: .apple) == nil)
        #expect(TranslationEngineKind(provider: .google) == .google)
        #expect(TranslationEngineKind(provider: .deepl) == .deepl)
        #expect(TranslationEngineKind(provider: .openrouter) == .openrouter)
        #expect(TranslationEngineKind(provider: .openai) == .openai)
        #expect(TranslationEngineKind(provider: .anthropic) == .anthropic)
        #expect(TranslationEngineKind(provider: .moonshot) == .moonshot)
        #expect(TranslationEngineKind(provider: .zai) == .zai)
        #expect(TranslationEngineKind(provider: .deepseek) == .deepseek)
        #expect(TranslationEngineKind(provider: .xai) == .xai)
        #expect(TranslationEngineKind(provider: .opencodeGo) == .opencodeGo)
        #expect(TranslationEngineKind(provider: .opencodeConsole) == .opencodeConsole)
    }

    @Test("the new re-translate selections name their engine kinds")
    func newSelectionsNameTheirKinds() {
        #expect(RetranslateEngine.openai.kind == .openai)
        #expect(RetranslateEngine.anthropic.kind == .anthropic)
        #expect(RetranslateEngine.moonshot.kind == .moonshot)
        #expect(RetranslateEngine.zai.kind == .zai)
        #expect(RetranslateEngine.deepseek.kind == .deepseek)
        #expect(RetranslateEngine.xai.kind == .xai)
        #expect(RetranslateEngine.opencodeGo.kind == .opencodeGo)
        #expect(RetranslateEngine.opencodeConsole.kind == .opencodeConsole)
    }

    @Test("disclosure intents identify themselves for the sheet and name their provider")
    func disclosureIntentsIdentifyThemselves() {
        #expect(PendingCloudDisclosure.providerSwitch(.deepl).id == "switch.deepl")
        #expect(PendingCloudDisclosure.retranslateEngine(.deepl).id == "retranslate.deepl")
        #expect(
            PendingCloudDisclosure.providerSwitch(.deepl).id
                != PendingCloudDisclosure.retranslateEngine(.deepl).id,
            "the two intents never collide as sheet identities"
        )

        #expect(PendingCloudDisclosure.providerSwitch(.openrouter).provider == .openrouter)
        #expect(PendingCloudDisclosure.retranslateEngine(.google).provider == .google)
    }
}
