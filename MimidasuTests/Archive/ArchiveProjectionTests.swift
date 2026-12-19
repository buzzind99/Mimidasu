import Foundation
@testable import Mimidasu
import Testing

/// The projection's caching contract: construction loads once, a failed read
/// keeps the previous rows with a typed availability, and a landed mutation
/// refreshes at most one summary read and updates the listed row and/or the
/// open summary.
@MainActor
@Suite("ArchiveProjection", Tier2Trait())
struct ArchiveProjectionTests {

    // MARK: - Fixtures

    /// A recording row with one sentence — absent from the list until it is
    /// finalized or swept.
    private func recordingSession(_ store: ArchiveStore, startedAt: TimeInterval) -> Int64? {
        store.append(
            sentence: ArchiveProjectionFixtures.sentence(0), sessionID: nil,
            metadata: ArchiveProjectionFixtures.metadata(startedAt: startedAt)
        )
    }

    // MARK: - Loading

    @Test("init loads the summaries once and reports available")
    func initLoadsOnceAndAvailable() throws {
        let store = isolatedArchive()
        guard ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) != nil else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        let storeRows = try store.loadSummaries().get()
        #expect(recorder.summariesCalls == 1)
        #expect(recorder.summaryCalls == 0)
        #expect(model.summaries == storeRows)
        #expect(model.availability == .available)
        #expect(model.isAvailable)
    }

    @Test("a degraded store reports openFailed without calling the loader")
    func degradedStoreIsOpenFailed() {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore()
        defer { cleanup() }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(model.availability == .openFailed)
        #expect(!model.isAvailable)
        #expect(model.summaries.isEmpty)
        #expect(recorder.summariesCalls == 0)
        #expect(recorder.summaryCalls == 0)
    }

    @Test("a failed load is readFailed, not an empty archive")
    func failedLoadIsReadFailedNotEmpty() {
        let store = isolatedArchive()
        let recorder = LoadRecorder()
        let model = ArchiveProjection(
            store: store,
            loadSummaries: {
                recorder.summariesCalls += 1
                return .failure(.readFailed)
            }
        )

        #expect(model.availability == .readFailed)
        #expect(!model.isAvailable)
        #expect(model.summaries.isEmpty)
        #expect(recorder.summariesCalls == 1)
    }

    @Test("reload recovers from a read failure")
    func reloadRecoversFromReadFailure() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjection(
            store: store,
            loadSummaries: {
                recorder.summariesCalls += 1
                if recorder.summariesCalls == 1 {
                    return .failure(.readFailed)
                }
                return store.loadSummaries()
            }
        )

        #expect(model.availability == .readFailed)
        model.reload()

        #expect(recorder.summariesCalls == 2)
        #expect(model.availability == .available)
        #expect(model.summaries.map(\.id) == [id])
    }

    @Test("reloadIfUnavailable retries only after a read failure")
    func reloadIfUnavailableRetriesOnlyAfterReadFailure() {
        let store = isolatedArchive()
        guard ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) != nil else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjection(
            store: store,
            loadSummaries: {
                recorder.summariesCalls += 1
                if recorder.summariesCalls == 1 {
                    return .failure(.readFailed)
                }
                return store.loadSummaries()
            }
        )

        #expect(model.availability == .readFailed)
        model.reloadIfUnavailable()

        #expect(model.availability == .available)
        #expect(recorder.summariesCalls == 2)

        model.reloadIfUnavailable()
        #expect(recorder.summariesCalls == 2, "available rows never re-read on appear")
    }

    @Test("a landed write exposes the new summaries to observers")
    func observationTracksSummaries() async {
        let store = isolatedArchive()
        let model = ArchiveProjection(store: store)
        guard let id = store.append(
            sentence: ArchiveProjectionFixtures.sentence(0), sessionID: nil,
            metadata: ArchiveProjectionFixtures.metadata(startedAt: 1000)
        ) else {
            Issue.record("append should succeed")
            return
        }
        let rows = ObservedValuesRecorder<[ArchivedSessionSummary]>(read: { model.summaries })

        #expect(model.finalize(session: id, durationMS: 4000, saved: false))

        #expect(await pollUntil { !rows.values.isEmpty })
        #expect(rows.values.last?.map(\.id) == [id])
    }
}

// MARK: - Mutations

extension ArchiveProjectionTests {

    @Test("a passive store append and paused sync neither reload nor refresh")
    func passiveWritesDoNotReloadOrRefresh() {
        let store = isolatedArchive()
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)
        let summariesCalls = recorder.summariesCalls

