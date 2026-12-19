import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests `AppModel` session-control guards, translation wiring, and the
/// session-controller callbacks on the main actor. The `start()`/`begin()`
/// flow itself is covered over injected factories in `AppModelSessionTests`;
/// the default factories (real live capture) stay production-only here.
/// Export delegation lives in `AppModelExportTests`.
@MainActor
@Suite("AppModel session control", Tier2Trait())
struct AppModelTests {

    // MARK: - Fixtures

    private let translationText = "Test"

    // MARK: - Helpers

    /// Awaits the launch-time model check so phase assertions are
    /// deterministic. The check itself is stubbed (`initialModelResolve`):
    /// the real locator SHA-256-hashes the dev GGUF and feeds the engine
    /// warm-up — real blocking work that starves the cooperative pool under
    /// parallel test execution. Flow coverage over scripted doubles lives in
    /// `AppModelSessionTests`.
    private func makeSUT() async -> AppModel {
        let model = makeIdleModel(suite: "test.AppModelControl")
        await model.initialModelCheck?.value
        return model
    }

    // MARK: - stop() guards

    @Test(
        "stop is a no-op outside the live phases",
        arguments: [SessionPhase.idle, .needsModel, .failed("boom")]
    )
    func stopOutsideLivePhasesIsNoOp(phase: SessionPhase) async {
        let model = await makeSUT()
        model.phase = phase

        model.stop()

        #expect(model.phase == phase)
        #expect(model.stopTask == nil, "a refused stop must not leave a teardown task behind")
    }

    // MARK: - stop() teardown

    @Test(
        "stop winds every live phase down to idle and resets translation status",
        arguments: [SessionPhase.starting, .running, .sourceLost]
    )
    func stopWindsDownToIdle(phase: SessionPhase) async {
        let model = await makeSUT()
        model.phase = phase
        model.translationSession.publishStatus(.translating)

        model.stop()

        #expect(model.phase == .stopping)
        #expect(await pollUntil { model.phase == .idle }, "stop winds down to idle")
        #expect(model.translationSession.translationStatus == .idle, "the teardown parks the status")
    }

    // MARK: - retry()

    @Test("retry creates a configuration when none exists and again on a retry")
    func retryCreatesAndReplacesConfig() async {
        let model = await makeSUT()
        model.translationSession.translationConfig = nil

        model.translationSession.retry()
        #expect(model.translationSession.translationConfig != nil)

        model.translationSession.retry()
        #expect(model.translationSession.translationConfig != nil)
    }

    // MARK: - Sentence handling

    @Test("a sentence appends an entry and enqueues translation")
    func onSentenceAppendsAndEnqueues() async {
        let model = await makeSUT()
        let sentence = makeSentence()

        model.sessionController.onSentence?(sentence)

        #expect(model.pane.entries.count == 1)
        #expect(model.pane.entries.first?.sentence == sentence)
        // The queue holds the untranslated sentence, so a bounded drain
        // times out instead of completing immediately.
        let drained = await model.translationQueue.drain(timeout: 0.05)
        #expect(!drained)
    }

    @Test("sentences append in arrival order")
    func onSentenceKeepsOrder() async {
        let model = await makeSUT()

        model.sessionController.onSentence?(makeSentence(index: 0))
        model.sessionController.onSentence?(makeSentence(index: 1))

        #expect(model.pane.entries.map(\.sentence.index) == [0, 1])
    }

    // MARK: - applyTranslation(index:translation:)

