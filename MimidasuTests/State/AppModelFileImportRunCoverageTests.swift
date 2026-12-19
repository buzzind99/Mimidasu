import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The press journeys: happy-path auto-open with and without the phase-2
/// kick, the prompt through the app model, token-plus-death discard, the
/// finalize-lost and failed-with-landed terminals, the open-unavailable
/// card, and both quit-hook branches at shutdown.
@MainActor
@Suite("AppModel file import run coverage", Tier2Trait())
struct AppModelFileImportRunCoverageTests {

    /// A staged model whose run parks after its first window persisted
    /// (serve 65 of 1 s chunks; a window is 60 serves), ready for a
    /// mid-run cancel through the app model.
    private func promptableModel(suite: String) -> (AppModel, AsyncGate) {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url, suite: suite)
        let gate = AsyncGate()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()])
            ]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 70
            state.gate = gate
            state.gateAtServe = 65
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr, decoderOverride: decoder
        )
        return (model, gate)
    }

    @Test("a toggle-on Apple press auto-opens and kicks the bulk run")
    func pressHappyPathAutoOpensAndKicks() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.kick",
            provider: .appleFast, translateAfter: true
        )
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model)

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: 5) { model.pane.openSessionID != nil })
        #expect(model.importStaging == nil, "the lock released at the terminal stretch")
        #expect(model.pane.entries.count == 1)
        #expect(await pollUntil(timeout: 5) {
            model.archiveTranslationJob.activity.isBusy
                || model.archiveTranslationJob.lastRun != nil
        }, "the toggle-on kick claimed the bulk run")
        model.cancelArchiveTranslation()
    }

    @Test("a toggle-off press auto-opens without kicking")
    func pressToggleOffDoesNotKick() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.toggleoff",
            provider: .appleFast, translateAfter: false
        )
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model)

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: 5) { model.pane.openSessionID != nil })
        #expect(model.pane.entries.count == 1)
        #expect(model.archiveTranslationJob.lastRun == nil)
        #expect(!model.archiveTranslationJob.activity.isBusy)
    }

    @Test("the prompt answered keep through the app model opens the interrupted record")
    func promptKeepViaAppModel() async {
        let (model, gate) = promptableModel(suite: "test.AppModelFileImportRunCoverage.keep")
        model.respondImportPrompt(keep: true)
        #expect(model.importStaging?.jobState == .staged, "a spurious answer is a no-op")

        await model.pressTranscribe()
        #expect(await pollUntil { gate.isEntered })
        model.cancelImportRun()
        #expect(model.importStaging?.jobState == .cancelling)
        gate.open()

        #expect(await pollUntil(timeout: 5) { model.pendingImportDiscardPromptCount == 1 })
        #expect(model.importStaging?.jobState == .prompting)
        let stagedName = model.importStaging?.fileName
        model.swapStagedFile(url: URL(fileURLWithPath: "/tmp/other.wav"), securityScoped: false)
        #expect(model.importStaging?.fileName == stagedName, "swaps are refused while prompting")

        model.respondImportPrompt(keep: true)
        #expect(await pollUntil(timeout: 5) { model.pane.openSessionID != nil })
        #expect(model.archiveProjection.summaries.first?.status == .interrupted)
        #expect(model.importStaging == nil)
    }

    @Test("the prompt answered discard through the app model deletes the partial record")
    func promptDiscardViaAppModel() async {
        let (model, gate) = promptableModel(suite: "test.AppModelFileImportRunCoverage.discard")
        await model.pressTranscribe()
        #expect(await pollUntil { gate.isEntered })
        model.cancelImportRun()
        gate.open()
        #expect(await pollUntil(timeout: 5) { model.pendingImportDiscardPromptCount == 1 })

        model.respondImportPrompt(keep: false)

        #expect(await pollUntil(timeout: 5) { model.importStaging == nil })
        #expect(model.archiveProjection.summaries.isEmpty)
        #expect(model.pane.openSessionID == nil)
    }

    @Test("a token latched before producer death discards at zero and posts the failure card")
    func tokenDeathDiscardPostsFailureCard() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.tokendeath"
        )
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.failure(.createFailed("boom"))]
        }
        // The death must actually occur while the token is latched: the
        // decode hook hops to the main actor, latches the cancel through
        // the app model, and only then lets the throwing decode return.
        // The semaphore makes the latch land before the throw — a plain
        // unstructured hop would race the classification. The model is
        // captured weakly (model → seams → asr → hook would cycle).
        asr.configure { state in
            state.onDecode = { [weak model] call in
                guard call == 1, let model else { return }
                let done = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    model.cancelImportRun()
                    done.signal()
                }
                done.wait()
            }
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr
        )

        await model.pressTranscribe()
        #expect(await pollUntil { asr.decodeCalls >= 1 })

        #expect(await pollUntil(timeout: 5) { model.importStaging == nil })
        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportFailure }
        #expect(card?.title == "Transcription failed")
        #expect(model.archiveProjection.summaries.isEmpty)
    }

    @Test("a finalize that keeps failing empties the pane with the sweep card")
    func finalizeLostViaAppModel() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.finlost"
        )
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, finalizeCompleteFn: { _, _ in false }
        )

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: 5) { model.importStaging == nil })
        let card = model.toasts.toasts.first { toast in
            toast.key == ToastKey.fileImportFinalizeLost
        }
        #expect(card?.title == "Transcript could not be finalized")
        #expect(model.pane.openSessionID == nil, "a recording row is never auto-opened")
    }

    @Test("a producer death after a landing opens interrupted with its failure toast")
    func failedWithLandedViaAppModel() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.landed"
        )
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .failure(.createFailed("boom"))
            ]
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr
        )

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: 5) { model.pane.openSessionID != nil })
        #expect(model.archiveProjection.summaries.first?.status == .interrupted)
        let card = model.toasts.toasts.first { toast in
            toast.key == ToastKey.fileImportInterrupted
        }
        #expect(card?.title == "Transcription interrupted")
        #expect(card?.body.contains("saved 1 sentence") == true)
        #expect(card?.body.contains("before any sentences") == false)
    }

    @Test("a finalize without a listed row posts the open card and opened-false kick copy")
    func openUnavailableCardAndKickStillRuns() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.openfail",
            provider: .deepl, translateAfter: true
        )
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, finalizeCompleteFn: { _, _ in true }
        )

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: 5) {
            model.toasts.toasts.contains { toast in toast.key == ToastKey.fileImportOpenUnavailable }
        })
        #expect(model.pane.openSessionID == nil)
        #expect(model.importStaging == nil)
        let kickCard = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportKick }
        #expect(kickCard?.title == "English translation did not start")
        #expect(kickCard?.body.contains("API key was removed") == true)
        #expect(kickCard?.body.contains("open the transcript from the archive window") == true)
        #expect(kickCard?.body.contains("toolbar above") == false)
        model.cancelArchiveTranslation()
    }

    @Test("a no-speech run restages through the app model and releases the job")
    func restagedTerminalViaAppModel() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportRunCoverage.restaged"
        )
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([])]
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr
        )

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: 5) {
            model.importStaging?.noticeTitle == "No speech detected"
        })
        #expect(model.importStaging?.jobState == .staged)
        #expect(model.fileImportJob == nil)
        #expect(model.importLockActive, "a restage keeps the lock")
    }

    @Test("shutdown with a settling import retires the warm engine afterwards")
    func shutdownFinishesQuitWithinBudget() async {
        let retired = FileImportObservedLog<[Bool]>([])
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = makeIdleModel(
            suite: "test.AppModelFileImportRunCoverage.shutdowntrue",
            archive: isolatedArchive(),
            initialModelResolve: { _ in nil },
            retireWarmEngine: { retired.mutate { current in current.append(true) } }
        )
        model.phase = .idle
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        model.importStagedURL = url
        let gate = AsyncGate()
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.gate = gate
            state.gateAtServe = 2
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, decoderOverride: decoder
        )
        await model.pressTranscribe()
        #expect(await pollUntil { gate.isEntered })
        model.phase = .idle

        let shutdown = Task { await model.shutdownForTermination() }
        #expect(await pollUntil { model.fileImportJob?.flags.isQuitRequested == true })
        gate.open()
        await shutdown.value

        #expect(retired.value == [true])
    }

    @Test("shutdown past the quit budget latches retirement without closing or retiring")
    func shutdownPastQuitBudgetLatchesWithoutRetire() async {
        let retired = FileImportObservedLog<[Bool]>([])
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = makeIdleModel(
            suite: "test.AppModelFileImportRunCoverage.shutdownfalse",
            archive: isolatedArchive(),
            initialModelResolve: { _ in nil },
            retireWarmEngine: { retired.mutate { current in current.append(true) } }
        )
        model.phase = .idle
        model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url)
        model.importStagedURL = url
        let gate = AsyncGate()
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.gate = gate
            state.gateAtServe = 2
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, decoderOverride: decoder
        )
        await model.pressTranscribe()
        #expect(await pollUntil { gate.isEntered })

        // The producer stays parked on the closed gate, so the quit hook
        // spends its full budget before the latch branch runs.
        model.phase = .idle
        await model.shutdownForTermination()

        #expect(retired.value.isEmpty, "no retire runs under the abandoned producer")
        gate.open()
    }
}