        guard let id = store.append(
            sentence: ArchiveProjectionFixtures.sentence(0), sessionID: nil,
            metadata: ArchiveProjectionFixtures.metadata()
        ) else {
            Issue.record("append should succeed")
            return
        }
        #expect(store.syncPaused(session: id, pausedMS: 4200))

        #expect(recorder.summariesCalls == summariesCalls)
        #expect(recorder.summaryCalls == 0)
        #expect(!model.summaries.contains { row in row.id == id })
    }

    @Test("an upsert on a listed row refreshes just that row")
    func upsertListedRowRefreshesRow() throws {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(model.upsert(translation: SentenceTranslation(lang: "fr", text: "Bonjour"), index: 0, session: id))

        #expect(recorder.summaryCalls == 1)
        #expect(recorder.summariesCalls == 1)
        let cached = model.summaries.first { row in row.id == id }
        let stored = try store.loadSummaries().get().first { row in row.id == id }
        #expect(cached == stored)
        #expect(cached?.languageCount(for: "fr")?.translated == 1)
    }

    @Test("an upsert on a recording row refreshes nothing and reads nothing")
    func upsertRecordingRowReadsNothing() {
        let store = isolatedArchive()
        guard let id = recordingSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(model.upsert(translation: SentenceTranslation(lang: "fr", text: "Bonjour"), index: 0, session: id))

        #expect(recorder.summaryCalls == 0)
        #expect(recorder.summariesCalls == 1, "init is the only list read")
        #expect(model.summaries.isEmpty)
    }

    @Test("an upsert on one listed row leaves the other rows alone")
    func foreignListedRowRefreshes() {
        let store = isolatedArchive()
        guard let first = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000),
              let second = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 2000)
        else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(model.upsert(translation: SentenceTranslation(lang: "fr", text: "Bonjour"), index: 0, session: second))

        #expect(recorder.summaryCalls == 1)
        #expect(recorder.summariesCalls == 1)
        #expect(model.summaries.first { row in row.id == second }?.languageCount(for: "fr") != nil)
        #expect(model.summaries.first { row in row.id == first }?.languageCount(for: "fr") == nil)
    }

    @Test("addLanguage, rename, and promote each refresh their listed row")
    func addLanguageRenamePromoteRefreshListedRows() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(model.addLanguage(id: id, lang: "fr"))
        #expect(recorder.summaryCalls == 1)
        #expect(model.summaries.first { row in row.id == id }?.languageCount(for: "fr") != nil)

        #expect(model.rename(id: id, name: "  Interview  "))
        #expect(recorder.summaryCalls == 2)
        #expect(model.summaries.first { row in row.id == id }?.name == "Interview")

        #expect(model.promote(id: id))
        #expect(recorder.summaryCalls == 3)
        #expect(model.summaries.first { row in row.id == id }?.saved == true)
        #expect(recorder.summariesCalls == 1, "no full re-read on any of the three")
    }

    @Test("delete drops the cached row without any read")
    func deleteRemovesRowWithoutRead() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(model.delete(id: id))

        #expect(model.summaries.isEmpty)
        #expect(recorder.summaryCalls == 0)
        #expect(recorder.summariesCalls == 1)
    }

    @Test("finalize reloads and lists the new row at the store's order")
    func finalizeReloadsAndInserts() throws {
        let store = isolatedArchive()
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        guard let id = store.append(
            sentence: ArchiveProjectionFixtures.sentence(0), sessionID: nil,
            metadata: ArchiveProjectionFixtures.metadata(startedAt: 1000)
        ) else {
            Issue.record("append should succeed")
            return
        }
        #expect(model.summaries.isEmpty)

        #expect(model.finalize(session: id, durationMS: 4000, saved: false))

        #expect(recorder.summariesCalls == 2)
        let storedIDs = try store.loadSummaries().get().map(\.id)
        #expect(storedIDs == [id])
        #expect(model.summaries.map(\.id) == storedIDs)
    }

    @Test("the sweep reloads and flips the cached row to interrupted")
    func sweepReloadsAndFlipsStatus() {
        let store = isolatedArchive()
        guard let id = recordingSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)
        #expect(model.summaries.isEmpty)

        #expect(model.sweepInterrupted())

        #expect(recorder.summariesCalls == 2)
        #expect(model.summaries.first { row in row.id == id }?.status == .interrupted)
    }

    @Test("finalizeInterrupted reloads and lists the kept row as interrupted")
    func finalizeInterruptedReloadsAndLists() {
        let store = isolatedArchive()
        var fileMetadata = ArchiveProjectionFixtures.metadata(startedAt: 1000)
        fileMetadata.name = "Lecture.mp3"
        fileMetadata.sourceKind = .file
        fileMetadata.sourceExt = "mp3"
        fileMetadata.fileSizeBytes = 12345
        guard let id = store.append(
            sentence: ArchiveProjectionFixtures.sentence(0), sessionID: nil,
            metadata: fileMetadata
        ) else {
            Issue.record("append should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)
        #expect(model.summaries.isEmpty)

        #expect(model.finalizeInterrupted(session: id))

        #expect(recorder.summariesCalls == 2)
        let listed = model.summaries.first { row in row.id == id }
        #expect(listed?.status == .interrupted)
        #expect(listed?.isFileImport == true)
        #expect(listed?.saved == false)
    }

    @Test("a touch drops a row the store no longer holds")
    func touchDropsRowMissingFromTheStore() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(store.delete(id: id))
        model.refreshTouched(id: id)

        #expect(model.summaries.isEmpty)
        #expect(model.availability == .available)
        #expect(recorder.summaryCalls == 1)
        #expect(recorder.summariesCalls == 1)
    }

    @Test("a failed write changes neither the cached row nor the open summary")
    func lostWritesChangeNothing() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)
        let before = model.summaries

        #expect(store.delete(id: id), "the row vanishes underneath the model")
        #expect(model.upsert(translation: SentenceTranslation(lang: "fr", text: "Bonjour"), index: 0, session: id) == false)

        #expect(model.summaries == before)
        #expect(recorder.summaryCalls == 0)
        #expect(recorder.summariesCalls == 1)
    }

    @Test("failed mutations on a degraded store change nothing")
    func degradedStoreMutationsFailWithoutReadsOrRefreshes() {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore()
        defer { cleanup() }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        #expect(
            store.append(
                sentence: ArchiveProjectionFixtures.sentence(0), sessionID: 1,
                metadata: ArchiveProjectionFixtures.metadata()
            ) == nil
        )
        #expect(store.syncPaused(session: 1, pausedMS: 10) == false)
        #expect(model.upsert(translation: SentenceTranslation(lang: "fr", text: "x"), index: 0, session: 1) == false)
        #expect(model.finalize(session: 1, durationMS: 10, saved: false) == false)
        #expect(model.sweepInterrupted() == false)
        #expect(model.addLanguage(id: 1, lang: "fr") == false)
        #expect(model.rename(id: 1, name: "x") == false)
        #expect(model.promote(id: 1) == false)
        #expect(model.delete(id: 1) == false)

        #expect(recorder.summariesCalls == 0)
        #expect(recorder.summaryCalls == 0)
        #expect(model.summaries.isEmpty)
        #expect(model.availability == .openFailed)
    }

    @Test("a failed row refresh keeps the old row and reports readFailed")
    func failedRowRefreshKeepsOldRowAndSetsReadFailed() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let recorder = LoadRecorder()
        let model = ArchiveProjection(
            store: store,
            loadSummaries: {
                recorder.summariesCalls += 1
                return store.loadSummaries()
            },
            loadSummary: { _ in
                recorder.summaryCalls += 1
                return .failure(.readFailed)
            }
        )
        let before = model.summaries

        #expect(model.upsert(translation: SentenceTranslation(lang: "fr", text: "Bonjour"), index: 0, session: id))

        #expect(recorder.summaryCalls == 1)
        #expect(model.summaries == before)
        #expect(model.availability == .readFailed)
        #expect(!model.isAvailable)
    }
}

