import Foundation
@testable import Mimidasu
import Testing

/// Pins `AppModel`'s one write-back seam — upsert, one projection refresh of
/// the listed row and/or the open summary, landed report — directly and
/// through the three landing paths that funnel through it (per-row archive
/// mode, the live recording, and bulk runs), plus the agreement case: a
/// per-row and a bulk lost write leave the same facts behind.
@MainActor
@Suite("AppModel archive write-back", Tier2Trait())
struct AppModelArchiveWriteBackTests {

    /// The three translations a full `fr` run of the default harness
    /// fixture lands, in sentence order.
    private let expectedFRResults = [
        SentenceTranslation(lang: "fr", text: "T:こんにちは", engine: .google),
        SentenceTranslation(lang: "fr", text: "T:さようなら", engine: .google),
        SentenceTranslation(lang: "fr", text: "T:おはよう", engine: .google)
    ]

    // MARK: - Fixtures

    /// A model over one stored recording row with a matching pane row: the
    /// deterministic live-session fixture, no start/stop orchestration.
    private struct LiveSUT {
        let model: AppModel
        let store: ArchiveStore
        let recordingID: Int64
    }

    private func makeLiveSUT() async throws -> LiveSUT {
        let store = isolatedArchive()
        let metadata = SessionMetadata(
            startedAt: Date(timeIntervalSince1970: 1_000_000),
            sourceLang: "ja", targetLang: "en", model: "test-model", chunkMS: 160
        )
        let sentence = Sentence(index: 0, startS: 0, endS: 1, lang: "ja", text: "こんにちは")
        let model = makeIdleModel(suite: "test.AppModelArchiveWriteBack", archive: store)
        await model.initialModelCheck?.value
        // The fixture stands in for a live session by beginning its recording
        // module directly: the row is created the way a live session creates
        // it — through the module — so the fixture's store reads see the same
        // ordering the app relies on.
        model.liveRecording.status.begin()
        model.liveRecording.append(sentence: sentence, metadata: metadata)
        await model.liveRecording.drain()
        let recordingID = try #require(
            model.liveRecording.status.recordingID,
            "the first queued append resolves the recording row"
        )
        model.pane.append(sentence)
        return LiveSUT(model: model, store: store, recordingID: recordingID)
    }

    private func archiveWarnings(_ model: AppModel) -> [ToastCenter.Toast] {
        model.toasts.toasts.filter { toast in toast.key == ToastKey.archiveUnavailable }
    }

    /// The reporting half of the lost-write contract, identical for the
    /// per-row caller and the bulk run.
    private func assertLostWriteReport(
        perRow: AppModel, bulk: AppModel, perRowReported: Bool
    ) {
        #expect(archiveWarnings(perRow).count == 1, "per-row: one warning card")
        #expect(archiveWarnings(bulk).count == 1, "bulk: one warning card for the run")
        #expect(archiveWarnings(perRow).first?.isClosable == true, "per-row: dismissible")
        #expect(archiveWarnings(bulk).first?.isClosable == true, "bulk: dismissible")
        #expect(
            archiveWarnings(perRow).first?.body == AppModel.lostTranslationWriteWarning,
            "per-row: the shared copy"
        )
        #expect(
            archiveWarnings(bulk).first?.body == AppModel.lostTranslationWriteWarning,
            "bulk: the shared copy"
        )
        #expect(
            perRow.pane.entries.first?.translation(for: "fr")?.text == "Seed",
            "per-row: the previous text stays"
        )
        #expect(
            bulk.pane.entries.first?.translation(for: "fr")?.text == "Seed",
            "bulk: the previous text stays"
        )
        #expect(
            bulk.pane.entries.dropFirst().allSatisfy { entry in
                entry.translation(for: "fr") == nil
            },
            "bulk: no row shows a translation the store lacks"
        )
        // The loss is reported per path: the per-row caller sees false, the
        // bulk run counts each lost sentence as a retryable failure.
        #expect(!perRowReported, "the per-row landing reports the loss")
        #expect(bulk.archiveTranslationJob.translatedCount == 0, "no success is counted")
        #expect(bulk.archiveTranslationJob.failureIndexes == [1, 2], "each lost write fails")
    }

    // MARK: - The seam directly

    @Test("the seam lands for the open archive: store row and both cached surfaces")
    func seamLandsForOpenArchive() async {
        let sut = await makeSUT()
        let translation = SentenceTranslation(lang: "fr", text: "First")

        let landed = sut.model.writeBackTranslation(translation, index: 0, session: sut.id)

        #expect(landed, "a stored session's write reports its landing")
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.first?.translations == [translation],
            "the row reads back from the store"
        )
        #expect(
            sut.model.pane.openArchive?.summary.languageCount(for: "fr")
                == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the open summary's count refreshes"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }?
                .languageCount(for: "fr") == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the listed row's count refreshes"
        )
        #expect(
            sut.model.pane.openArchive?.summary == sut.model.archiveProjection.openSummary,
            "the open summary is the projection's one copy"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }
                == sut.model.archiveProjection.openSummary,
            "the listed row and the open summary agree"
        )
    }

    @Test("the seam refuses a lost write with no side effects")
    func seamRefusesLostWrite() async {
        let sut = await makeSUT(translations: [0: "Seed"])
        let summariesBefore = sut.model.archiveProjection.summaries
        let openSummaryBefore = sut.model.archiveProjection.openSummary
        let langsBefore = sut.model.pane.openArchive?.summary.langs
        #expect(sut.store.delete(id: sut.id), "the session row is removed underneath")

        let landed = sut.model.writeBackTranslation(
            SentenceTranslation(lang: "fr", text: "Next"), index: 0, session: sut.id
        )

        #expect(!landed, "the lost write reports itself")
        #expect(sut.model.archiveProjection.summaries == summariesBefore, "the cached list is untouched")
        #expect(sut.model.archiveProjection.openSummary == openSummaryBefore, "the open summary is untouched")
        #expect(sut.model.pane.openArchive?.summary == openSummaryBefore, "the pane reads the unchanged summary")
        #expect(sut.model.pane.openArchive?.summary.langs == langsBefore, "the open summary is untouched")
        #expect(sut.store.requireSession(id: sut.id) == nil, "the store still holds nothing")
        #expect(archiveWarnings(sut.model).isEmpty, "the seam itself posts no warning")
    }

    @Test("the seam lands a foreign session without touching the open summary")
    func seamLandsForeignSession() async {
        let sut = await makeSUT()
        let second = appendArchive(to: sut.store)
        sut.model.archiveProjection.reload()
        let translation = SentenceTranslation(lang: "fr", text: "Foreign")
        let langsBefore = sut.model.pane.openArchive?.summary.langs
        let openSummaryBefore = sut.model.archiveProjection.openSummary

        let landed = sut.model.writeBackTranslation(translation, index: 0, session: second)

        #expect(landed, "a foreign session's write reports its landing")
        #expect(
            sut.model.pane.openArchive?.summary.langs == langsBefore,
            "a foreign target never refreshes the open pane"
        )
        #expect(sut.model.archiveProjection.openSummary == openSummaryBefore, "the open summary is untouched")
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == second }?
                .languageCount(for: "fr") == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the foreign session's listed row refreshes"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == second }
                == ((try? sut.store.summaryResult(id: second).get()) ?? nil),
            "the listed row matches the store"
        )
        #expect(
            ((try? sut.store.sessionResult(id: second).get()) ?? nil)?.entries.first?.translations == [translation],
            "the foreign row reads back"
        )
        #expect(
            ((try? sut.store.summaryResult(id: second).get()) ?? nil)?.languageCount(for: "fr")
                == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the foreign session's own summary counts it"
        )
    }

    @Test("the seam lands with no archive open")
    func seamLandsWithNoArchiveOpen() async {
        let sut = await makeSUT()
        sut.model.closeArchive()
        let translation = SentenceTranslation(lang: "fr", text: "After close")

        let landed = sut.model.writeBackTranslation(translation, index: 0, session: sut.id)

        #expect(landed, "the write lands against the stored session")
        #expect(sut.model.pane.openArchive == nil, "nothing opens on the write")
        #expect(sut.model.archiveProjection.openSummary == nil, "no open summary is stored")
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.first?.translations == [translation],
            "the closed session's row reads back"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }?
                .languageCount(for: "fr") == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the closed session's listed row still refreshes"
        )
    }

    @Test("repeat landed writes replace in place and refresh both surfaces")
    func repeatLandedWritesReplaceInPlace() async {
        let sut = await makeSUT()

        let first = sut.model.writeBackTranslation(
            SentenceTranslation(lang: "fr", text: "First"), index: 0, session: sut.id
        )
        let second = sut.model.writeBackTranslation(
            SentenceTranslation(lang: "fr", text: "Second"), index: 0, session: sut.id
        )

        #expect(first && second, "both repeats land")
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.first?.translations
                == [SentenceTranslation(lang: "fr", text: "Second")],
            "the repeat replaced the row in place"
        )
        #expect(
            sut.model.pane.openArchive?.summary.languageCount(for: "fr")
                == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the sentence tally stays one"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }?
                .languageCount(for: "fr") == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the listed row's tally stays one"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }
                == sut.model.archiveProjection.openSummary,
            "the listed row and the open summary agree"
        )
    }
}