/// The producer-side lines the journey suites cannot reach: seam
/// conformances over real files and a prepared engine, the writer's
/// default landing, mapper/content and copy branches, quit during the
/// prompt, decoder death after a persist, the piece-boundary cancel
/// check, the mid-enqueue writer failure, preflight refusal notices,
/// and a quit landing during checkout.
@MainActor
@Suite("FileImport job coverage", Tier2Trait())
struct FileImportJobCoverageTests {

    @Test("file identity capture reads a real file and misses a gone one")
    func statCaptureReadsAndMisses() throws {
        let directory = try TemporaryDirectory()
        let url = directory.fileURL("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)

        let stat = try #require(FileImportFileStat.capture(url))
        #expect(stat.sizeBytes > 44)
        #expect(stat.pathExtension == "wav")
        #expect(stat.modificationDate != nil)
        #expect(FileImportFileStat.capture(directory.fileURL("missing.wav")) == nil)
    }

    @Test("the decoder lane conforms through the protocol over a real WAV")
    func decoderConformanceThroughProtocol() async throws {
        let directory = try TemporaryDirectory()
        let url = directory.fileURL("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)
        guard case let .ready(result, route) = await FileProbe.probe(url: url, securityScoped: false)
        else {
            Issue.record("probe must be ready for the conformance drive")
            return
        }
        let decoder = try await FileAudioDecoder(url: url, probe: result, route: route)
        let lane: any FileImportDecoding = decoder

        let chunk = try await lane.nextChunk(maxSamples: 1_000_000)
        #expect(chunk?.count == 8000)
        #expect(await lane.totalHandedOut == 8000)
        #expect(await lane.startOffsetSeconds >= 0)
        let exhausted = try await lane.nextChunk(maxSamples: 16000)
        #expect(exhausted == nil)
    }

    @Test("the engine lane conforms through the protocol over a prepared engine")
    func crispEngineWrapperThroughProtocol() throws {
        let directory = try TemporaryDirectory()
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.spans([(start: 0.5, end: 1.5)])]
        library.transcribeSegmentReplies = [[
            DecodedSegment(text: " こんにちは。 ", t0cs: 12, t1cs: 340)
        ]]
        let engine = try makePreparedCrispEngine(library, in: directory)
        defer { _ = engine.close() }
        let lane: any FileImportASR = engine
        let pcm = [Float](repeating: 0.5, count: 32000)

        let segments = try lane.decodeSpan(pcm: pcm)
        #expect(segments.first?.text == "こんにちは。")
        #expect(segments.first?.t0cs == 12)
        let spans = try lane.vadSpans(pcm: pcm)
        #expect(spans.count == 1)
        #expect(spans.first?.startS == 0.5)
    }

    @Test("the writer's default landing persists through the real store")
    func writerDefaultAppendPersists() async {
        let store = isolatedArchive()
        let metadata = SessionMetadata(
            startedAt: Date(), sourceLang: "ja", targetLang: "en",
            model: "Haas-ja-v1.0-GGUF", chunkMS: 160, name: "fixture.wav",
            sourceKind: .file, sourceExt: "wav", fileSizeBytes: 42
        )
        let writer = FileImportWriter(store: store)
        writer.begin(metadata: metadata)

        #expect(writer.append(batch: [makeSentence(index: 0, text: "こんにちは")]))
        await writer.closeAndDrain()

        #expect(writer.persistedCount == 1)
        let row = writer.sessionID
        #expect(row != nil)
        guard let row else { return }
        switch store.sessionResult(id: row) {
        case let .success(.some(stored)):
            #expect(stored.entries.count == 1)
        default:
            Issue.record("the default landing must persist one entry")
        }
    }

    @Test("content detection accepts digit, latin, and symbol-led Japanese text")
    func mapperContentBranches() {
        var mapper = FileImportMapper()
        let sentences = mapper.map(
            segments: [
                FileImportJobFixtures.segment("1あ", 0, 100),
                FileImportJobFixtures.segment("aあ", 100, 200),
                FileImportJobFixtures.segment("。あ", 200, 300)
            ],
            pieceStartS: 0,
            anchorS: 0
        )
        #expect(mapper.rawCount == 3)
        #expect(sentences.map(\.text) == ["1あ", "aあ", "。あ"])
    }

    @Test("count grouping and the interrupted/revoked copy interpolate large counts")
    func copyCounts() {
        #expect(FileImportCopy.grouped(0) == "0")
        #expect(FileImportCopy.grouped(999) == "999")
        #expect(FileImportCopy.grouped(1000) == "1,000")
        #expect(FileImportCopy.grouped(1_234_567) == "1,234,567")
        #expect(FileImportCopy.interrupted(savedCount: 1).body.contains("saved 1 sentence"))
        #expect(FileImportCopy.interrupted(savedCount: 1204).body.contains("1,204 sentences"))
        let revoked = FileImportCopy.translationRevoked(
            providerName: "DeepL", translated: 1204, total: 40404
        )
        #expect(revoked.body.contains("1,204 of 40,404"))
        #expect(revoked.body.contains("39,200"))

        // Saved-aware failure copy per cause: zero-saved keeps the cause's
        // own notice; landed counts keep the title and state the saved total.
        func checkInterruptionCopy(_ cause: FileImportCauseKind, _ fragment: String) {
            let zero = FileImportCopy.interruptionReason(cause, savedCount: 0)
            #expect(zero.title == cause.notice.title)
            #expect(zero.body == cause.notice.body)
            let landed = FileImportCopy.interruptionReason(cause, savedCount: 1)
            #expect(landed.title == cause.notice.title)
            #expect(landed.body.contains(fragment))
            #expect(!landed.body.contains("before any sentences were saved"))
            #expect(!landed.body.contains("nothing was kept"))
            let many = FileImportCopy.interruptionReason(cause, savedCount: 1204)
            #expect(many.title == cause.notice.title)
            #expect(many.body.contains("1,204 sentences"))
        }
        checkInterruptionCopy(.decode, "after 1 sentence had been saved")
        checkInterruptionCopy(.spanDecode, "after 1 sentence had been saved")
        checkInterruptionCopy(.store, "after 1 sentence had been saved")
        checkInterruptionCopy(.backstop, "1 sentence had been saved before it stopped")

        let revokedBeforeAny = FileImportCopy.translationRevoked(
            providerName: "DeepL", translated: 0, total: 3
        )
        #expect(revokedBeforeAny.body.contains("before any sentences were translated"))
        #expect(revokedBeforeAny.body.contains("translate the 3 sentences"))
        #expect(!revokedBeforeAny.body.contains("Those 0 translations"))
        #expect(!revokedBeforeAny.body.contains("after 0 of 3"))
        let revokedOne = FileImportCopy.translationRevoked(
            providerName: "DeepL", translated: 0, total: 1
        )
        #expect(revokedOne.body.contains("translate the 1 sentence."))

        let interruptedClosed = FileImportCopy.interrupted(savedCount: 1, opened: false)
        #expect(interruptedClosed.body.contains("saved as interrupted"))
        #expect(interruptedClosed.body.contains("open it from the archive window"))
        #expect(!interruptedClosed.body.contains("toolbar above"))
        let busyClosed = FileImportCopy.kickBusy(targetName: "English", opened: false)
        #expect(busyClosed.body.contains("open the transcript from the archive window"))
        #expect(!busyClosed.body.contains("toolbar above"))
        let keyClosed = FileImportCopy.kickKeyRemoved(
            providerName: "DeepL", targetName: "English", opened: false
        )
        #expect(keyClosed.body.contains("open the transcript from the archive window"))
        #expect(!keyClosed.body.contains("toolbar above"))
        let unavailableClosed = FileImportCopy.kickProviderUnavailable(
            providerName: "DeepL", targetName: "English", opened: false
        )
        #expect(unavailableClosed.body.contains("open the transcript from the archive window"))
        #expect(!unavailableClosed.body.contains("toolbar above"))
    }

    @Test("staging picks default the translate toggle on")
    func picksDefaultTranslateAfter() {
        let picks = FileImportPicks(
            modelChoice: .haas, targetLang: "en", provider: .appleFast
        )
        #expect(picks.translateAfter)
    }

    @Test("quit during the prompt settles the landed row interrupted, silently")
    func quitDuringPromptingSettlesInterrupted() async {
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

        let finished = await harness.job.finishForQuit(timeout: .seconds(5))

        #expect(finished)
        #expect(await pollUntil(timeout: 5) { !harness.projection.summaries.isEmpty })
        #expect(harness.projection.summaries.first?.status == .interrupted)
        #expect(harness.recorder.terminals.isEmpty)
    }

    @Test("a decoder death after the first persist fails with landed")
    func decoderErrorAfterPersistFailsWithLanded() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()])
            ]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 70
            state.errorAtServe = 65
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case let .failedWithLanded(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected failedWithLanded, got \(harness.recorder.terminals)")
            return
        }
        #expect(harness.projection.summaries.first { candidate in candidate.id == sessionID }?.status == .interrupted)
    }

    @Test("a cancel latched between pieces drops the second piece at the enqueue gate")
    func cancelAtPieceBoundaryStopsWindow() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            // Latch during the second decode: piece one has already
            // enqueued, so the token drops piece two at the enqueue gate
            // with one sentence persisted.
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

        #expect(await pollUntil(timeout: 5) { harness.recorder.prompts == [1] })
        harness.job.resolvePrompt(keep: true)
        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case .interruptedKeep = harness.recorder.terminals.first else {
            Issue.record("expected interruptedKeep, got \(harness.recorder.terminals)")
            return
        }
    }

    @Test("a writer that starts failing mid-enqueue aborts the producer to the store restage")
    func writerFailureAbortsMidEnqueue() async {
        let segments = (0 ..< 200).map { index in
            FileImportJobFixtures.segment("文\(index)", Int32(index * 10), Int32(index * 10 + 5))
        }
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success(segments)]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            appendFn: { _, _, _ in nil }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Couldn’t save the transcript")
    }

    @Test("preflight refusals restage with their notices")
    func preflightRefusalsRestageNotices() async {
        let missingModel = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            resolveModelFn: { _ in nil }
        )
        let modelPreparation = await missingModel.job.preparePress(
            picks: missingModel.job.staging.picks, settingsTarget: "en"
        )
        #expect(modelPreparation == .refused)
        #expect(missingModel.job.staging.noticeTitle == "Couldn’t prepare the model")

        let missingStat = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            statFn: { _ in nil }
        )
        let statPreparation = await missingStat.job.preparePress(
            picks: missingStat.job.staging.picks, settingsTarget: "en"
        )
        #expect(statPreparation == .refused)
        #expect(missingStat.job.staging.failureReason == .unreadable)
    }

    @Test("a quit landing during checkout stays silent with no restage")
    func checkoutQuitStaysSilent() async {
        let gate = AsyncGate()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            checkoutFn: { _, _ in
                await gate.wait()
                throw CancellationError()
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { gate.isEntered })

        let quit = Task { await harness.job.finishForQuit(timeout: .seconds(5)) }
        #expect(await pollUntil { harness.job.flags.isQuitRequested })
        gate.open()
        let finished = await quit.value

        #expect(finished)
        #expect(harness.recorder.terminals.isEmpty)
        #expect(harness.job.staging.jobState == .checkingOut)
    }
}