// MARK: - Typed reads

/// The typed-read mapping on the store itself, kept in the store's suite from
/// this file: the suite's own file sits two lines under the lint ceiling.
extension ArchiveStoreTests {

    @Test("read failure mapping separates a terminal open from a transient read")
    func readFailureMappingDistinguishesOpenFromTransient() {
        let success: Result<Int, ArchiveStore.ReadFailure> = ArchiveStore.mapReadFailure({ 7 }, isDegraded: false)
        #expect(success == .success(7))

        let throwingBody = { () throws -> Int in
            throw ArchiveStore.ReadFailure.readFailed
        }
        #expect(ArchiveStore.mapReadFailure(throwingBody, isDegraded: true) == .failure(.openFailed))
        #expect(ArchiveStore.mapReadFailure(throwingBody, isDegraded: false) == .failure(.readFailed))
    }

    @Test("typed reads on a degraded store report an open failure")
    func loadSummariesOnADegradedStoreIsOpenFailed() {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore()
        defer { cleanup() }

        #expect(store.loadSummaries() == .failure(.openFailed))
        #expect(store.summaryResult(id: 1) == .failure(.openFailed))
        #expect(store.sessionResult(id: 1) == .failure(.openFailed))
    }

    @Test("sessionResult is success-nil for an unknown id")
    func sessionResultUnknownIDIsSuccessNil() {
        let store = isolatedArchive()

        #expect(store.sessionResult(id: 999) == .success(nil))
    }

