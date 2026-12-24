import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The phase-2 gate, kick, and revocation cases of the import lock
/// suites, split from the main declaration at the type-body-length gate.
/// Fixtures live in `FileImportJobFixtures`.
@MainActor
@Suite("AppModel file import run gates", Tier2Trait())
struct AppModelFileImportRunGateTests {

    @Test("press while a bulk run holds the slot gates on confirmation; decline keeps both")
    func pressGatesOnConfirmationAndDeclineKeepsRun() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model)
        AppModelFileImportLockFixtures.claimDummyBulkRun(model: model)

        await model.pressTranscribe()

        #expect(model.pendingImportPhase2Confirmation)
        #expect(model.importStaging?.jobState == .staged)
        #expect(!model.archiveTranslationJob.isCancelled, "preflight alone never cancels")

        model.declineImportPhase2Cancellation()

        #expect(!model.pendingImportPhase2Confirmation)
        #expect(model.importStaging?.jobState == .staged)
        #expect(!model.archiveTranslationJob.isCancelled)
    }

    @Test("swap and pick edits are refused while the phase-2 confirmation dwell retains its press")
    func swapAndPicksFrozenDuringConfirmationDwell() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model)
        AppModelFileImportLockFixtures.claimDummyBulkRun(model: model)

        await model.pressTranscribe()
        #expect(model.pendingImportPhase2Confirmation)
        #expect(model.importStaging?.jobState == .staged, "the shell reads staged during the dwell")

        #expect(model.fileImportJob == nil, "no run job exists during the confirmation dwell")
        let pressBefore = model.pendingImportPress
        #expect(pressBefore != nil, "the gated press retains its prepared snapshot")
        await model.pressTranscribe()
        #expect(model.fileImportJob == nil, "a re-press behind the confirmation starts no run")
        #expect(model.pendingImportPress == pressBefore, "the retained press snapshot stands")
        #expect(model.pendingImportPhase2Confirmation)

        let picksBefore = model.importStaging?.picks
        var edited = picksBefore ?? FileImportPicks(
            modelChoice: .lite, targetLang: "de", provider: .deepl
        )
        edited.provider = .deepl
        edited.targetLang = "de"
        model.updateStagingPicks(edited)
        #expect(model.importStaging?.picks == picksBefore, "picks freeze behind the retained press")

        model.swapStagedFile(
            url: URL(fileURLWithPath: "/tmp/mimidasu-import-swap-target.wav"),
            securityScoped: false
        )
        #expect(model.importStaging?.isProbing == false, "no swap probe starts during the dwell")
        #expect(model.importStagedURL == url, "the retained press still names its file")

        model.declineImportPhase2Cancellation()
        #expect(!model.pendingImportPhase2Confirmation)
    }

    @Test("confirm cancels the running bulk job before checkout")
    func confirmCancelsBeforeCheckout() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)
        let checkoutCancelled = FileImportObservedLog<[Bool]>([])
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model, checkoutCancelled: checkoutCancelled)
        AppModelFileImportLockFixtures.claimDummyBulkRun(model: model)

        await model.pressTranscribe()
        #expect(model.pendingImportPhase2Confirmation)
        await model.confirmImportPhase2Cancellation()

        #expect(model.archiveTranslationJob.isCancelled)
        #expect(await pollUntil(timeout: resultTimeout) {
            checkoutCancelled.value == [true]
        }, "checkout observed the cancellation already landed")
        #expect(await pollUntil(timeout: resultTimeout) { model.pane.openSessionID != nil },
                "the completed import auto-opens after the stretch")
    }

    @Test("confirm publishes checkingOut synchronously and refuses a duplicate press")
    func confirmPublishesCheckingOutSynchronously() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportLock.confirmsync"
        )
        let gate = AsyncGate()
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, checkoutGate: gate
        )
        AppModelFileImportLockFixtures.claimDummyBulkRun(model: model)

        await model.pressTranscribe()
        #expect(model.pendingImportPhase2Confirmation)
        #expect(model.fileImportJob == nil, "no run job exists during the confirmation dwell")
        let pressed = model.pendingImportPress
        #expect(pressed != nil)

        await model.confirmImportPhase2Cancellation()
        guard let job = model.fileImportJob else {
            Issue.record("the confirmed press starts its run job")
            return
        }
        #expect(
            model.importStaging?.jobState == .checkingOut,
            "published before the producer resumes"
        )
        #expect(model.pendingImportPress == nil)

        await model.pressTranscribe()
        #expect(model.fileImportJob === job, "a re-press while the producer runs is refused")
        #expect(model.importStaging?.jobState == .checkingOut)

        model.cancelImportRun()
        #expect(model.importStaging?.jobState == .cancelling)
        gate.open()

        #expect(await pollUntil(timeout: resultTimeout) {
            model.importStaging?.jobState == .staged
                && model.importStaging?.noticeTitle == "Transcription cancelled"
        })
        #expect(model.fileImportJob == nil)
        #expect(model.importStaging != nil)
        #expect(model.archiveProjection.summaries.isEmpty)
    }

    @Test("confirm with a changed file identity aborts and leaves the running job untouched")
    func confirmMismatchLeavesRunUntouched() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(url: url)
        let checkoutCancelled = FileImportObservedLog<[Bool]>([])
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, checkoutCancelled: checkoutCancelled, statMismatch: true
        )
        AppModelFileImportLockFixtures.claimDummyBulkRun(model: model)

        await model.pressTranscribe()
        #expect(model.pendingImportPhase2Confirmation)
        await model.confirmImportPhase2Cancellation()

        #expect(!model.archiveTranslationJob.isCancelled)
        #expect(checkoutCancelled.value.isEmpty)
        #expect(model.importStaging?.jobState == .staged)
        #expect(model.importStaging?.noticeTitle == "File unavailable")
    }

    enum KickCardRow {
        case busy
        case keyRemoved
        case probeCleared
        case recordVanished
    }

    private func kickCardModel(row: KickCardRow) throws -> AppModel {
        switch row {
        case .busy:
            let url = AppModelFileImportLockFixtures.tempFileURL()
            let model = AppModelFileImportLockFixtures.stagedModel(
                url: url, suite: "test.AppModelFileImportLock.busy",
                provider: .appleFast, translateAfter: true
            )
            // The slot is free at press but fills during the run (the checkout
            // hook claims it): the finish-time kick then refuses and must post
            // the busy card instead of silently doing nothing.
            model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model, claimAtCheckout: true)
            return model
        case .keyRemoved:
            let url = AppModelFileImportLockFixtures.tempFileURL()
            let settings = isolatedTranslationSettings(suite: "test.AppModelFileImportLock.s4")
            let model = makeIdleModel(
                suite: "test.AppModelFileImportLock.s5",
                translationSettings: settings,
                archive: isolatedArchive()
            )
            model.phase = .idle
            model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url, provider: .deepl, translateAfter: true)
            model.importStagedURL = url
            model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model)
            return model
        case .probeCleared:
            let url = AppModelFileImportLockFixtures.tempFileURL()
            let settings = isolatedTranslationSettings(suite: "test.AppModelFileImportLock.s6")
            try settings.saveKey("sk-test-deepl", for: .deepl)
            let model = makeIdleModel(
                suite: "test.AppModelFileImportLock.s7",
                translationSettings: settings,
                archive: isolatedArchive()
            )
            model.phase = .idle
            #expect(settings.hasKey(for: .deepl))
            #expect(!settings.isConfigured(for: .deepl), "saved but never probed")
            model.importStaging = AppModelFileImportLockFixtures.readyStaging(url: url, provider: .deepl, translateAfter: true)
            model.importStagedURL = url
            model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(model: model)
            return model
        case .recordVanished:
            let url = AppModelFileImportLockFixtures.tempFileURL()
            let model = AppModelFileImportLockFixtures.stagedModel(
                url: url, suite: "test.AppModelFileImportLock.vanished",
                provider: .appleFast, translateAfter: true
            )
            // The complete finalize lands, then the record vanishes before
            // the terminal stretch reads it back for the kick claim.
            model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
                model: model,
                finalizeCompleteFn: { sessionID, _ in
                    _ = model.archiveProjection.delete(id: sessionID)
                    return true
                }
            )
            return model
        }
    }

    @Test(
        "kick refusals at finish post their sticky cards and claim nothing",
        arguments: [KickCardRow.busy, .keyRemoved, .probeCleared, .recordVanished]
    )
    func kickRefusalPostsCardAndClaimsNothing(row: KickCardRow) async throws {
        let model = try kickCardModel(row: row)

        await model.pressTranscribe()

        switch row {
        case .recordVanished:
            #expect(await pollUntil(timeout: resultTimeout) {
                model.toasts.toasts.contains { toast in toast.key == ToastKey.fileImportKick }
            })
        case .busy, .keyRemoved, .probeCleared:
            #expect(await pollUntil(timeout: resultTimeout) { model.pane.openSessionID != nil })
        }
        let card = model.toasts.toasts.first { toast in toast.key == ToastKey.fileImportKick }
        switch row {
        case .busy:
            #expect(card?.title == "English translation did not start")
            #expect(card?.body.contains("Another transcript is being translated") == true)
            #expect(card?.style == .yellowPersistent)
        case .keyRemoved:
            #expect(card?.title == "English translation did not start")
            #expect(card?.body.contains("API key was removed") == true)
            #expect(model.archiveTranslationJob.lastRun == nil, "zero engine calls were claimed")
        case .probeCleared:
            #expect(card?.body.contains("no longer available") == true)
            #expect(model.archiveTranslationJob.lastRun == nil, "zero engine calls were claimed")
        case .recordVanished:
            #expect(card?.title == "English translation did not start")
            #expect(card?.body.contains("couldn’t be read from the archive") == true)
            #expect(card?.body.contains("Open it from the archive window") == true)
            #expect(card?.body.contains("Another transcript is being translated") == false)
            #expect(card?.body.contains("Your transcript is complete and saved") == false)
            #expect(model.archiveTranslationJob.lastRun == nil, "zero engine calls were claimed")
            let openCard = model.toasts.toasts.first { toast in
                toast.key == ToastKey.fileImportOpenUnavailable
            }
            #expect(openCard?.title == "Transcript could not be opened")
            #expect(card != nil, "the vanished record posts the kick card alongside the open card")
        }
    }

    @Test("kick claim folds already-translated sentences out of the missing scope")
    func kickClaimFoldsTranslatedSentences() async {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportLock.pretranslated",
            provider: .appleFast, translateAfter: true
        )
        // Two sentences land; the complete finalize lands and index 0
        // already carries the kick target's translation when the claim
        // reads it, leaving index 1 genuinely missing.
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 3
            state.sampleValue = 0.1
        }
        model.fileImportSeams = AppModelFileImportLockFixtures.testSeams(
            model: model, asrOverride: asr, decoderOverride: decoder,
            finalizeCompleteFn: { sessionID, durationMS in
                let landed = model.archiveProjection.finalize(
                    session: sessionID, durationMS: durationMS, saved: false
                )
                _ = model.archive.upsert(
                    translation: SentenceTranslation(lang: "en", text: "done"),
                    index: 0, session: sessionID
                )
                return landed
            }
        )

        // The kick's run must resolve an engine in this host: the echo
        // double stands in for the on-device session so beginRun fires.
        model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(
                engine: EchoTranslationEngine(transform: { text in "T:\(text)" }),
                kind: .appleFast, capturedCredential: nil
            )
        }

        await model.pressTranscribe()

        #expect(await pollUntil(timeout: resultTimeout) { model.pane.openSessionID != nil })
        guard let sessionID = model.pane.openSessionID else {
            Issue.record("the completed import auto-opened")
            return
        }
        let stored = model.archive.sessionResult(id: sessionID).successValue ?? nil
        #expect(stored?.entries.count == 2, "both pieces landed before the kick claim reads them")
        #expect(await pollUntil(timeout: resultTimeout) { model.archiveTranslationJob.lastRun != nil })
        #expect(
            model.archiveTranslationJob.lastRun?.request.translated == [0],
            "the claim snapshot carries the already-translated index"
        )
        #expect(model.archiveTranslationJob.lastRun?.request.scope == .missing)
    }

    @Test("a key rotated under a wired run posts the sticky revocation card and keeps landings")
    func revocationPostsStickyCardAndKeepsLandings() async throws {
        let settings = isolatedTranslationSettings(suite: "test.AppModelFileImportLock.s8")
        try settings.saveKey("key-one", for: .deepl)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportLock.s9",
            translationSettings: settings,
            archive: isolatedArchive()
        )
        let metadata = SessionMetadata(
            startedAt: Date(), sourceLang: "ja", targetLang: "en",
            model: "Haas-ja-v1.0-GGUF", chunkMS: 160, name: "fixture.m4a",
            sourceKind: .file, sourceExt: "m4a", fileSizeBytes: 42
        )
        let sessionID = try #require(model.archive.append(
            sentence: makeSentence(index: 0, text: "一文目"), sessionID: nil, metadata: metadata
        ))
        _ = model.archive.append(
            sentence: makeSentence(index: 1, text: "二文目"), sessionID: sessionID, metadata: metadata
        )
        _ = model.archive.append(
            sentence: makeSentence(index: 2, text: "三文目"), sessionID: sessionID, metadata: metadata
        )
        let rotating = EchoTranslationEngine(transform: { text in
            await MainActor.run {
                try? settings.saveKey("key-two", for: .deepl)
            }
            return "T:\(text)"
        })
        model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: rotating, kind: .deepl, capturedCredential: nil)
        }
        let sentences = [0, 1, 2].map { index in
            makeSentence(index: index, text: "文\(index)")
        }
        let claimed = model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: sessionID, lang: "en", engine: .deepl,
            sentences: sentences, translated: [], scope: .missing
        ))
        #expect(claimed)
        await model.archiveTranslationJob.run()

        let card = model.toasts.toasts.first { toast in
            toast.key == "translationRevoked-\(sessionID)"
        }
        #expect(card?.title == "DeepL translation stopped")
        #expect(card?.body.contains("after 1 of 3 sentences") == true)
        #expect(card?.style == .yellowPersistent)
        let stored = try #require(model.archive.sessionResult(id: sessionID).successValue ?? nil)
        let landed = stored.entries.filter { entry in entry.translation(for: "en") != nil }
        #expect(landed.count == 1, "the landed translation before rotation stands")
    }
}

