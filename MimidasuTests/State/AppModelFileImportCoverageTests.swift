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
@Suite("AppModel file import coverage", Tier2Trait())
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

        model.modelAvailability = [.haas: resolvedModel(.haas, url: url)]
        #expect(model.seededImportPicks().modelChoice == .haas)
        model.modelAvailability = [.full: resolvedModel(.full, url: url)]
        #expect(model.seededImportPicks().modelChoice == .full)
        model.modelAvailability = [:]
        #expect(model.seededImportPicks().modelChoice == .lite, "nothing on disk keeps the selection")
    }

    /// An idle model on isolated settings with the given persisted
    /// re-translate engine and selected live provider.
    private func seededPicksModel(
        suite: String, engine: RetranslateEngine, provider: TranslationProvider
    ) -> AppModel {
        let settings = isolatedTranslationSettings(suite: suite)
        settings.selectRetranslate(engine)
        settings.select(provider)
        return makeIdleModel(suite: suite, translationSettings: settings, archive: isolatedArchive())
    }

    @Test("seeded picks resolve a session engine to the selected DeepL provider")
    func seededPicksSessionResolvesDeepl() {
        let model = seededPicksModel(
            suite: "test.AppModelFileImportCoverage.seededDeepl", engine: .session, provider: .deepl
        )
        #expect(model.seededImportPicks().provider == .deepl)
    }

    @Test("seeded picks resolve a session engine to Apple fast under the Apple provider")
    func seededPicksSessionResolvesAppleFast() {
        let model = seededPicksModel(
            suite: "test.AppModelFileImportCoverage.seededApple", engine: .session, provider: .apple
        )
        #expect(model.seededImportPicks().provider == .appleFast)
    }

    @Test("seeded picks preserve an explicit persisted engine over the selected provider")
    func seededPicksPreserveExplicitEngine() {
        let model = seededPicksModel(
            suite: "test.AppModelFileImportCoverage.seededExplicit", engine: .google, provider: .deepl
        )
        #expect(model.seededImportPicks().provider == .google)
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

    @Test("a swap during the initial probe is ignored and the staged file still lands ready")
    func swapDuringInitialProbeIgnored() async throws {
        let directory = try TemporaryDirectory()
        let first = try wavURL(in: directory, named: "first.wav", seconds: 0.5)
        let missing = directory.fileURL("missing.wav")
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.swapprobe", archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle

        model.stageImportedFile(url: first, securityScoped: false)
        #expect(model.importStaging?.isProbing == true)
        model.swapStagedFile(url: missing, securityScoped: false)
        #expect(model.importStaging?.fileName == "first.wav", "the initial probe's file stands")
        #expect(model.importStaging?.isProbing == true, "the refused swap starts no second probe")

        #expect(await pollUntil(timeout: resultTimeout) { model.importStaging?.isProbing == false })
        guard case .ready = model.importStaging?.probeOutcome else {
            Issue.record("the initial probe must land ready")
            return
        }
        #expect(model.importStaging?.swapRejection == nil)
        #expect(model.importStagedURL == first)
    }

    @Test("a failed swap rejection clears on press and never masks the restage notice")
    func failedSwapRejectionClearedOnPressRestage() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportCoverage.swapperst"
        )
        model.swapStagedFile(
            url: URL(fileURLWithPath: "/tmp/mimidasu-import-missing-swap.m4a"),
            securityScoped: false
        )
        #expect(await pollUntil(timeout: resultTimeout) { model.importStaging?.isProbing == false })
        #expect(model.importStaging?.swapRejection == .unreadable)
        #expect(model.importStaging?.fileName == "mimidasu-import-lock-fixture.m4a")

        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([])]
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr
        )

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: resultTimeout) {
            model.importStaging?.noticeTitle == "No speech detected"
        })
        #expect(model.importStaging?.swapRejection == nil, "the stale rejection is cleared")
        #expect(model.importStaging?.jobState == .staged)
    }

    @Test("a press-time probe failure clears a stale swap rejection and shows its own failure")
    func pressProbeFailureClearsStaleSwapRejection() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportCoverage.swapprobe"
        )
        model.swapStagedFile(
            url: URL(fileURLWithPath: "/tmp/mimidasu-import-missing-swap.m4a"),
            securityScoped: false
        )
        #expect(await pollUntil(timeout: resultTimeout) { model.importStaging?.isProbing == false })
        #expect(model.importStaging?.swapRejection == .unreadable)
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.probeFn = { _, _ in .failed(.noAudioTrack) }
        model.fileImportSeams = seams

        await model.pressTranscribe()

        #expect(model.importStaging?.swapRejection == nil)
        #expect(model.importStaging?.failureReason == .noAudioTrack)
        #expect(model.importStaging?.probeOutcome == .failed(.noAudioTrack))
        #expect(model.importStaging?.jobState == .staged)
        #expect(model.fileImportJob == nil)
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
            return CheckedOutImportEngine(engine: asr, release: {})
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