    @Test("sessionResult loads the session's reconstructed rows")
    func sessionResultLoadsEntries() throws {
        let store = isolatedArchive()
        guard let id = store.append(
            sentence: ArchiveProjectionFixtures.sentence(0), sessionID: nil,
            metadata: ArchiveProjectionFixtures.metadata()
        ) else {
            Issue.record("append should succeed")
            return
        }
        store.upsert(translation: SentenceTranslation(lang: "en", text: "Hello"), index: 0, session: id)

        let loaded = try #require(try store.sessionResult(id: id).get())
        #expect(loaded.summary.id == id)
        #expect(loaded.entries.first?.sentence.text == "こんにちは")
        #expect(loaded.entries.first?.translations == [SentenceTranslation(lang: "en", text: "Hello")])
    }
}

/// The projection's availability contract: a load that cannot open the
/// archive, a refresh on a terminally degraded store, a refresh that clears a
/// transient read failure, and a refresh that cannot open the archive.
@MainActor
extension ArchiveProjectionTests {

    // MARK: - Availability

    @Test("a load that cannot open the archive reports openFailed")
    func reloadReportsOpenFailed() {
        let store = isolatedArchive()
        let model = ArchiveProjection(
            store: store,
            loadSummaries: { .failure(.openFailed) },
            loadSummary: { _ in .failure(.openFailed) }
        )

        #expect(model.availability == .openFailed)
        #expect(!model.isAvailable)
        #expect(model.summaries.isEmpty)
    }

    @Test("a touch on a degraded store reports openFailed without reading")
    func refreshTouchedOnDegradedStoreReportsOpenFailed() {
        let (store, cleanup) = ArchiveProjectionFixtures.degradedStore()
        defer { cleanup() }
        let recorder = LoadRecorder()
        let model = ArchiveProjectionFixtures.makeProjection(store: store, recorder: recorder)

        model.refreshTouched(id: 1)

        #expect(model.availability == .openFailed)
        #expect(!model.isAvailable)
        #expect(recorder.summaryCalls == 0)
        #expect(model.summaries.isEmpty)
    }

    @Test("a touch that succeeds clears a read failure")
    func refreshTouchedClearsReadFailureAndSwapsTheRow() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let refreshed = ArchivedSessionSummary(
            id: id,
            status: .complete,
            saved: false,
            startedAt: Date(timeIntervalSince1970: 1000),
            durationS: 5,
            pausedMS: 0,
            sentenceCount: 1,
            targetLang: "en",
            model: "test-model",
            chunkMS: 160,
            name: "Refreshed",
            firstSentence: "こんにちは"
        )
        let recorder = LoadRecorder()
        let model = ArchiveProjection(
            store: store,
            loadSummaries: { store.loadSummaries() },
            loadSummary: { _ in
                recorder.summaryCalls += 1
                if recorder.summaryCalls == 1 {
                    return .failure(.readFailed)
                }
                return .success(refreshed)
            }
        )

        model.refreshTouched(id: id)
        #expect(model.availability == .readFailed)
        model.refreshTouched(id: id)

        #expect(model.availability == .available)
        #expect(model.isAvailable)
        #expect(model.summaries.first { row in row.id == id }?.name == "Refreshed")
    }

    @Test("a touch that cannot open the archive reports openFailed and keeps the rows")
    func refreshTouchedOpenFailedKeepsTheCachedRows() {
        let store = isolatedArchive()
        guard let id = ArchiveProjectionFixtures.finalizeSession(store, startedAt: 1000) else {
            Issue.record("seed should succeed")
            return
        }
        let model = ArchiveProjection(
            store: store,
            loadSummaries: { store.loadSummaries() },
            loadSummary: { _ in .failure(.openFailed) }
        )
        let before = model.summaries

        model.refreshTouched(id: id)

        #expect(model.availability == .openFailed)
        #expect(!model.isAvailable)
        #expect(model.summaries == before)
    }
}