/// Production-seam and default-wiring edges of the import surface: the
/// production decoder and archive verbs behind the injected factory, rail
/// cancel from an active state without a progress snapshot, and the default
/// high-fidelity probe and model-removal seams.
@MainActor
@Suite("AppModel file import seam edges", Tier2Trait())
struct AppModelFileImportSeamEdgeTests {

    @Test("production seams decode a real file and append, finalize, and delete rows")
    func productionSeamsExerciseDecoderAndArchiveVerbs() async throws {
        let directory = try TemporaryDirectory()
        let wav = directory.fileURL("tone.wav")
        try writeFileImportWAV(url: wav, seconds: 0.5, tone: true)
        let model = makeIdleModel(
            suite: "test.AppModelFileImportLock.productionseams",
            archive: isolatedArchive(),
            initialModelResolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        await model.initialModelCheck?.value
        model.phase = .idle
        AppModelFileImportLockFixtures.claimDummyBulkRun(model: model)
        model.stageImportedFile(url: wav, securityScoped: false)
        #expect(await pollUntil(timeout: resultTimeout) { model.importStaging?.isProbing == false })

        await model.pressTranscribe()
        #expect(model.pendingImportPhase2Confirmation, "the busy bulk job gates the press")
        guard let seams = model.stagedImport.activePressSeams,
              let outcome = model.importStaging?.probeOutcome,
              case let .ready(probe, route) = outcome
        else {
            Issue.record("the gated press retains its seams and probed file")
            return
        }
        let decoder = try await seams.makeDecoder(probe, route, wav)
        let chunk = try await decoder.nextChunk(maxSamples: 16000)
        #expect(chunk != nil)
        await decoder.cancel()

        let metadata = SessionMetadata(
            startedAt: Date(), sourceLang: "ja", targetLang: "en",
            model: "Haas-ja-v1.0-GGUF", chunkMS: 160, name: wav.lastPathComponent,
            sourceKind: .file, sourceExt: "wav", fileSizeBytes: 42
        )
        let row = try #require(seams.appendFn([makeSentence(index: 0, text: "こんにちは")], nil, metadata))
        #expect(seams.finalizeCompleteFn(row, 500))
        let second = try #require(seams.appendFn([makeSentence(index: 0, text: "さようなら")], nil, metadata))
        #expect(seams.finalizeInterruptedFn(second))
        #expect(seams.deleteFn(second))
        let deleted = model.archive.summaryResult(id: second).successValue ?? nil
        #expect(deleted == nil)
        model.declineImportPhase2Cancellation()
        model.cancelStaging()
    }

    @Test("rail cancel from a progress-less active state publishes a cancelling snapshot")
    func cancelFromProgresslessActiveStatePublishesProgress() {
        let url = AppModelFileImportLockFixtures.tempFileURL()
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.AppModelFileImportLock.cancelprogress"
        )
        var running = model.importStaging
        running?.control = .checkingOut
        running?.progress = nil
        model.importStaging = running

        model.cancelImportRun()

        let progress = model.importStaging?.progress
        #expect(model.importStaging?.jobState == .cancelling)
        #expect(progress?.jobState == .cancelling)
        #expect(progress?.processedMS == 0)
        #expect(progress?.totalMS == 3000)
        #expect(progress?.sentencesSaved == nil)
        #expect(progress?.etaSeconds == nil)
        #expect(progress?.isIndeterminate == true)
        #expect(progress?.elapsedSeconds == 0)
    }

