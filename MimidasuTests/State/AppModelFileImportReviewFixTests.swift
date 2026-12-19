import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Regression tests for the review fixes: staging entry refusals, the
/// manual-kick lock card, availability publishing under a mid-refresh lock, the
/// prompt-keep failure toast, and the job-side identity/quit/classify
/// semantics.
@MainActor
@Suite("AppModel file import review fixes", Tier2Trait())
struct AppModelFileImportReviewFixTests {

    private func wavURL(in directory: TemporaryDirectory, named name: String) throws -> URL {
        let url = directory.fileURL(name)
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)
        return url
    }

    // MARK: - Entry refusals

    @Test("staging while models are checking refuses with the loading toast")
    func entryRefusalModelsLoading() throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav")
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.loading", archive: isolatedArchive()
        )
        model.isCheckingModel = true

        model.stageImportedFile(url: url, securityScoped: false)

        #expect(model.importStaging == nil)
        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportEntryRefused }
        #expect(card?.style == .yellowAuto)
        #expect(card?.body == "Wait a moment while models finish loading, then try again.")
    }

    @Test("staging with no model on disk refuses with the download toast")
    func entryRefusalNoModelOnDisk() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav")
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.nomodel", archive: isolatedArchive()
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        #expect(model.modelAvailability.isEmpty)
        #expect(!model.isCheckingModel)

        model.stageImportedFile(url: url, securityScoped: false)

        #expect(model.importStaging == nil)
        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportEntryRefused }
        #expect(card?.body == "Download a model to get started.")
    }

    @Test("staging during a live session refuses with the end-session toast")
    func entryRefusalLiveSession() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav")
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.live",
            archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .running
        // Both refusals apply; the live-session reason must outrank the
        // models-still-checking one.
        model.isCheckingModel = true

        model.stageImportedFile(url: url, securityScoped: false)

        #expect(model.importStaging == nil)
        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportEntryRefused }
        #expect(card?.body == "End the current session before importing a file.")
    }

    @Test("staging behind a pending disclosure sheet refuses silently")
    func entryRefusalDisclosureIsSilent() async throws {
        let directory = try TemporaryDirectory()
        let url = try wavURL(in: directory, named: "tone.wav")
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.disclosure",
            archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.translationSession.providerAwaitingDisclosure = .archiveTranslation(
            .deepl, lang: "en", session: 1, presenter: .mainWindow
        )

        model.stageImportedFile(url: url, securityScoped: false)

        #expect(model.importStaging == nil)
        #expect(model.toasts.toasts.isEmpty, "the modal sheet takes focus; no second surface")
    }

    // MARK: - Manual kick under lock

    @Test("a manual translation request under the import lock posts the sticky card")
    func manualKickLockedPostsStickyCard() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportReviewFix.kick"
        )

        model.requestArchiveTranslation(
            engine: .appleFast, lang: "en", sessionID: 1, presenter: .mainWindow
        )

        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportManualKick }
        #expect(card?.style == .yellowPersistent)
        #expect(card?.title == "Translation unavailable during import")
        #expect(card?.body.contains("transcribing an imported file") == true)
        #expect(!model.archiveTranslationJob.activity.isBusy, "zero claims under lock")
    }

    @Test("retry-failed under the import lock posts the same sticky card")
    func retryLockedPostsStickyCard() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportReviewFix.retry"
        )

        model.retryFailedArchiveTranslation()

        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportManualKick }
        #expect(card?.title == "Translation unavailable during import")
        #expect(!model.archiveTranslationJob.activity.isBusy)
    }

    // MARK: - Deferred refresh under lock

    @Test("an adopt whose refresh races the lock refreshes availability without selecting")
    func adoptRacingLockDuringRefreshRefreshesWithoutSelecting() async throws {
        let directory = try TemporaryDirectory()
        let directoryURL = directory.url
        let gate = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.adoptrace",
            archive: isolatedArchive(),
            initialModelResolve: { choice in
                let call = calls.withLock { current -> Int in
                    current += 1
                    return current
                }
                if call > 3 {
                    gate.wait()
                }
                return directoryURL.appendingPathComponent("\(choice.rawValue).gguf")
            }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        model.asrModelSettings.select(.haas)

        model.modelAvailability = [:]
        let adopt = Task { await model.adoptDownloadedModel(.lite) }
        #expect(await pollUntil { calls.withLock { current in current } >= 4 })

        // The lock engages while the adopt's refresh is parked.
        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        for _ in 0 ..< 3 {
            gate.signal()
        }
        await adopt.value

        #expect(model.asrModelSettings.selected == .haas, "nothing selected under lock")
        #expect(model.modelAvailability[.lite]
            == directoryURL.appendingPathComponent("\(ASRModelChoice.lite.rawValue).gguf"),
            "availability published under lock")
        #expect(model.pendingModelRefresh, "the refresh tail deferred under lock")

        model.importStaging = nil
        for _ in 0 ..< 6 {
            gate.signal()
        }
        await model.drainDeferredModelRefresh()

        #expect(!model.pendingModelRefresh)
        #expect(model.asrModelSettings.selected == .haas,
                "the drained release selects nothing — the adopt intent was dropped")
    }

    @Test("a drain under a second staging re-defers its tail")
    func drainUnderSecondStagingRedefersTail() async throws {
        let directory = try TemporaryDirectory()
        let directoryURL = directory.url
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.drainbreak",
            archive: isolatedArchive(),
            initialModelResolve: { choice in
                directoryURL.appendingPathComponent("\(choice.rawValue).gguf")
            }
        )
        await model.initialModelCheck?.value
        model.phase = .idle

        let sentinel = AppModelFileImportLockFixtures.tempFileURL()
        model.modelAvailability = [.lite: sentinel]
        model.modelURL = sentinel
        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        model.pendingModelRefresh = true

        // The drain's fresh pass races the staged import: availability
        // publishes, but the tail re-defers behind the lock.
        await model.drainDeferredModelRefresh()

        #expect(model.modelAvailability == [
            .lite: directoryURL.appendingPathComponent("\(ASRModelChoice.lite.rawValue).gguf"),
            .haas: directoryURL.appendingPathComponent("\(ASRModelChoice.haas.rawValue).gguf"),
            .full: directoryURL.appendingPathComponent("\(ASRModelChoice.full.rawValue).gguf")
        ], "availability publishes under lock")
        #expect(model.pendingModelRefresh, "the tail re-deferred behind the lock")
        #expect(model.modelURL == sentinel, "the tail is deferred under lock")
        #expect(model.phase == .idle)
        #expect(model.asrModelSettings.selected == .haas)

        model.importStaging = nil
        await model.drainDeferredModelRefresh()

        #expect(!model.pendingModelRefresh)
        #expect(model.modelURL
            == directoryURL.appendingPathComponent("\(ASRModelChoice.haas.rawValue).gguf"))
    }

    // MARK: - Prompt-keep failure surfacing

    @Test("a kept prompt after a racing producer failure posts the failure card")
    func promptKeepFailureToastViaAppModel() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportReviewFix.promptkeepfail"
        )
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .failure(.createFailed("boom"))
            ]
        }
        asr.configure { state in
            state.onDecode = { [weak model] call in
                guard call == 2, let model else { return }
                let done = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    model.cancelImportRun()
                    done.signal()
                }
                done.wait()
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in state.chunkCount = 130 }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr, decoderOverride: decoder
        )

        await model.pressTranscribe()
        #expect(await pollUntil(timeout: 5) { model.pendingImportDiscardPromptCount == 1 })

        model.respondImportPrompt(keep: true)

        #expect(await pollUntil(timeout: 5) { model.pane.openSessionID != nil })
        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportFailure }
        #expect(card?.title == "Transcription failed")
        #expect(card?.body.contains("after 1 sentence had been saved") == true)
        #expect(card?.body.contains("before any sentences were saved") == false)
        #expect(model.archiveProjection.summaries.first?.status == .interrupted)
    }

    @Test("begin-archive-translation under the import lock posts the sticky card and claims nothing")
    func beginUnderLockPostsCard() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportReviewFix.beginlock"
        )

        model.beginArchiveTranslation(engine: .appleFast, lang: "en", sessionID: 1)

        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportManualKick }
        #expect(card?.title == "Translation unavailable during import")
        #expect(card?.style == .yellowPersistent)
        #expect(!model.archiveTranslationJob.activity.isBusy)
        #expect(model.archiveTranslationJob.lastRun == nil)
    }

    @Test("a deferred refresh drained through a live phase publishes without selecting")
    func deferredRefreshThroughLivePhasePublishesWithoutSelecting() async throws {
        let directory = try TemporaryDirectory()
        let directoryURL = directory.url
        let model = makeIdleModel(
            suite: "test.AppModelFileImportReviewFix.drainlive",
            archive: isolatedArchive(),
            initialModelResolve: { choice in
                directoryURL.appendingPathComponent("\(choice.rawValue).gguf")
            }
        )
        await model.initialModelCheck?.value
        model.phase = .idle

        let url = AppModelFileImportLockFixtures.tempFileURL()
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        model.modelAvailability = [:]
        await model.adoptDownloadedModel(.lite)
        #expect(model.asrModelSettings.selected == .haas, "nothing selects under lock")
        #expect(model.pendingModelRefresh, "the refresh tail deferred under lock")

        model.importStaging = nil
        model.phase = .starting
        await model.drainDeferredModelRefresh()

        #expect(!model.pendingModelRefresh)
        #expect(model.asrModelSettings.selected == .haas)
        #expect(model.phase == .starting)
        #expect(model.modelAvailability[.lite]
            == directoryURL.appendingPathComponent("\(ASRModelChoice.lite.rawValue).gguf"),
            "availability published")

        // The live phase ends: teardown-complete spawns the deferred drain,
        // whose fresh pass runs the deferred tail — observable here as the
        // sentinel `modelURL` returning to the haas URL — and selects nothing.
        let sentinel = AppModelFileImportLockFixtures.tempFileURL()
        model.pendingModelRefresh = true
        model.modelURL = sentinel
        model.phase = .stopping
        model.sessionTeardownDidFinish(at: ContinuousClock.now)

        #expect(await pollUntil(timeout: 5) {
            model.phase == .idle && !model.pendingModelRefresh
                && model.modelURL == directoryURL.appendingPathComponent("\(ASRModelChoice.haas.rawValue).gguf")
                && model.asrModelSettings.selected == .haas
        }, "the teardown-complete drain runs its fresh pass and leaves the idle phase and selection alone")
    }
}

