import Foundation
@testable import Mimidasu
import Testing

/// The revoked run's standing card and the credential the live builder
/// path carries into an archive-job resolution: a later run for the same
/// session supersedes the stale revocation card, and the engine built
/// over the saved key reports that exact key as its captured credential.
@MainActor
@Suite("AppModel archive translation revoked card", Tier2Trait())
struct ArchiveTranslationRevokedCardTests {

    /// One seeded model with the settings, store row, and request
    /// sentences its revocation runs drive.
    private struct SeededModel {
        let settings: TranslationSettings
        let model: AppModel
        let sessionID: Int64
        let sentences: [Sentence]
    }

    private func makeSeededModel() throws -> SeededModel {
        let settings = isolatedTranslationSettings(suite: "test.AppModelArchiveTranslationRevoked.s1")
        try settings.saveKey("key-one", for: .deepl)
        let model = makeIdleModel(
            suite: "test.AppModelArchiveTranslationRevoked.s2",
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
        let sentences = [0, 1, 2].map { index in
            makeSentence(index: index, text: "文\(index)")
        }
        return SeededModel(
            settings: settings, model: model, sessionID: sessionID, sentences: sentences
        )
    }

    /// First run: the key rotates under the walk, so it revokes after the
    /// first landing and posts the standing card.
    private func runRotatingPass(
        model: AppModel, settings: TranslationSettings,
        sessionID: Int64, sentences: [Sentence], revokedKey: String
    ) async {
        let rotating = EchoTranslationEngine(transform: { text in
            await MainActor.run {
                try? settings.saveKey("key-two", for: .deepl)
            }
            return "T:\(text)"
        })
        model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: rotating, kind: .deepl, capturedCredential: nil)
        }
        #expect(model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: sessionID, lang: "en", engine: .deepl,
            sentences: sentences, translated: [], scope: .missing
        )))
        await model.archiveTranslationJob.run()

        let card = model.toasts.toasts.first { toast in toast.key == revokedKey }
        #expect(card?.title == "DeepL translation stopped")
        #expect(card?.style == .yellowPersistent)
        #expect(card?.isStanding == true)
    }

    /// The key is restored and the same session re-runs to completion.
    private func restoreKeyAndRerun(
        model: AppModel, settings: TranslationSettings,
        sessionID: Int64, sentences: [Sentence]
    ) async throws {
        try settings.saveKey("key-one", for: .deepl)
        model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: EchoTranslationEngine(), kind: .deepl, capturedCredential: nil)
        }
        #expect(model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: sessionID, lang: "en", engine: .deepl,
            sentences: sentences, translated: [0], scope: .missing
        )))
        await model.archiveTranslationJob.run()
    }

    /// An empty-scope run in `lang`: every sentence already translated, so
    /// the job finishes without beginning (no `.started`, no resolver call).
    private func runEmptyPass(
        model: AppModel, sessionID: Int64, sentences: [Sentence], lang: String
    ) async {
        #expect(model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: sessionID, lang: lang, engine: .deepl,
            sentences: sentences, translated: [0, 1, 2], scope: .missing
        )))
        await model.archiveTranslationJob.run()
    }

    @Test("a completed re-run for the same session dismisses the revoked card")
    func completedRerunDismissesRevokedCard() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )

        // A revocation card for another session is not this run's to clear.
        seeded.model.toasts.post(
            key: "translationRevoked-999999", style: .yellowPersistent,
            title: "Other translation stopped", body: "Another session.",
            isClosable: true
        )

        // The stale card for this session must not stand beside the finish.
        try await restoreKeyAndRerun(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences
        )

        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "the completed re-run dismisses its session's revoked card"
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == "translationRevoked-999999" } != nil,
            "another session's card stays standing"
        )
        let summary = seeded.model.toasts.toasts.first { toast in
            toast.key == ToastKey.archiveTranslation
        }
        #expect(summary?.title == "Archive translation finished")
        let stored = try #require(
            seeded.model.archive.sessionResult(id: seeded.sessionID).successValue ?? nil
        )
        let landed = stored.entries.filter { entry in entry.translation(for: "en") != nil }
        #expect(landed.count == 3, "the re-run lands the remaining sentences")
    }

    @Test("an empty finish names its own language and only its own session's card dismissal")
    func emptyFinishForAnotherSessionLeavesCardStanding() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )
        let priorRun = seeded.model.archiveTranslationJob.lastRun

        // Another session's empty finish carries that session's id, so it
        // must not clear this session's card via the stale last run — and
        // its summary names the finishing request's own German, not the
        // predecessor's English.
        await runEmptyPass(
            model: seeded.model, sessionID: seeded.sessionID + 1,
            sentences: seeded.sentences, lang: "de"
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } != nil,
            "another session's empty finish leaves the card standing"
        )
        let otherSummary = try #require(archiveToast(seeded.model))
        #expect(otherSummary.body == "Translated 0 sentences to Deutsch")
        #expect(otherSummary.action == nil)
        #expect(seeded.model.archiveTranslationJob.lastRun == priorRun)

        await runEmptyPass(
            model: seeded.model, sessionID: seeded.sessionID,
            sentences: seeded.sentences, lang: "fr"
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "its own empty finish dismisses the card"
        )
        let ownSummary = try #require(archiveToast(seeded.model))
        #expect(ownSummary.body == "Translated 0 sentences to Français")
        #expect(ownSummary.action == nil)
        #expect(seeded.model.archiveTranslationJob.lastRun == priorRun)
    }

    @Test("a re-run's start dismisses the revoked card before its first landing")
    func rerunStartDismissesCardWhileInFlight() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )
        try seeded.settings.saveKey("key-one", for: .deepl)

        let gated = GatedTranslationEngine()
        seeded.model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: gated, kind: .deepl, capturedCredential: nil)
        }
        #expect(seeded.model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: seeded.sessionID, lang: "en", engine: .deepl,
            sentences: seeded.sentences, translated: [0], scope: .missing
        )))
        let runTask = Task { await seeded.model.archiveTranslationJob.run() }
        #expect(
            await pollUntil(timeout: resultTimeout) { gated.enteredCount > 0 },
            "the re-run reached its first send"
        )
        // Parked on its first send, the run has started but not finished:
        // the card is already gone, so the start alone superseded it.
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "the start already dismissed the card"
        )
        gated.openGate()
        await runTask.value
    }

    @Test("a key deleted under a wired run posts the sticky revocation card")
    func keyDeletionPostsRevokedCard() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        let settings = seeded.settings
        let deleting = EchoTranslationEngine(transform: { text in
            await MainActor.run {
                settings.removeKey(for: .deepl)
            }
            return "T:\(text)"
        })
        seeded.model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: deleting, kind: .deepl, capturedCredential: nil)
        }
        #expect(seeded.model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: seeded.sessionID, lang: "en", engine: .deepl,
            sentences: seeded.sentences, translated: [], scope: .missing
        )))
        await seeded.model.archiveTranslationJob.run()

        #expect(!seeded.settings.hasKey(for: .deepl), "the deletion removed the stored key")
        let card = seeded.model.toasts.toasts.first { toast in toast.key == revokedKey }
        #expect(card?.title == "DeepL translation stopped")
        #expect(card?.style == .yellowPersistent)
        #expect(card?.isStanding == true)
        #expect(card?.body.contains("after 1 of 3 sentences") == true)
        let stored = try #require(
            seeded.model.archive.sessionResult(id: seeded.sessionID).successValue ?? nil
        )
        let landed = stored.entries.filter { entry in entry.translation(for: "en") != nil }
        #expect(landed.count == 1, "the landing before the deletion stands")
    }
}