/// Checkout-diagnostics scoping under and around the import lock, plus the
/// rail-cancel journeys for checkout and decoder preparation.
@MainActor
@Suite("AppModel file import checkout and run-state edges", Tier2Trait())
struct AppModelFileImportCheckoutEdgeTests {

    @Test("a checkout resolved for a different model leaves the active failure and mock state")
    func checkoutResolvedForOtherModelIsIgnored() {
        let model = makeIdleModel(
            suite: "test.AppModelFileImportCoverage.checkoutother", archive: isolatedArchive()
        )
        let active = URL(fileURLWithPath: "/tmp/models/balanced.gguf")
        let other = URL(fileURLWithPath: "/tmp/models/lite.gguf")
        model.modelURL = active
        model.engineIsMock = true
        model.asrEngineFailure = .createFailed("boom")

        model.sessionController.onCheckoutResolved?(false, other)
        #expect(model.engineIsMock)
        #expect(model.asrEngineFailure == .createFailed("boom"))
        #expect(model.modelURL == active)

        let equivalent = URL(fileURLWithPath: "/tmp/models/../models/balanced.gguf")
        model.sessionController.onCheckoutResolved?(false, equivalent)
        #expect(!model.engineIsMock)
        #expect(model.asrEngineFailure == nil)
        #expect(model.modelURL == active, "the Settings-owned model URL is untouched")
    }

    enum EngineUnavailableScope {
        case importPickUnderLock
        case beginInProgress

        var failureMessage: String {
            switch self {
            case .importPickUnderLock: "lite missing"
            case .beginInProgress: "Engine checkout refused while a session start is in progress"
            }
        }

        @MainActor func apply(to model: AppModel) {
            switch self {
            case .importPickUnderLock:
                model.importStaging?.picks.modelChoice = .lite
            case .beginInProgress:
                model.sessionController.resident.beginInProgress = true
            }
        }

        @MainActor func clear(on model: AppModel) {
            switch self {
            case .importPickUnderLock:
                model.importStaging?.picks.modelChoice = .haas
            case .beginInProgress:
                model.sessionController.resident.beginInProgress = false
            }
        }
    }

    @Test(
        "a scoped checkout refusal leaves live engine health alone until the scope clears",
        arguments: [EngineUnavailableScope.importPickUnderLock, .beginInProgress]
    )
    func scopedCheckoutRefusalLeavesEngineHealthAlone(scope: EngineUnavailableScope) {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportCoverage.\(scope)"
        )
        let failure = ASREngineError.createFailed(scope.failureMessage)
        model.asrModelSettings.select(.haas)
        model.engineIsMock = true
        scope.apply(to: model)

        model.sessionController.onEngineUnavailable?(failure)
        #expect(model.asrEngineFailure == nil, "the scoped refusal stays off the live surface")
        #expect(model.engineIsMock, "the ignored refusal leaves the mock label untouched")