    @Test("default seams wire the high-fidelity probe and model-removal defaults")
    func defaultSeamsWireProbeAndRemoval() async {
        let suite = "test.AppModelFileImportLock.defaultseams"
        let model = AppModel(
            translationSettings: isolatedTranslationSettings(suite: suite),
            overlaySettings: isolatedOverlaySettings(suite: suite),
            asrModelSettings: isolatedASRModelSettings(suite: suite),
            favorites: isolatedFavorites(),
            archive: isolatedArchive(),
            initialModelResolve: { _ in nil }
        )
        await model.initialModelCheck?.value
        model.translationSession.tierAvailability.beginProbe(for: "en")
        #expect(await pollUntil(timeout: 10) {
            model.translationSession.tierAvailability.probe.targetCode == "en"
        })
        let absent = ASRModelChoice.allCases.first { choice in
            !FileManager.default.fileExists(
                atPath: ModelLocator.downloadedURL(for: choice.currentArtifact).path
            )
        }
        if let absent {
            do {
                let resolved = ResolvedASRModel(
                    choice: absent,
                    artifact: absent.currentArtifact,
                    url: ModelLocator.downloadedURL(for: absent.currentArtifact),
                    source: .downloaded
                )
                try model.modelRemove(resolved)
                Issue.record("removing an absent model file should throw")
            } catch {
                // Expected: the default removal target is not on disk.
            }
        }
    }
}
