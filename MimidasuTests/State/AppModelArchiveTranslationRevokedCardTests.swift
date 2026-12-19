import Foundation
@testable import Mimidasu
import Testing

/// The revoked run's standing card and the credential the live builder
/// path carries into an archive-job resolution: a later run for the same
/// session supersedes the stale revocation card, and the engine built
/// over the saved key reports that exact key as its captured credential.
@MainActor
@Suite("AppModel archive translation revoked card")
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

    /// An empty-scope run: every sentence already translated, so the job
    /// finishes without beginning (no `.started`, no resolver call).
    private func runEmptyPass(
        model: AppModel, sessionID: Int64, sentences: [Sentence]
    ) async {
        #expect(model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
            sessionID: sessionID, lang: "en", engine: .deepl,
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

    @Test("an empty finish for another session leaves the revoked card standing")
    func emptyFinishForAnotherSessionLeavesCardStanding() async throws {
        let seeded = try makeSeededModel()
        let revokedKey = "translationRevoked-\(seeded.sessionID)"
        await runRotatingPass(
            model: seeded.model, settings: seeded.settings,
            sessionID: seeded.sessionID, sentences: seeded.sentences, revokedKey: revokedKey
        )

        // Another session's empty finish carries that session's id, so it
        // must not clear this session's card via the stale last run.
        await runEmptyPass(
            model: seeded.model, sessionID: seeded.sessionID + 1, sentences: seeded.sentences
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } != nil,
            "another session's empty finish leaves the card standing"
        )

        await runEmptyPass(
            model: seeded.model, sessionID: seeded.sessionID, sentences: seeded.sentences
        )
        #expect(
            seeded.model.toasts.toasts.first { toast in toast.key == revokedKey } == nil,
            "its own empty finish dismisses the card"
        )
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
            await pollUntil(timeout: 5) { gated.enteredCount > 0 },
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
        #expect(card?.body.contains("after 1 of 3 sentences") == true)
        let stored = try #require(
            seeded.model.archive.sessionResult(id: seeded.sessionID).successValue ?? nil
        )
        let landed = stored.entries.filter { entry in entry.translation(for: "en") != nil }
        #expect(landed.count == 1, "the landing before the deletion stands")
    }
}

/// The live-path credential capture behind an archive-job resolution: the
/// session coordinator builds the engine over the stored key and reports
/// that exact key, and the bulk resolution carries it through unchanged —
/// with no test factory short-circuiting the build.
@MainActor
@Suite("Archive translation credential capture")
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

    @Test("the live builder carries the exact credential it built with")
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