    @Test("a translation appends to the entry with the matching index")
    func applyTranslationAppendsWhenKnown() async {
        let model = await makeSUT()
        model.sessionController.onSentence?(makeSentence(index: 7))

        model.applyTranslation(
            index: 7, translation: SentenceTranslation(lang: "en", text: translationText)
        )

        #expect(model.pane.entries[0].translations == [
            SentenceTranslation(lang: "en", text: translationText)
        ])
        #expect(model.pane.entries[0].joinedTranslations == translationText)
    }

    @Test("a translation for an unknown index is ignored")
    func applyTranslationNoOpWhenUnknown() async {
        let model = await makeSUT()
        model.sessionController.onSentence?(makeSentence(index: 7))

        model.applyTranslation(index: 99, translation: SentenceTranslation(lang: "en", text: translationText))

        #expect(model.pane.entries[0].translations == [])
        #expect(model.pane.entries[0].joinedTranslations == nil)
    }

    // MARK: - Transcript revision

    @Test("entriesRevision tracks structure and landingRevision tracks landings")
    func entriesRevisionTracksWrites() async {
        let model = await makeSUT()
        let start = model.pane.entriesRevision
        let startLanding = model.pane.landingRevision

        model.sessionController.onSessionBegin?()
        #expect(model.pane.entriesRevision == start + 1, "session-begin clear")

        model.sessionController.onSentence?(makeSentence(index: 0))
        #expect(model.pane.entriesRevision == start + 2, "append")

        model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "en", text: translationText)
        )
        #expect(
            model.pane.entriesRevision == start + 2,
            "a landing is not a structural change: every rows reader must stay put"
        )
        #expect(model.pane.landingRevision == startLanding + 1, "the landing carries its own signal")

        model.pane.append(makeSentence(index: 1))
        #expect(model.pane.entriesRevision == start + 3, "append")

        model.pane.beginLiveSession()
        #expect(model.pane.entriesRevision == start + 4, "live clear")
    }

    @Test("an ordinary landing wakes neither the row plan nor the rows")
    func landingWakesNeitherRowPlanNorRows() async {
        let model = await makeSUT()
        model.sessionController.onSessionBegin?()
        model.sessionController.onSentence?(makeSentence(index: 0))
        let markers = ObservedValuesRecorder(read: { model.retranslate.pendingRetranslations })
        let rows = ObservedValuesRecorder(read: { model.pane.entries })

        model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "en", text: translationText)
        )
        await flushObservations()

        #expect(markers.values.isEmpty, "an ordinary landing has no marker to retire")
        #expect(
            rows.values.isEmpty,
            "and the transcript body's rows dependency stays asleep"
        )

        // The recorders are live: the next structural change wakes them.
        model.sessionController.onSentence?(makeSentence(index: 1))
        await flushObservations()
        #expect(rows.values.count == 1, "an append does wake the rows reader")

        // The marker channel is live too: a marker write wakes the same read.
        model.retranslate.markPending(5, laneOwned: false)
        await flushObservations()
        #expect(markers.values.count == 1, "a marker write does wake the plan's reader")
        model.retranslate.clearMarkers(at: 5)
    }

    @Test("a landed translation reaches the landing-inclusive rows and export")
    func landingReachesExport() async {
        let model = await makeSUT()
        model.sessionController.onSessionBegin?()
        model.sessionController.onSentence?(makeSentence(index: 0))

        model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "en", text: translationText)
        )

        #expect(model.pane.entriesIncludingLandings.first?.joinedTranslations == translationText)
        #expect(model.exportText().contains(translationText), "export reads the row snapshot")
    }

    // MARK: - Capture errors

    @Test(
        "a capture error while live marks the source lost and posts the capture.lost toast",
        arguments: [
            (phase: SessionPhase.running, message: "stream died"),
            (phase: .starting, message: "stream died during start"),
        ]
    )
    func onCaptureErrorMarksSourceLostWhenLive(phase: SessionPhase, message: String) async {
        let model = await makeSUT()
        model.phase = phase

        model.sessionController.onCaptureError?(message)

        #expect(model.phase == .sourceLost)
        let toast = model.toasts.toasts.first { toast in toast.key == ToastKey.captureLost }
        #expect(toast?.style == .redPersistent)
        #expect(toast?.body == message)
        #expect(toast?.action?.label == "Restart capture")
    }

    @Test("a capture error while idle is ignored")
    func onCaptureErrorIgnoredWhenIdle() async {
        let model = await makeSUT()
        model.phase = .idle

        model.sessionController.onCaptureError?("stream died")

        #expect(model.phase == .idle)
        #expect(model.toasts.toasts.isEmpty)
    }

    // MARK: - HUD & overlay visibility

    @Test("showing the HUD applies the translation-open default; hiding it leaves the overlay alone")
    func hudVisibilityAppliesTranslationOpenDefault() async {
        let model = await makeSUT()
        model.toggleTranslationOverlay()

        model.showHUD()
        #expect(!model.translationOverlayVisible, "showing the HUD applies the closed-by-default setting")

        model.toggleTranslationOverlay()

        model.hideHUD()
        #expect(model.translationOverlayVisible, "hiding the HUD leaves the overlay visible")

        model.showHUD()
        #expect(!model.translationOverlayVisible, "re-showing the HUD re-applies the default")
    }

    @Test("flipping hudVisible posts the HUD visibility notification")
    func hudVisibleFlipPostsNotification() async {
        let model = await makeSUT()
        let flips = Mutex(0)
        let observer = NotificationCenter.default.addObserver(
            forName: .mimidasuHUDVisibilityDidChange, object: model, queue: nil
        ) { _ in flips.withLock { count in count += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        model.showHUD()
        // Showing an already-shown HUD is a no-op for observers too.
        model.showHUD()
        model.hideHUD()

        #expect(flips.withLock { count in count } == 2)
    }

    @Test("anyOverlayVisible tracks either overlay")
    func anyOverlayVisibleTracksEitherOverlay() async {
        let model = await makeSUT()

        #expect(!model.anyOverlayVisible)

        model.showHUD()
        #expect(model.anyOverlayVisible)

        model.hideHUD()
        model.toggleTranslationOverlay()
        #expect(model.anyOverlayVisible)
    }

    @Test("toggling overlays from all-closed opens the HUD only")
    func togglingOverlaysFromClosedOpensHUDOnly() async {
        let model = await makeSUT()

        model.toggleOverlays()

        #expect(model.hudVisible)
        #expect(!model.translationOverlayVisible)
    }

    @Test("toggling overlays closes everything from any open state")
    func togglingOverlaysClosesEverythingFromAnyOpenState() async {
        let model = await makeSUT()

        model.showHUD()
        model.toggleOverlays()

        #expect(!model.hudVisible)
        #expect(!model.translationOverlayVisible)

        model.toggleTranslationOverlay()
        model.toggleOverlays()

        #expect(!model.hudVisible)
        #expect(!model.translationOverlayVisible)

        model.showHUD()
        model.toggleTranslationOverlay()
        model.toggleOverlays()

        #expect(!model.hudVisible)
        #expect(!model.translationOverlayVisible)
    }

    // MARK: - Session controller wiring

    @Test("session begin clears the transcript state")
    func onSessionBeginClearsTranscriptState() async {
        let model = await makeSUT()
        model.sessionController.onSentence?(makeSentence())
        model.hudPinnedIndex = 3

        model.sessionController.onSessionBegin?()

        #expect(model.pane.entries.isEmpty)
        #expect(model.hudPinnedIndex == nil)
    }

    @Test("engine chosen publishes the engine info")
    func onEngineChosenPublishesEngineInfo() async {
        let model = await makeSUT()
        let url = URL(fileURLWithPath: "/tmp/model.gguf")

        model.sessionController.onEngineChosen?(true, url, nil)

        #expect(model.engineIsMock)
        #expect(model.modelURL == url)
    }

    @Test("an engine error surfaces as an asr.warning toast")
    func onEngineErrorSurfacesAsWarningToast() async {
        let model = await makeSUT()

        model.sessionController.onEngineError?("engine broke")

        let toast = model.toasts.toasts.first { toast in toast.key == ToastKey.asrWarning }
        #expect(toast?.style == .yellowAuto)
        #expect(toast?.body == "engine broke")
    }

    @Test("no-audio detection posts the audio.none warning with a settings action")
    func onNoAudioDetectedPostsWarning() async {
        let model = await makeSUT()

        model.sessionController.onNoAudioDetected?()

        let toast = model.toasts.toasts.first { toast in toast.key == ToastKey.noAudio }
        #expect(toast?.style == .redPersistent)
        #expect(toast?.action?.label == "Open System Settings")
    }

    @Test("audio detection dismisses the audio.none warning")
    func onAudioDetectedDismissesWarning() async {
        let model = await makeSUT()
        model.sessionController.onNoAudioDetected?()

        model.sessionController.onAudioDetected?()

        #expect(!model.toasts.toasts.contains { toast in toast.key == ToastKey.noAudio })
    }

    @Test("stop clears all toasts")
    func stopClearsToasts() async {
        let model = await makeSUT()
        model.phase = .running
        model.sessionController.onEngineError?("engine broke")
        #expect(!model.toasts.toasts.isEmpty)

        model.stop()
        #expect(await pollUntil { model.phase == .idle }, "stop winds down to idle")

        #expect(model.toasts.toasts.isEmpty)
    }

    // MARK: - refreshModelAvailability / start() guards

    @Test("model discovery recovers a needs-model session when a model resolves")
    func refreshModelAvailabilityRecoversFromNeedsModel() async {
        let model = await makeSUT()
        model.phase = .needsModel

        await model.refreshModelAvailability(resolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") })

        #expect(model.phase == .idle)
        #expect(!model.isCheckingModel)
    }

    @Test("model discovery marks needs-model when nothing resolves")
    func refreshModelAvailabilityNeedsModelWhenNothingResolves() async {
        let model = await makeSUT()
        model.phase = .idle

        await model.refreshModelAvailability(resolve: { _ in nil })

        #expect(model.phase == .needsModel)
        #expect(model.modelURL == nil)
        #expect(!model.isCheckingModel)
    }

    @Test("start is a no-op while the model check is in flight")
    func startWhileCheckingModelIsNoOp() async {
        let model = await makeSUT()
        model.phase = .idle
        // Park the check inside `resolve` so `isCheckingModel` stays live
        // until the gate opens: the flag can never flip back to false
        // between the wait and the `start()` assertion (a bare yield-spin
        // raced the check's completion and could spin forever).
        let gate = SyncPark()
        let check = Task {
            await model.refreshModelAvailability(resolve: { _ in
                gate.park()
                return nil
            })
        }
        #expect(await pollUntil { model.isCheckingModel })

        model.start()

        #expect(model.phase == .idle)
        gate.open()
        await check.value
        #expect(!model.isCheckingModel)
        #expect(!gate.timedOut, "the model-check gate opened before its deadline")
    }

    @Test("start is a no-op when not idle")
    func startWhenNotIdleIsNoOp() async {
        let model = await makeSUT()
        model.phase = .running

        model.start()

        #expect(model.phase == .running)
    }

    // MARK: - App termination

    @Test("the app-terminate notification stops a running session")
    func terminateNotificationStopsRunningSession() async {
        // A private center: posting on the shared `.default` center would
        // stop every other live `AppModel` running in parallel tests.
        let notifications = NotificationCenter()
        let model = makeIdleModel(
            suite: "test.AppModelControl", willTerminateNotifications: notifications
        )
        await model.initialModelCheck?.value
        model.phase = .running

        notifications.post(name: .mimidasuAppWillTerminate, object: nil)
        #expect(await pollUntil { model.phase == .idle }, "the terminate notification stops the session")
    }

    @Test("toggleHUD flips the HUD both ways")
    func toggleHUDFlipsBothWays() async {
        let model = await makeSUT()

        let wasVisible = model.hudVisible
        model.toggleHUD()
        #expect(model.hudVisible == !wasVisible)
        model.toggleHUD()
        #expect(model.hudVisible == wasVisible)
    }

    @Test("a bare construction falls back to the production probe and removal defaults")
    func bareConstructionUsesProductionDefaults() async {
        let model = AppModel(
            translationSettings: isolatedTranslationSettings(suite: "test.AppModelDefaults"),
            overlaySettings: isolatedOverlaySettings(suite: "test.AppModelDefaults"),
            asrModelSettings: isolatedASRModelSettings(suite: "test.AppModelDefaults"),
            favorites: isolatedFavorites(),
            archive: isolatedArchive(),
            dictionaryPreparation: DictionaryPreparation(
                prepare: { throw CancellationError() },
                prepareJMDict: { throw CancellationError() },
                jmdictSearchDegradation: { nil }
            ),
            initialModelResolve: { _ in nil }
        )

        await model.initialModelCheck?.value
        #expect(!model.hudVisible, "construction completes with the HUD hidden")
    }
}

/// The translation-open-by-default HUD cases, split from the main
/// declaration at the type-body-length gate.
extension AppModelTests {

    /// A model over overlay settings with the translation-open-by-default
    /// setting preset, for the open-by-default HUD cases.
    private func makeOverlaySUT(translationOpenByDefault: Bool) async -> AppModel {
        let suite = "test.AppModelControl.overlayDefault"
        let overlaySettings = isolatedOverlaySettings(suite: suite)
        overlaySettings.translationOpenByDefault = translationOpenByDefault
        let model = makeIdleModel(suite: suite, overlaySettings: overlaySettings)
        await model.initialModelCheck?.value
        return model
    }

    @Test("showing the HUD opens the translation overlay when the default is on")
    func showingHUDOpensTranslationOverlayWhenDefaultOn() async {
        let model = await makeOverlaySUT(translationOpenByDefault: true)

        model.showHUD()

        #expect(model.translationOverlayVisible, "the HUD appearance applies the open-by-default setting")
    }

    @Test("toggling overlays from all-closed opens both when the default is on")
    func togglingOverlaysFromClosedOpensBothWhenDefaultOn() async {
        let model = await makeOverlaySUT(translationOpenByDefault: true)

        model.toggleOverlays()

        #expect(
            model.hudVisible && model.translationOverlayVisible,
            "the master switch opens the HUD and the translation overlay follows its default"
        )
    }

    @Test("toggling overlays from any-open closes both and the default does not reopen the translation overlay")
    func togglingOverlaysFromOpenClosesBothAndDefaultDoesNotReopen() async {
        let model = await makeOverlaySUT(translationOpenByDefault: true)
        model.showHUD()

        model.toggleOverlays()

        #expect(
            !model.hudVisible && !model.translationOverlayVisible,
            "closing wins over the open-by-default setting"
        )
    }

    @Test("reshowing the HUD reapplies an open-by-default setting over a manually closed overlay")
    func reshowingHUDReappliesOpenDefault() async {
        let model = await makeOverlaySUT(translationOpenByDefault: true)
        model.showHUD()
        model.hideTranslationOverlay()
        model.hideHUD()

        model.showHUD()

        #expect(model.translationOverlayVisible, "the next HUD appearance applies the default again")
    }
}
