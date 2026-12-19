import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Coverage journeys over the real `AppModel` file-import entry points:
/// staging and its eager probe, swap preserve/replace, seeded picks,
/// pick-edit freezing, staging cancels (including the preflight abort),
/// the degraded-store press refusal, the production seams' checkout
/// failure, and the checkout-resolved wiring. The run-gate journeys live
/// in the sibling suite below.
@MainActor
@Suite("AppModel file import coverage")
struct AppModelFileImportCoverageTests {

    private func wavURL(in directory: TemporaryDirectory, named name: String, seconds: Double) throws -> URL {
        let url = directory.fileURL(name)
        try writeFileImportWAV(url: url, seconds: seconds, tone: true)
        return url
    }

    @Test("staging probes eagerly, seeds picks, and adopts the probed file")
    func stageProbesSeedsAndAdopts() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav", seconds: 0.5)
        let settings = isolatedTranslationSettings(suite: "test.AppModelFileImportCoverage.stage")
        settings.selectRetranslate(.session)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.stage",
            translationSettings: settings,
            archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.asrModelSettings.select(.lite)

        model.stageImportedFile(url: url, securityScoped: false)
        #expect(model.importStaging?.isProbing == true)

        #expect(await pollUntil { model.importStaging?.isProbing == false })
        let staging = try #require(model.importStaging)
        guard case .ready = staging.probeOutcome else {
            Issue.record("expected ready probe, got \(String(describing: staging.probeOutcome))")
            return
        }
        #expect(staging.fileName == "tone.wav")
        #expect((400 ... 600).contains(staging.durationMS ?? -1))
        #expect(staging.trackReadout?.contains("Linear PCM") == true)
        #expect(staging.formatReadout == "WAV")
        #expect(staging.failureReason == nil)
        #expect(staging.picks.modelChoice == .lite, "the on-disk Settings selection seeds")
        #expect(staging.picks.provider == .appleFast, "a persisted session selection maps to Apple fast")
        #expect(staging.picks.translateAfter)
        #expect(staging.picks.targetLang == "en")
        #expect(model.importStagedURL == url)
        #expect(model.importAccess != nil)
    }

    @Test("seeded picks fall back by preference order when the selection is absent")
    func seededPicksPreferenceFallbacks() {
        let url = URL(fileURLWithPath: "/tmp/model.gguf")
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.seeded", archive: isolatedArchive()
        )
        model.asrModelSettings.select(.lite)

        model.modelAvailability = [.haas: url]
        #expect(model.seededImportPicks().modelChoice == .haas)
        model.modelAvailability = [.full: url]
        #expect(model.seededImportPicks().modelChoice == .full)
        model.modelAvailability = [:]
        #expect(model.seededImportPicks().modelChoice == .lite, "nothing on disk keeps the selection")
    }

    @Test("staging refuses a second file and refuses while live")
    func stageGuards() async throws {
        let directory = try TemporaryDirectory()
        let first = try wavURL(in: directory, named: "first.wav", seconds: 0.5)
        let second = try wavURL(in: directory, named: "second.wav", seconds: 0.5)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.guards", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle

        model.stageImportedFile(url: first, securityScoped: false)
        model.stageImportedFile(url: second, securityScoped: false)
        #expect(await pollUntil { model.importStaging?.isProbing == false })
        #expect(model.importStaging?.fileName == "first.wav")

        let live = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.guardsLive", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await live.initialModelCheck?.value
        live.phase = .running
        live.stageImportedFile(url: first, securityScoped: false)
        #expect(live.importStaging == nil)
    }

    @Test("a valid swap replaces the staging; an invalid swap preserves it with the reason")
    func swapValidAndInvalid() async throws {
        let directory = try TemporaryDirectory()
        let first = try wavURL(in: directory, named: "first.wav", seconds: 0.5)
        let second = try wavURL(in: directory, named: "second.wav", seconds: 1.0)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.swap", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.stageImportedFile(url: first, securityScoped: false)
        #expect(await pollUntil { model.importStaging?.isProbing == false })

        model.swapStagedFile(url: second, securityScoped: false)
        #expect(await pollUntil { model.importStaging?.fileName == "second.wav" })
        #expect((900 ... 1100).contains(model.importStaging?.durationMS ?? -1))
        #expect(model.importStagedURL == second)

        model.swapStagedFile(url: directory.fileURL("missing.wav"), securityScoped: false)
        #expect(await pollUntil { model.importStaging?.isProbing == false })
        #expect(model.importStaging?.swapRejection == .unreadable)
        #expect(model.importStaging?.fileName == "second.wav", "the prior staging survives")
        guard case .ready = model.importStaging?.probeOutcome else {
            Issue.record("prior ready probe outcome must survive the invalid swap")
            return
        }
        #expect(model.importStaging?.durationMS != nil)
    }

    @Test("a failed staging probe shows its reason with no meta")
    func stageProbeFailure() async throws {
        let directory = try TemporaryDirectory()
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.probefail", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle

        model.stageImportedFile(url: directory.fileURL("missing.wav"), securityScoped: false)

        #expect(await pollUntil { model.importStaging?.isProbing == false })
        #expect(model.importStaging?.failureReason == .unreadable)
        #expect(model.importStaging?.probeOutcome == .failed(.unreadable))
        #expect(model.importStaging?.durationMS == nil)
        #expect(model.importStaging?.trackReadout == nil)
    }

    @Test("pick edits freeze while probing and apply once staged")
    func updatePicksFreezeAndApply() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav", seconds: 0.5)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.picks", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.stageImportedFile(url: url, securityScoped: false)
        let seeded = model.importStaging?.picks

        var edited = seeded ?? FileImportPicks(
            modelChoice: .lite, targetLang: "de", provider: .deepl
        )
        edited.provider = .deepl
        edited.targetLang = "de"
        model.updateStagingPicks(edited)
        #expect(model.importStaging?.picks == seeded, "frozen mid-probe")

        #expect(await pollUntil { model.importStaging?.isProbing == false })
        model.updateStagingPicks(edited)
        #expect(model.importStaging?.picks == edited)
    }

    @Test("cancel staging before the press abandons to the empty pane and kills the probe")
    func cancelStagingAbandons() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav", seconds: 0.5)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.cancel", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.stageImportedFile(url: url, securityScoped: false)

        model.cancelStaging()
        #expect(model.importStaging == nil)
        #expect(model.importAccess == nil)
        #expect(model.importStagedURL == nil)

        try? await Task.sleep(for: .milliseconds(300))
        #expect(model.importStaging == nil, "the abandoned probe never publishes")
        model.cancelStaging()
        #expect(model.importStaging == nil)
    }

    @Test("cancel during preflight aborts the press back to staged with no checkout")
    func cancelDuringPreflightAbortsPress() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportCoverage.preflight"
        )
        let gate = AsyncGate()
        let checkoutLog = FileImportObservedLog<[Bool]>([])
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let result = FileImportJobFixtures.probeResult()
        seams.probeFn = { _, _ in
            await gate.wait()
            return .ready(result, route: .audioFile)
        }
        seams.checkoutFn = { _, _ in
            checkoutLog.mutate { current in current.append(true) }
            return asr
        }
        model.fileImportSeams = seams

        let press = Task { await model.pressTranscribe() }
        #expect(await pollUntil { model.importStaging?.jobState == .preflight })
        model.cancelStaging()
        #expect(model.importStaging?.jobState == .staged)
        gate.open()
        await press.value

        #expect(model.fileImportJob == nil)
        #expect(model.importStaging?.jobState == .staged)
        #expect(checkoutLog.value.isEmpty, "an aborted press never checks out")
    }

    @Test("press with a degraded archive store refuses in place with its notice")
    func pressDegradedStoreNotice() async {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore()
        defer { cleanup() }
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.degraded", archive: store
        )
        model.phase = .idle
        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        model.importStagedURL = url

        await model.pressTranscribe()

        #expect(model.importStaging?.noticeTitle == "Archive unavailable")
        #expect(model.importStaging?.jobState == .staged)
        #expect(model.fileImportJob == nil)
    }

    @Test("the production seams restage with the model copy when checkout fails")
    func productionSeamsCheckoutFailureRestages() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav", seconds: 0.5)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.production",
            archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/no-such-model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.stageImportedFile(url: url, securityScoped: false)
        #expect(await pollUntil { model.importStaging?.isProbing == false })

        await model.pressTranscribe()

        #expect(await pollUntil { model.importStaging?.noticeTitle == "Couldn’t prepare the model" })
        #expect(model.importStaging?.jobState == .staged)
        #expect(model.fileImportJob == nil)
    }

    @Test("a resolved checkout clears the engine failure and mock state")
    func checkoutResolvedClearsFailureState() {
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.checkout", archive: isolatedArchive()
        )
        let sentinel = URL(fileURLWithPath: "/tmp/sentinel.gguf")
        model.modelURL = sentinel
        model.engineIsMock = true
        model.asrEngineFailure = .createFailed("boom")

        model.sessionController.onCheckoutResolved?(false, sentinel)

        #expect(!model.engineIsMock)
        #expect(model.asrEngineFailure == nil)
        #expect(model.modelURL == sentinel, "the Settings-owned model URL is untouched")
    }

    @Test("an app model built on the default model seams still initializes")
    func initWithDefaultModelSeams() async {
        let model = AppModel(
            translationSettings: isolatedTranslationSettings(
                suite: "test.AppModelFileImportCoverage.defaults"
            ),
            overlaySettings: isolatedOverlaySettings(suite: "test.AppModelFileImportCoverage.defaults"),
            asrModelSettings: isolatedASRModelSettings(suite: "test.AppModelFileImportCoverage.defaults"),
            favorites: isolatedFavorites(),
            archive: isolatedArchive(),
            initialModelResolve: { _ in nil }
        )
        await model.initialModelCheck?.value
        #expect(model.phase == .needsModel)
    }
}
