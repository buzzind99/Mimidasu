import Foundation
@testable import Mimidasu
import Testing

/// Tests `AppModel`'s ASR model selection: the Balanced default, per-choice
/// availability caching, and the `selectModel` gating (only a downloaded +
/// verified model, never mid-session) with re-resolve + auto-select on a
/// Settings download. The launch check itself is stubbed
/// (`initialModelResolve`): the real locator SHA-256-hashes up to ~1.2 GB —
/// real blocking work tests must never trigger.
@MainActor
@Suite("AppModel model selection", Tier2Trait())
struct AppModelModelSelectionTests {

    // MARK: - Helpers

    private func makeSUT(
        resolve: @escaping @Sendable (ASRModelChoice) -> URL? = { _ in nil }
    ) async -> AppModel {
        let model = makeIdleModel(suite: "test.AppModelSelection", initialModelResolve: resolve)
        await model.initialModelCheck?.value
        return model
    }

    // MARK: - Defaults / availability

    @Test("model discovery caches availability for every choice")
    func refreshCachesAvailabilityPerChoice() async {
        let model = await makeSUT()
        let liteURL = URL(fileURLWithPath: "/tmp/lite.gguf")
        let haasURL = URL(fileURLWithPath: "/tmp/haas.gguf")
        let fullURL = URL(fileURLWithPath: "/tmp/full.gguf")

        await model.refreshModelAvailability(resolve: { choice in
            switch choice {
            case .lite: liteURL
            case .haas: haasURL
            case .full: fullURL
            }
        })

        #expect(model.modelAvailability.mapValues(\.url)
            == [.lite: liteURL, .haas: haasURL, .full: fullURL])
        #expect(model.modelURL == haasURL, "the active choice's URL becomes modelURL")
    }

    // MARK: - selectModel

    @Test("selectModel persists the choice and re-resolves into modelURL")
    func selectModelPersistsAndReresolves() async {
        let liteURL = URL(fileURLWithPath: "/tmp/lite.gguf")
        let haasURL = URL(fileURLWithPath: "/tmp/haas.gguf")
        let model = await makeSUT(resolve: { choice in choice == .haas ? haasURL : liteURL })
        model.phase = .idle

        model.selectModel(.lite)
        #expect(
            await pollUntil { model.asrModelSettings.selected == .lite && model.modelURL == liteURL },
            "selecting lite re-resolves into modelURL"
        )

        model.selectModel(.haas)
        #expect(
            await pollUntil { model.asrModelSettings.selected == .haas && model.modelURL == haasURL },
            "selecting haas re-resolves into modelURL"
        )

        #expect(model.asrModelSettings.selected == .haas)
        #expect(model.modelURL == haasURL)
        #expect(model.phase == .idle)
    }

    @Test("selectModel refuses a model that has not resolved")
    func selectModelRequiresAvailability() async {
        let model = await makeSUT()
        let liteURL = URL(fileURLWithPath: "/tmp/lite.gguf")
        await model.refreshModelAvailability(resolve: { choice in choice == .lite ? liteURL : nil })
        model.phase = .idle

        model.selectModel(.full)

        #expect(model.asrModelSettings.selected == .haas, "an unverified model cannot be selected")
    }

    @Test("selectModel is disabled while a session is live or stopping")
    func selectModelDisabledMidSession() async {
        let model = await makeSUT()
        let fullURL = URL(fileURLWithPath: "/tmp/full.gguf")
        await model.refreshModelAvailability(resolve: { _ in fullURL })

        for phase in [
            SessionPhase.starting, .running, .sourceLost, .paused, .stopping
        ] {
            model.phase = phase

            model.selectModel(.full)

            #expect(model.asrModelSettings.selected == .haas, "selection must be gated on \(phase)")
        }
        #expect(model.modelURL == fullURL, "the mid-session refusal must not disturb the active model")
    }

    // MARK: - Settings download completion

    @Test("adoptDownloadedModel refreshes availability and auto-selects the new model")
    func adoptDownloadedModelSelects() async {
        let fullURL = URL(fileURLWithPath: "/tmp/full.gguf")
        let model = await makeSUT(resolve: { choice in choice == .full ? fullURL : nil })
        model.phase = .idle

        await model.adoptDownloadedModel(.full)

        #expect(model.asrModelSettings.selected == .full)
        #expect(model.modelURL == fullURL)
        #expect(model.modelAvailability[.full]?.url == fullURL)
    }

    @Test("adoptDownloadedModel mid-session refreshes availability without changing the active model")
    func adoptDownloadedModelMidSessionRefreshesWithoutSelecting() async {
        let liteURL = URL(fileURLWithPath: "/tmp/lite.gguf")
        let haasURL = URL(fileURLWithPath: "/tmp/haas.gguf")
        let fullURL = URL(fileURLWithPath: "/tmp/full.gguf")
        let model = await makeSUT(resolve: { choice in
            switch choice {
            case .lite: liteURL
            case .haas: haasURL
            case .full: fullURL
            }
        })

        for phase in [
            SessionPhase.starting, .running, .sourceLost, .paused, .stopping
        ] {
            model.phase = phase
            model.modelAvailability.removeValue(forKey: .lite)

            await model.adoptDownloadedModel(.lite)

            #expect(model.asrModelSettings.selected == .haas, "selection must be gated on \(phase)")
            #expect(model.modelAvailability[.lite]?.url == liteURL)
            #expect(model.modelURL == haasURL, "the refresh must not disturb the active model on \(phase)")
            #expect(model.phase == phase, "the refresh's phase move must not touch \(phase)")
        }
    }
}