/// The standing revocation card's lifecycle: it survives the session-scoped
/// sweep, a newly claimed run supersedes it before resolution (whether that
/// run resolves unavailable or is cancelled), a claimed run clears the
/// import kick card, and deleting the session dismisses the card.
extension ArchiveTranslationRevokedCardTests {

    @Test("the revocation card is standing and survives the session-scoped sweep")
    func revokedCardIsStandingAndSurvivesClearAll() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )
        seeded.model.toasts.post(
            key: "test.transient", style: .yellowAuto, title: "Transient", body: "Outcome"
        )

        let card = seeded.model.toasts.toasts.first { toast in toast.key == revokedKey }
        #expect(card?.isStanding == true, "the card states a standing condition")
        #expect(card?.style == .yellowPersistent)
        #expect(card?.isClosable == true)

        seeded.model.toasts.clearAll()

        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } != nil,
            "the sweep keeps the standing revocation card"
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == "test.transient" } == nil,
            "the sweep still drops session-scoped cards"
        )
    }

    @Test("a claimed run resolving unavailable dismisses the revoked card")
    func claimedRunResolvingUnavailableDismissesRevokedCard() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )
        try seeded.settings.saveKey("key-one", for: .deepl)
        seeded.model.archiveTranslationJob.resolveEngine = { _, _ in
            .unavailable(reason: "no engine for this test")
        }

        seeded.model.beginArchiveTranslation(
            engine: .deepl, lang: "fr", sessionID: seeded.sessionID
        )

        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "the claim dismisses the stale revocation card before resolution"
        )
        #expect(
            await pollUntil(timeout: resultTimeout) { !seeded.model.archiveTranslationRunning },
            "the unavailable resolution releases the claim"
        )
        #expect(seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil)
        #expect(archiveToast(seeded.model)?.title == "Archive translation unavailable")
    }

    @Test("a claimed run cancelled during resolution dismisses the revoked card")
    func claimedRunCancelledDuringResolutionDismissesRevokedCard() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )
        try seeded.settings.saveKey("key-one", for: .deepl)
        let resolutionGate = AsyncGate()
        seeded.model.archiveTranslationJob.resolveEngine = { _, _ in
            await resolutionGate.wait()
            return .cancelled
        }

        seeded.model.beginArchiveTranslation(
            engine: .deepl, lang: "fr", sessionID: seeded.sessionID
        )
        #expect(seeded.model.archiveTranslationRunning, "the run is claimed synchronously")
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "the claim already dismisses the stale revocation card"
        )
        #expect(
            await pollUntil(timeout: resultTimeout) { resolutionGate.enteredCount == 1 },
            "the run parks in resolution"
        )

        seeded.model.cancelArchiveTranslation()
        resolutionGate.open()
        #expect(
            await pollUntil(timeout: resultTimeout) { !seeded.model.archiveTranslationRunning },
            "the cancelled resolution releases the claim"
        )
        #expect(seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil)
    }

    @Test("a claimed run dismisses an import kick card")
    func claimedRunDismissesImportKickCard() async throws {
        let seeded = try makeSeededModel()
        seeded.model.toasts.post(
            key: ToastKey.fileImportKick, style: .yellowPersistent,
            title: "English translation did not start", body: "Restore the key.",
            isClosable: true
        )
        let engine = EchoTranslationEngine()
        seeded.model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: engine, kind: .deepl, capturedCredential: nil)
        }

        seeded.model.beginArchiveTranslation(
            engine: .deepl, lang: "fr", sessionID: seeded.sessionID
        )

        #expect(
            seeded.model.toasts.toasts.first { toast in
                toast.key == ToastKey.fileImportKick
            } == nil,
            "the claim supersedes the import kick card"
        )
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(seeded.model)?.title == "Archive translation finished"
                    && !seeded.model.archiveTranslationRunning
            },
            "the claimed run completes"
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in
                toast.key == ToastKey.fileImportKick
            } == nil
        )
    }

    @Test("deleting a session dismisses its revoked card")
    func deleteSessionDismissesRevokedCard() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )
        #expect(seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } != nil)

        seeded.model.deleteArchive(id: seeded.sessionID)

        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "deleting the session clears its revocation card"
        )
        let deleted: ArchivedSession? =
            seeded.model.archive.sessionResult(id: seeded.sessionID).successValue ?? nil
        #expect(deleted == nil, "the session row is gone")
    }
}