// MARK: - Landing paths

extension AppModelArchiveWriteBackTests {

    // MARK: - Per-row archive mode

    @Test("a per-row archive delivery funnels through the seam")
    func perRowDeliveryFunnelsThroughSeam() async {
        let sut = await makeSUT()
        let translation = SentenceTranslation(lang: "fr", text: "First")

        let landed = sut.model.applyTranslation(index: 0, translation: translation)

        #expect(landed, "the per-row landing reports its row swap")
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.first?.translations == [translation],
            "the store row reads back"
        )
        #expect(
            sut.model.pane.openArchive?.summary.languageCount(for: "fr")
                == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the tally refreshes from the store"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }?
                .languageCount(for: "fr") == ArchiveLanguageCount(lang: "fr", translated: 1),
            "the listed row's tally refreshes too"
        )
        #expect(
            sut.model.pane.entries.first?.translation(for: "fr") == translation,
            "the pane row swaps"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }
                == sut.model.archiveProjection.openSummary,
            "the listed row and the open summary agree"
        )
    }

    @Test("an archived landing leaves the transcript's identity readers asleep")
    func archivedLandingLeavesIdentityReadersAsleep() async {
        let sut = await makeSUT()
        let opened = ObservedValuesRecorder(read: { sut.model.pane.openSessionID })
        let viewingCode = ObservedValuesRecorder(read: { sut.model.archiveViewingCode })

        let landed = sut.model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "fr", text: "Bonjour")
        )
        await flushObservations()

        #expect(landed, "the archived landing lands")
        #expect(
            opened.values.isEmpty,
            "the opened identity is not the summary a landing rewrites"
        )
        #expect(viewingCode.values.isEmpty, "nor the viewing code derived from it")
        #expect(sut.model.pane.openSessionID == sut.id)
        #expect(sut.model.archiveViewingCode == "fr")
    }

    @Test("a per-row archive loss keeps the previous text, warns, and changes neither surface")
    func perRowLossKeepsPreviousTextAndWarns() async {
        let sut = await makeSUT(translations: [0: "Seed"])
        let summariesBefore = sut.model.archiveProjection.summaries
        let openSummaryBefore = sut.model.archiveProjection.openSummary
        #expect(sut.store.delete(id: sut.id), "the row is removed underneath the open pane")

        let landed = sut.model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "fr", text: "Next")
        )

        #expect(!landed, "the lost write reports itself")
        #expect(
            sut.model.pane.entries.first?.translation(for: "fr")?.text == "Seed",
            "the row keeps its previous text"
        )
        let warnings = archiveWarnings(sut.model)
        #expect(warnings.count == 1, "one warning for the operation")
        #expect(warnings.first?.isClosable == true, "the archive-mode warning is dismissible")
        #expect(
            warnings.first?.body == AppModel.lostTranslationWriteWarning,
            "the card carries the shared copy"
        )
        #expect(!sut.model.liveRecording.isFailed, "an archive-mode loss never latches the live session")
        #expect(sut.model.archiveProjection.summaries == summariesBefore, "a lost write leaves the cached rows alone")
        #expect(
            sut.model.archiveProjection.openSummary == openSummaryBefore,
            "a lost write leaves the open summary alone"
        )
    }

    // MARK: - Live recording

    @Test("a live recording delivery funnels through the seam")
    func liveDeliveryFunnelsThroughSeam() async throws {
        let sut = try await makeLiveSUT()
        let translation = SentenceTranslation(lang: "en", text: "Hello")

        let landed = sut.model.applyTranslation(index: 0, translation: translation)

        #expect(landed, "the live landing reports its row swap")
        #expect(
            await pollUntil {
                ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.entries.first?.translations == [translation]
            },
            "the recording row carries the queued landing"
        )
        #expect(
            sut.model.pane.entries.first?.translation(for: "en") == translation,
            "the pane row swaps to the landed text"
        )
        #expect(sut.model.archiveProjection.summaries.isEmpty, "the recording row never joins the window list")
        #expect(sut.model.archiveProjection.openSummary == nil, "a live write opens no session")
        #expect(!sut.model.liveRecording.isFailed, "a landed write never latches")
    }

    @Test("a landing queued before the row id is resolved still persists")
    func landingBeforeRowResolutionPersists() async throws {
        let store = isolatedArchive()
        let model = makeIdleModel(suite: "test.AppModelArchiveWriteBack.resolution", archive: store)
        await model.initialModelCheck?.value
        model.sessionController.onSessionBegin?()
        let sentence = Sentence(index: 0, startS: 0, endS: 1, lang: "ja", text: "こんにちは")
        model.pane.append(sentence)
        // Queued together, not drained: the consumer resolves the row for the
        // append and then applies the landing behind it.
        model.liveRecording.append(
            sentence: sentence,
            metadata: SessionMetadata(
                startedAt: Date(timeIntervalSince1970: 1_000_000),
                sourceLang: "ja", targetLang: "en", model: "test-model", chunkMS: 160
            )
        )
        let translation = SentenceTranslation(lang: "en", text: "Hello")

        let landed = model.applyTranslation(index: 0, translation: translation)
        await model.liveRecording.drain()

        #expect(landed)
        let id = try #require(model.liveRecording.status.recordingID, "the drained append resolves the row")
        #expect(
            ((try? store.sessionResult(id: id).get()) ?? nil)?.entries.first?.translations == [translation],
            "the queued landing lands behind the append that creates the row"
        )
    }

    @Test("a landing after the write window closes swaps the row and writes nothing")
    func landingAfterWindowCloseSwapsOnly() async throws {
        let sut = try await makeLiveSUT()
        let translation = SentenceTranslation(lang: "en", text: "Hello")
        let pausedBefore = ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.summary.pausedMS
        #expect(await sut.model.finalizeLiveSession(durationMS: 4000), "the session finalizes")
        let storedBefore = ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.entries.first?.translations

        let landed = sut.model.applyTranslation(index: 0, translation: translation)
        await sut.model.liveRecording.drain()
        sut.model.syncPausedToArchive()
        await sut.model.liveRecording.drain()

        #expect(landed, "the row still swaps from memory")
        #expect(
            ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.entries.first?.translations == storedBefore,
            "the closed session's store row is untouched"
        )
        #expect(
            ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.summary.pausedMS == pausedBefore,
            "and so is its pause ledger"
        )
        #expect(!sut.model.liveRecording.isFailed, "a refused landing is not a write failure")
        #expect(archiveWarnings(sut.model).isEmpty, "and it posts no warning")

        // A direct landing after the finalize is refused too: the finish
        // closed the window and forgot the row.
        #expect(
            !sut.model.liveRecording.land(translation: translation, index: 0),
            "the finished recording refuses a direct landing"
        )
        await sut.model.liveRecording.drain()
        #expect(
            ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.entries.first?.translations == storedBefore,
            "the finalized recording no longer targets the closed row"
        )
    }

    @Test("the closed window alone refuses a landing, before any finalize")
    func closedWindowRefusesLandingWithoutFinalize() async throws {
        let sut = try await makeLiveSUT()
        let storedBefore = ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.entries.first?.translations

        // Close the window without finalizing: the module still holds the
        // row, so only the window gate can refuse the landing.
        sut.model.liveRecording.status.closeWindow()
        let landed = sut.model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "en", text: "Hello")
        )
        await sut.model.liveRecording.drain()

        #expect(landed, "the display row still swaps")
        #expect(
            ((try? sut.store.sessionResult(id: sut.recordingID).get()) ?? nil)?.entries.first?.translations == storedBefore,
            "the store row keeps its previous value"
        )
        #expect(!sut.model.liveRecording.isFailed, "a window refusal is not a write failure")
        #expect(archiveWarnings(sut.model).isEmpty, "and it posts no warning")
    }

    @Test("a latched session's writer starts clean at the next begin")
    func latchedWriterStartsCleanAtTheNextBegin() async throws {
        let sut = try await makeLiveSUT()
        let oldID = sut.recordingID
        #expect(sut.store.delete(id: oldID), "the recording row is removed underneath")

        // The append that finds its row gone latches the session one hop later.
        #expect(
            sut.model.liveRecording.append(
                sentence: archiveSentence(1, text: "さようなら"),
                metadata: archiveMetadata(target: "en")
            ),
            "the open window accepts the append whose row is gone"
        )
        #expect(await pollUntil { sut.model.liveRecording.isFailed }, "the lost append latches")

        // The next session's begin resets both the latch and the module's row.
        sut.model.sessionController.onSessionBegin?()
        #expect(!sut.model.liveRecording.isFailed, "the begin clears the latch")
        #expect(
            sut.model.liveRecording.append(
                sentence: archiveSentence(0, text: "おはよう"),
                metadata: archiveMetadata(target: "en")
            ),
            "the begun session accepts writes again"
        )
        await sut.model.liveRecording.drain()

        let newID = try #require(
            sut.model.liveRecording.status.recordingID, "the new session resolves its own row"
        )
        #expect(
            ((try? sut.store.sessionResult(id: newID).get()) ?? nil)?.entries.map { entry in entry.sentence.text } == ["おはよう"],
            "the new session's append lands on its own row"
        )
    }

    @Test("a live loss latches and still swaps the row")
    func liveLossLatchesAndSwapsRow() async throws {
        let sut = try await makeLiveSUT()
        let translation = SentenceTranslation(lang: "en", text: "Hello")
        let summariesBefore = sut.model.archiveProjection.summaries
        #expect(sut.store.delete(id: sut.recordingID), "the recording row is removed underneath")

        let landed = sut.model.applyTranslation(index: 0, translation: translation)

        #expect(landed, "the display-from-memory swap still reports itself")
        #expect(
            await pollUntil { sut.model.liveRecording.isFailed },
            "the lost write latches the session"
        )
        #expect(!sut.model.archiveAvailable, "the latched session reads as unavailable")
        let warnings = archiveWarnings(sut.model)
        #expect(warnings.count == 1, "one warning for the session")
        #expect(warnings.first?.isClosable == false, "the live warning is a persistent condition")
        #expect(
            sut.model.pane.entries.first?.translation(for: "en") == translation,
            "the row is swapped although the store lacks the write"
        )
        #expect(sut.model.archiveProjection.summaries == summariesBefore, "a lost write leaves the window list alone")
        #expect(sut.model.archiveProjection.openSummary == nil, "a lost live write opens nothing")
    }

    // MARK: - Bulk runs

    @Test("a bulk run funnels through the seam")
    func bulkRunFunnelsThroughSeam() async {
        let sut = await makeSUT()
        let engine = ScriptedArchiveEngine()
        install(engine, for: .google, on: sut.model)
        let expectedLandings = expectedFRResults.map { translation in [translation] }

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")

        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "the run lands every sentence through the seam"
        )
        #expect(engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"]])
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.map { entry in entry.translations }
                == expectedLandings,
            "every landed pull persists in the store"
        )
        #expect(
            sut.model.pane.entries.map { entry in entry.translations } == expectedLandings,
            "the pane swaps each row to its landed translation"
        )
        #expect(
            sut.model.pane.openArchive?.summary.languageCount(for: "fr")
                == ArchiveLanguageCount(lang: "fr", translated: 3),
            "the banner's language count refreshes from the projection"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }?
                .languageCount(for: "fr") == ArchiveLanguageCount(lang: "fr", translated: 3),
            "the listed row carries the same count"
        )
        #expect(
            sut.model.archiveProjection.summaries.first { summary in summary.id == sut.id }
                == sut.model.archiveProjection.openSummary,
            "the listed row and the open summary agree"
        )
        #expect(
            sut.model.archiveTranslationJob.translatedCount == 3,
            "the run counts every landing"
        )
        #expect(
            sut.model.archiveTranslationJob.failureIndexes.isEmpty,
            "no sentence counts as failed"
        )

        sut.model.closeArchive()
        sut.model.openArchiveSession(id: sut.id)
        #expect(
            sut.model.pane.entries.compactMap { entry in entry.translation(for: "fr")?.text }
                == ["T:こんにちは", "T:さようなら", "T:おはよう"],
            "a reopen reads every write-back out of the store"
        )
    }

    @Test("both landing paths agree on the lost-write contract")
    func pathsAgreeOnLostWriteContract() async {
        let perRow = await makeSUT(translations: [0: "Seed"])
        let perRowSummariesBefore = perRow.model.archiveProjection.summaries
        let perRowOpenSummaryBefore = perRow.model.archiveProjection.openSummary
        #expect(perRow.store.delete(id: perRow.id), "the open archive's row vanishes")
        let perRowReported = perRow.model.applyTranslation(
            index: 0, translation: SentenceTranslation(lang: "fr", text: "Next")
        )

        let bulk = await makeSUT(translations: [0: "Seed"])
        let bulkSummariesBefore = bulk.model.archiveProjection.summaries
        let bulkOpenSummaryBefore = bulk.model.archiveProjection.openSummary
        let engine = ScriptedArchiveEngine()
        install(engine, for: .google, on: bulk.model)
        #expect(bulk.store.delete(id: bulk.id), "the run's row vanishes underneath")
        bulk.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(bulk.model, translated: 0) },
            "the run winds down on the lost writes"
        )

        // The identical facts, asserted for both paths side by side: the
        // store holds nothing, neither cached surface changes, one closable
        // card carries the shared copy, and no pane row claims a translation
        // the store lacks.
        #expect(perRow.store.requireSession(id: perRow.id) == nil, "per-row: the store holds no session")
        #expect(bulk.store.requireSession(id: bulk.id) == nil, "bulk: the store holds no session")
        #expect(
            perRow.model.archiveProjection.summaries == perRowSummariesBefore,
            "per-row: the cached rows are unchanged"
        )
        #expect(
            perRow.model.archiveProjection.openSummary == perRowOpenSummaryBefore,
            "per-row: the open summary is unchanged"
        )
        #expect(
            bulk.model.archiveProjection.summaries == bulkSummariesBefore,
            "bulk: the cached rows are unchanged"
        )
        #expect(
            bulk.model.archiveProjection.openSummary == bulkOpenSummaryBefore,
            "bulk: the open summary is unchanged"
        )
        assertLostWriteReport(perRow: perRow.model, bulk: bulk.model, perRowReported: perRowReported)
    }

    @Test("lost store writes count as failed sentences and warn once per run")
    func lostStoreWritesFailSentencesAndWarnOnce() async {
        let sut = await makeSUT()
        let gate = CountingGate()
        let engine = ScriptedArchiveEngine(gate: gate)
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                sut.model.archiveTranslationRunning && engine.recordedBatches.count == 1
            },
            "the run parks on its first sentence"
        )

        // The session row vanishes under the run (a delete, or a store
        // fault): every upsert for it now fails on the session foreign key.
        #expect(sut.store.delete(id: sut.id))

        gate.release()
        gate.release()
        gate.release()
        #expect(
            await pollUntil(timeout: resultTimeout) { !sut.model.archiveTranslationRunning },
            "the run winds down"
        )
        #expect(
            sut.model.archiveTranslationJob.failureIndexes == [0, 1, 2],
            "every lost write is a retryable failure"
        )
        #expect(sut.model.archiveTranslationJob.translatedCount == 0, "no lost write is counted as a success")
        let warnings = sut.model.toasts.toasts.filter { toast in toast.key == ToastKey.archiveUnavailable }
        #expect(warnings.count == 1, "one warning card covers the run, not one per sentence")
        #expect(warnings.first?.isClosable == true, "the archive-mode warning is dismissible")
        #expect(
            sut.model.pane.entries.allSatisfy { entry in entry.translation(for: "fr") == nil },
            "a lost write leaves the pane row on its previous placeholder"
        )
        #expect(
            archiveToast(sut.model)?.body == "0/3 translated to Français · 3 failed",
            "the summary reports the lost writes honestly"
        )

        // The store still lacks every translation while the pane shows none
        // either, so the next run's scope agrees with the summary: missing,
        // and every sentence is sent.
        gate.release()
        gate.release()
        gate.release()
        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")
        #expect(
            await pollUntil(timeout: resultTimeout) {
                engine.recordedBatches.count == 6 && !sut.model.archiveTranslationRunning
            },
            "the fresh run sends every sentence"
        )
        #expect(
            sut.model.archiveTranslationJob.lastRun?.request.scope == .missing,
            "the scope stays missing — no phantom rows narrow or widen it"
        )
    }

    @Test("a complete language reruns the whole session and overwrites the stored texts")
    func completeLanguageRerunsWholeSession() async {
        let sut = await makeSUT(translations: [0: "Seed 0", 1: "Seed 1", 2: "Seed 2"])
        let engine = ScriptedArchiveEngine()
        install(engine, for: .google, on: sut.model)

        sut.model.beginArchiveTranslation(engine: .google, lang: "fr")

        #expect(
            await pollUntil(timeout: resultTimeout) { runFinished(sut.model, translated: 3) },
            "the complete language re-runs every sentence"
        )
        #expect(
            engine.recordedBatches == [["こんにちは"], ["さようなら"], ["おはよう"]],
            "the whole session is sent, not the (empty) missing set"
        )
        #expect(
            ((try? sut.store.sessionResult(id: sut.id).get()) ?? nil)?.entries.map { entry in entry.translations } == expectedFRLandings,
            "every stored seed is overwritten by the fresh pass"
        )
    }
}