        scope.clear(on: model)
        model.sessionController.onEngineUnavailable?(failure)
        #expect(model.asrEngineFailure == failure, "the unscoped refusal still updates engine health")
        #expect(!model.engineIsMock)
    }

    enum CancelGatePoint {
        case checkoutGate
        case makeDecoderGate
    }

    @Test(
        "a cancel during checkout or decoder preparation moves to cancelling then restages the file",
        arguments: [CancelGatePoint.checkoutGate, .makeDecoderGate]
    )
    func cancelDuringGateMovesToCancellingAndRestages(point: CancelGatePoint) async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let suite = switch point {
        case .checkoutGate: "test.AppModelFileImportRunCoverage.cancelcheckout"
        case .makeDecoderGate: "test.AppModelFileImportRunCoverage.cancelprepare"
        }
        let model = AppModelFileImportLockFixtures.stagedModel(url: url, suite: suite)
        let gate = AsyncGate()
        let decoder = FileImportFakeDecoder()
        let asr = FileImportFakeASR()
        switch point {
        case .checkoutGate:
            model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
                model: model, checkoutGate: gate
            )
        case .makeDecoderGate:
            asr.configure { state in
                state.spans = [(startS: 0, endS: 2)]
                state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
            }
            model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
                model: model, asrOverride: asr, decoderOverride: decoder,
                makeDecoderFn: { _, _, _ in
                    await gate.wait()
                    return decoder
                }
            )
        }

        await model.pressTranscribe()
        #expect(await pollUntil { gate.isEntered })
        switch point {
        case .checkoutGate:
            #expect(model.importStaging?.jobState == .checkingOut)
        case .makeDecoderGate:
            #expect(model.importStaging?.jobState == .preparing)
        }

        model.cancelImportRun()
        #expect(model.importStaging?.jobState == .cancelling)
        if point == .makeDecoderGate {
            #expect(model.importStaging?.progress?.jobState == .cancelling)
        }
        gate.open()

        #expect(await pollUntil(timeout: resultTimeout) {
            model.importStaging?.jobState == .staged
                && model.importStaging?.noticeTitle == "Transcription cancelled"
        })
        switch point {
        case .checkoutGate:
            #expect(model.importStaging != nil, "the staged file returns, not an emptied pane")
            #expect(model.fileImportJob == nil)
            #expect(model.archiveProjection.summaries.isEmpty)
        case .makeDecoderGate:
            #expect(model.importStaging != nil, "the staged panel returns, never the empty pane")
            #expect(model.importStaging?.progress == nil)
            #expect(model.fileImportJob == nil)
            #expect(asr.decodeCalls == 0)
            #expect(model.archiveProjection.summaries.isEmpty)
        }
    }

    @Test("failed-with-landed copy points to the archive window when auto-open fails")
    func failedWithLandedOpenFailureUsesArchiveWindowCopy() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportCoverage.failedopen"
        )
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .failure(.createFailed("boom"))
            ]
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr,
            finalizeInterruptedFn: { sessionID in
                let landed = model.archiveProjection.finalizeInterrupted(session: sessionID)
                model.phase = .running
                return landed
            }
        )

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: resultTimeout) {
            model.toasts.toasts.contains { toast in toast.key == ToastKey.fileImportInterrupted }
        })
        let openCard = model.toasts.toasts.first { toast in
            toast.key == ToastKey.fileImportOpenUnavailable
        }
        #expect(openCard?.title == "Transcript could not be opened")
        let toast = model.toasts.toasts.first { toast in
            toast.key == ToastKey.fileImportInterrupted
        }
        #expect(toast?.title == "Transcription interrupted")
        #expect(toast?.body.contains("saved 1 sentence") == true)
        #expect(toast?.body.contains("open it from the archive window") == true)
        #expect(toast?.body.contains("transcript is open") == false)
        #expect(toast?.body.contains("toolbar above") == false)
    }
}