/// Empty-scope finishes after a failed run: the summary names the finishing
/// request's own language, never the predecessor's, and leaves the prior
/// run's retry record intact.
extension ArchiveTranslationRevokedCardTests {

    /// A prior run for the seeded session in English that lands two
    /// sentences and fails one, leaving its retry summary on the card.
    private func runFailingEnglishPass(
        model: AppModel, sessionID: Int64, sentences: [Sentence]
    ) async {
        let engine = ScriptedArchiveEngine()
        engine.fail(on: ["文1"])
        model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: engine, kind: .deepl, capturedCredential: nil)
        }
        #expect(model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: sessionID, lang: "en", engine: .deepl,
            sentences: sentences, translated: [], scope: .missing
        )))
        await model.archiveTranslationJob.run()
    }

    @Test("an empty finish after a failed run names its own language and keeps the retry record")
    func emptyFinishAfterFailedRunKeepsRetryRecord() async throws {
        let seeded = try makeSeededModel()
        await runFailingEnglishPass(
            model: seeded.model, sessionID: seeded.sessionID, sentences: seeded.sentences
        )
        let failedRun = try #require(seeded.model.archiveTranslationJob.lastRun)
        #expect(seeded.model.archiveTranslationJob.failureIndexes == [1])
        let retryCard = try #require(archiveToast(seeded.model))
        #expect(retryCard.body == "2/3 translated to English · 1 failed")
        #expect(retryCard.action?.label == "Retry failed sentences")

        await runEmptyPass(
            model: seeded.model, sessionID: seeded.sessionID + 1,
            sentences: seeded.sentences, lang: "de"
        )

        let otherSummary = try #require(archiveToast(seeded.model))
        #expect(otherSummary.body == "Translated 0 sentences to Deutsch")
        #expect(otherSummary.action == nil, "the empty finish never inherits the prior retry action")
        #expect(seeded.model.archiveTranslationJob.lastRun == failedRun)
        #expect(seeded.model.archiveTranslationJob.failureIndexes == [1])

        await runEmptyPass(
            model: seeded.model, sessionID: seeded.sessionID,
            sentences: seeded.sentences, lang: "fr"
        )
        #expect(archiveToast(seeded.model)?.body == "Translated 0 sentences to Français")
        #expect(seeded.model.archiveTranslationJob.lastRun == failedRun)
        #expect(seeded.model.archiveTranslationJob.failureIndexes == [1])

        let retrying = EchoTranslationEngine()
        seeded.model.archiveTranslationJob.resolveEngine = { _, _ in
            .ready(engine: retrying, kind: .deepl, capturedCredential: nil)
        }
        seeded.model.retryFailedArchiveTranslation()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                archiveToast(seeded.model)?.body == "Translated 1 sentence to English"
                    && !seeded.model.archiveTranslationRunning
            },
            "the prior run's failed sentence still retries"
        )
        #expect(retrying.recordedBatches == [["文1"]], "only the prior run's failed index retries")
    }
}