/// The job-side review fixes: stat identity ordering and revalidation,
/// quit-over-discard, interrupted-finalize retry, the silent-window VAD
/// skip, the post-drain finalizing readout, and the entry-time press date.
@MainActor
@Suite("FileImport job review fixes", Tier2Trait())
struct FileImportJobReviewFixTests {

    @Test("the press stat is captured before the probe and rechecked after checkout")
    func statOrderingAndRecheck() async {
        let order = FileImportObservedLog<[String]>([])
        let result = FileImportJobFixtures.probeResult()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            probeFn: { _, _ in
                order.mutate { current in current.append("probe") }
                return .ready(result, route: .audioFile)
            },
            statFn: { _ in
                order.mutate { current in current.append("stat") }
                return FileImportFileStat(sizeBytes: 12345, modificationDate: nil, pathExtension: "m4a")
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { !harness.recorder.terminals.isEmpty })
        #expect(Array(order.value.prefix(2)) == ["stat", "probe"])
        #expect(order.value.count == 3, "stat again at the post-checkout revalidation")
    }

    @Test("a file changed after the press stat restages unavailable with zero decodes")
    func statChangeAfterPressRestagesUnavailable() async {
        let calls = Mutex(0)
        let first = FileImportFileStat(sizeBytes: 12345, modificationDate: nil, pathExtension: "m4a")
        let changed = FileImportFileStat(sizeBytes: 99999, modificationDate: nil, pathExtension: "m4a")
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            statFn: { _ in
                calls.withLock { current in
                    current += 1
                    return current == 1 ? first : changed
                }
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "File unavailable")
        #expect(asr.decodeCalls == 0)
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("an answered discard is honored even when quit latched during the prompt")
    func quitOverDiscardHonorsDelete() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            state.onDecode = { call in
                if call == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { harness.recorder.prompts == [1] })

        harness.job.flags.latchQuit()
        harness.job.resolvePrompt(keep: false)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.discarded] })
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("an interrupted finalize that fails once is retried on the failure path")
    func interruptedFinalizeRetriedOnFailurePath() async {
        let attempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .failure(.createFailed("boom"))
            ]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeInterruptedFn: { _ in
                attempts.withLock { current in
                    current += 1
                    return current > 1
                }
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case .failedWithLanded = harness.recorder.terminals.first else {
            Issue.record("expected failedWithLanded, got \(harness.recorder.terminals)")
            return
        }
        #expect(attempts.withLock { current in current } == 2)
    }

    @Test("an interrupted finalize that fails once is retried on the prompt-keep path")
    func interruptedFinalizeRetriedOnKeepPath() async {
        let slot = FileImportJobSlot()
        let attempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            state.onDecode = { call in
                if call == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeInterruptedFn: { _ in
                attempts.withLock { current in
                    current += 1
                    return current > 1
                }
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { harness.recorder.prompts == [1] })
        harness.job.resolvePrompt(keep: true)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case .interruptedKeep = harness.recorder.terminals.first else {
            Issue.record("expected interruptedKeep, got \(harness.recorder.terminals)")
            return
        }
        #expect(attempts.withLock { current in current } == 2)
    }

    @Test("a silent window never reaches the VAD pass")
    func silentWindowSkipsVAD() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in state.sampleValue = 0 }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(asr.vadCalls == 0)
        #expect(asr.decodeCalls == 0)
        #expect(harness.job.staging.noticeTitle == "No speech detected")
    }

    @Test("the finalizing readout republishes with the drained saved count")
    func finalizingRepublishShowsDrainedCount() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals.count == 1 })
        let finalizing = harness.recorder.snapshots.filter { snapshot in
            snapshot.jobState == .finalizing
        }
        #expect(finalizing.count >= 2, "pre-drain and post-drain finalizing readouts")
        #expect(finalizing.last?.progress?.sentencesSaved == 1)
    }

    @Test("the press date is the entry capture, not a post-probe reading")
    func pressDateIsEntryCapture() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder()
        )
        let fixed = Date(timeIntervalSince1970: 12345)

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en", pressedAt: fixed
        )

        guard case let .ready(prepared) = preparation else {
            Issue.record("expected ready, got \(preparation)")
            return
        }
        #expect(prepared.pressedAt == fixed)
    }

    @Test("one loud second inside a silent minute still reaches the VAD pass")
    func loudSliceReachesVAD() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        // Sixty 1 s serves fill one window. Only serve 30 carries signal
        // (RMS 0.005): a whole-window average (~0.0007) would sit under
        // the silence floor, but the peak 1 s slice clears it.
        decoder.configure { state in
            state.chunkCount = 60
            state.sampleValue = 0
            state.sampleValuesByServe = [30: 0.005]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case .completed = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.vadCalls == 1)
        #expect(asr.decodeCalls == 1)
    }

    @Test("quit latched with the cancel before classification never presents the prompt")
    func quitLatchedWithCancelSkipsPrompt() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            state.onDecode = { call in
                if call == 2 {
                    slot.flags?.latchCancel()
                    slot.flags?.latchQuit()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        // The quit settle still finalizes the landed sentence; the prompt
        // is never presented and no terminal reaches the recorder.
        #expect(await pollUntil(timeout: 5) { !harness.projection.summaries.isEmpty })
        #expect(harness.projection.summaries.first?.status == .interrupted)
        #expect(harness.recorder.prompts.isEmpty)
        #expect(harness.recorder.terminals.isEmpty)
        #expect(harness.recorder.snapshots.allSatisfy { snapshot in snapshot.jobState != .prompting })
    }

    @Test("the preparing state publishes around decoder creation, before transcribing")
    func preparingPublishesBeforeTranscribing() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        let states = harness.recorder.snapshots.map(\.jobState)
        guard let preparing = states.firstIndex(of: .preparing),
              let transcribing = states.firstIndex(of: .transcribing)
        else {
            Issue.record("expected preparing then transcribing, got \(states)")
            return
        }
        #expect(preparing < transcribing, "decoder creation reads preparing, not transcribing")
    }

    @Test("quit latched during the failure finalize settles silently instead of firing the terminal")
    func quitDuringFailureFinalizeSettlesSilently() async {
        let slot = FileImportJobSlot()
        let attempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .failure(.createFailed("boom"))
            ]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeInterruptedFn: { _ in
                attempts.withLock { current in current += 1 }
                slot.flags?.latchQuit()
                return true
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            attempts.withLock { current in current } >= 1
        })
        // Awaiting the producer's end pins the fire point: the quit
        // settle runs inside the producer before it returns.
        _ = await harness.job.finishForQuit(timeout: .seconds(5))
        #expect(harness.recorder.terminals.isEmpty, "no terminal fires into a terminating model")
        #expect(attempts.withLock { current in current } == 2, "the quit settle re-finalizes once")
    }

    @Test("quit latched during the complete finalize keeps the landed finalize and stays silent")
    func quitDuringCompleteFinalizeStaysSilent() async {
        let slot = FileImportJobSlot()
        let attempts = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeCompleteFn: { _, _ in
                attempts.withLock { current in current += 1 }
                slot.flags?.latchQuit()
                return true
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) {
            attempts.withLock { current in current } >= 1
        })
        _ = await harness.job.finishForQuit(timeout: .seconds(5))
        #expect(harness.recorder.terminals.isEmpty, "no terminal fires into a terminating model")
        #expect(attempts.withLock { current in current } == 1, "a landed complete finalize is not re-settled")
    }
}