/// The live-path credential capture behind an archive-job resolution: the
/// session coordinator builds the engine over the stored key and reports
/// that exact key, and the bulk resolution carries it through unchanged —
/// with no test factory short-circuiting the build.
@MainActor
@Suite("Archive translation credential capture", Tier1Trait())
struct ArchiveCredentialCaptureTests {

    private func makeCoordinators(
        settings: TranslationSettings
    ) -> (live: TranslationSessionCoordinator, retranslate: RetranslateCoordinator) {
        let tierAvailability = AppleTierAvailability(check: { _ in false })
        let live = TranslationSessionCoordinator(
            queue: TranslationQueue(), settings: settings,
            transport: nil, tierAvailability: tierAvailability
        )
        let retranslate = RetranslateCoordinator(
            live: live, queue: TranslationQueue(), settings: settings,
            tierAvailability: tierAvailability
        )
        return (live, retranslate)
    }

    @Test("the live builder carries the exact credential it built with", Tier0Trait())
    func liveBuilderCarriesBuiltCredential() throws {
        let settings = isolatedTranslationSettings(suite: "test.ArchiveCredentialCapture.s1")
        try settings.saveKey("sk-live-deepl-1234", for: .deepl)
        let coordinators = makeCoordinators(settings: settings)

        let built = try #require(coordinators.live.makeExternalEngineCapturingCredential(
            for: .deepl, target: TargetLanguage(code: "fr")
        ))

        #expect(built.capturedCredential == "sk-live-deepl-1234")
    }

    @Test("archive job resolution over the live path carries the built credential")
    func archiveResolutionCarriesBuiltCredential() async throws {
        let settings = isolatedTranslationSettings(suite: "test.ArchiveCredentialCapture.s2")
        try settings.saveKey("sk-live-deepl-1234", for: .deepl)
        let coordinators = makeCoordinators(settings: settings)
        #expect(coordinators.retranslate.retranslateEngineFactory == nil)

        let resolution = await coordinators.retranslate.resolveArchiveJobEngine(
            selection: .deepl, target: TargetLanguage(code: "fr")
        )

        guard case let .ready(_, kind, capturedCredential) = resolution else {
            Issue.record("expected a ready resolution over the live path")
            return
        }
        #expect(kind == .deepl)
        #expect(capturedCredential == "sk-live-deepl-1234")
    }
}

/// The bulk-start preflight against a healthy store whose reads fault: the
/// session read surfaces as retryable rather than deleted or open-failed.
@MainActor
@Suite("AppModel archive translation read failure", Tier2Trait())
struct AppModelArchiveReadFailureTests {

    @Test("a faulted session read at bulk start posts the retryable unavailable card")
    func faultedReadAtBulkStartPostsRetryableCard() async throws {
        let (location, cleanup) = makeStoreLocation(
            prefix: "mimidasu-archive-translation-read-failure", filename: "archives.sqlite"
        )
        defer { cleanup() }
        let store = ArchiveStore(location: location)
        let metadata = SessionMetadata(
            startedAt: Date(), sourceLang: "ja", targetLang: "en",
            model: "Haas-ja-v1.0-GGUF", chunkMS: 160
        )
        let sessionID = try #require(store.append(
            sentence: makeSentence(index: 0, text: "一文目"), sessionID: nil, metadata: metadata
        ))
        let model = makeIdleModel(
            suite: "test.AppModelArchiveTranslationReadFailure.read",
            translationSettings: isolatedTranslationSettings(
                suite: "test.AppModelArchiveTranslationReadFailure.settings"
            ),
            archive: store
        )
        await model.initialModelCheck?.value

        let faulting = try SQLiteDatabase.writable(path: location.path)
        try faulting.execute("DROP TABLE sentences")
        faulting.close()
        #expect(!store.isDegraded, "the open handle stays healthy after the schema fault")
        guard case .failure(.readFailed) = store.sessionResult(id: sessionID) else {
            Issue.record("the dropped sentences table should surface as a read failure")
            return
        }

        model.beginArchiveTranslation(engine: .deepl, lang: "fr", sessionID: sessionID)

        let toast = try #require(archiveToast(model))
        #expect(toast.title == "Archive translation unavailable")
        #expect(toast.body == "This session couldn't be read. Try again in a moment.")
        #expect(toast.style == .yellowAuto)
        #expect(model.archiveTranslationJob.activity == .idle, "the faulted preflight claims nothing")
        #expect(model.archiveTranslationJob.lastRun == nil)
    }
}
