@testable import Mimidasu
import Testing

/// Pins the live recording module's contract against a real store: the
/// session lifecycle around the write window and the first-loss latch —
/// the status window/`finish`, the silent latch, and the finalize
/// outcomes — plus the ordered FIFO behind it: queued commands land in
/// submission order, the first append resolves the recording row for
/// everything behind it, and `drain()` does not resume until those writes and
/// their main-actor callback have run.
@MainActor
@Suite("Live recording")
struct LiveRecordingTests {

    /// The module's one main-actor callback, recorded for one test.
    @MainActor
    private final class FailureLog {
        var failureCount = 0
    }

    // MARK: - Ordering

    @Test("queued writes land in submission order and drain is a barrier")
    func queuedWritesLandInSubmissionOrder() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        let failures = FailureLog()
        recording.bind(writeFailed: {
            failures.failureCount += 1
        })
        recording.status.begin()

        let first = archiveSentence(0, text: "こんにちは")
        let second = archiveSentence(1, text: "さようなら")
        let firstTranslation = SentenceTranslation(lang: "en", text: "Hello")
        let secondTranslation = SentenceTranslation(lang: "en", text: "Goodbye")

        // The pause sync queued before the row exists is a no-op; the two
        // queued after the appends land on the recorded row in order.
        #expect(recording.pause(pausedMS: 500))
        #expect(recording.append(sentence: first, metadata: archiveMetadata(target: "en")))
        #expect(recording.land(translation: firstTranslation, index: 0))
        #expect(recording.pause(pausedMS: 1500))
        #expect(recording.append(sentence: second, metadata: archiveMetadata(target: "en")))
        #expect(recording.land(translation: secondTranslation, index: 1))
        #expect(recording.pause(pausedMS: 2500))

        await recording.drain()

        let id = try #require(
            recording.status.recordingID,
            "the first successful append resolves the recording row"
        )
        #expect(failures.failureCount == 0, "every queued write landed")

        let loaded = try #require((try? store.sessionResult(id: id).get()) ?? nil, "the drained row reads back")
        #expect(loaded.summary.status == .recording, "the row is still the live recording")
        #expect(
            loaded.entries.map { entry in entry.sentence.text } == ["こんにちは", "さようなら"],
            "appends land in submission order"
        )
        #expect(
            loaded.entries.map { entry in entry.translation(for: "en")?.text }
                == ["Hello", "Goodbye"],
            "each landing lands on the row its append created"
        )
        #expect(loaded.summary.pausedMS == 2500, "the last queued pause sync wins")
    }

    @Test("a lost write latches the recording and the next begin starts clean")
    func lostWriteLatchesAndBeginStartsClean() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        let failures = FailureLog()
        recording.bind(writeFailed: {
            failures.failureCount += 1
        })
        let first = archiveSentence(0, text: "こんにちは")
        let second = archiveSentence(1, text: "さようなら")
        recording.status.begin()
        #expect(recording.append(sentence: first, metadata: archiveMetadata(target: "en")))
        await recording.drain()
        let id = try #require(recording.status.recordingID, "the first append creates the row")

        // The row vanishes underneath the session: the next write is lost.
        #expect(store.delete(id: id))
        #expect(
            recording.land(
                translation: SentenceTranslation(lang: "en", text: "Hello"), index: 0
            )
        )
        await recording.drain()

        #expect(failures.failureCount == 1, "the lost write reports exactly once")
        #expect(recording.isFailed, "the lost write latches the session")
        #expect(recording.status.recordingID == id, "the latch keeps the row it resolved")

        // A latched recording queues nothing more.
        #expect(
            !recording.append(sentence: second, metadata: archiveMetadata(target: "en")),
            "a latched session refuses appends"
        )
        await recording.drain()
        #expect(recording.status.recordingID == id, "a refused append resolves no new row")
        #expect(failures.failureCount == 1, "the refusal reports nothing new")

        // The next session starts from a clean slate.
        recording.status.begin()
        #expect(!recording.isFailed, "the begin clears the latch")
        #expect(recording.append(sentence: second, metadata: archiveMetadata(target: "en")))
        await recording.drain()
        let newID = try #require(recording.status.recordingID, "the new session resolves its own row")
        #expect(newID != id)
        #expect(
            ((try? store.sessionResult(id: newID).get()) ?? nil)?.entries.map { entry in entry.sentence.text } == ["さようなら"],
            "the new session's writes land on its own row"
        )
        #expect(failures.failureCount == 1, "a begin clears the latch without a new report")
    }

    @Test("a new begin forgets the row, so a later pause sync writes nothing")
    func beginForgetsTheRowForPauseSync() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        recording.status.begin()
        #expect(
            recording.append(
                sentence: archiveSentence(0, text: "こんにちは"),
                metadata: archiveMetadata(target: "en")
            )
        )
        await recording.drain()
        let id = try #require(recording.status.recordingID, "the append creates the row")

        recording.status.begin()
        #expect(recording.status.recordingID == nil, "the begin forgets the row")
        #expect(recording.pause(pausedMS: 4000), "the fresh window accepts the pause")
        await recording.drain()

        #expect(
            ((try? store.sessionResult(id: id).get()) ?? nil)?.summary.pausedMS == 0,
            "a forgotten row takes no pause write"
        )
    }

    // MARK: - Write window

    @Test("the write window gates every producer around begin")
    func windowGatesProducers() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        let sentence = archiveSentence(0, text: "こんにちは")
        let translation = SentenceTranslation(lang: "en", text: "Hello")

        #expect(!recording.status.acceptsWrites, "a fresh module has no open window")
        #expect(
            !recording.append(sentence: sentence, metadata: archiveMetadata(target: "en")),
            "append before begin is refused"
        )
        #expect(!recording.land(translation: translation, index: 0), "land before begin is refused")
        await recording.drain()
        // A `recording` row is not listed, so `list()` cannot see a stray
        // one: read the unlisted surface directly (the fixture's first row
        // would be id 1).
        #expect(((try? store.summaryResult(id: 1).get()) ?? nil) == nil, "a refused producer writes nothing")

        recording.status.begin()
        #expect(recording.status.acceptsWrites, "begin opens the window")
        #expect(recording.append(sentence: sentence, metadata: archiveMetadata(target: "en")))
        #expect(recording.land(translation: translation, index: 0))
        await recording.drain()

        let id = try #require(recording.status.recordingID, "the begun session resolves the row")
        #expect(
            ((try? store.sessionResult(id: id).get()) ?? nil)?.entries.count == 1,
            "the earlier refused producers queued nothing"
        )
        #expect(
            ((try? store.sessionResult(id: id).get()) ?? nil)?.entries.first?.translations == [translation],
            "a landing queued behind the first append still lands"
        )
    }

    @Test("closing the window refuses producers while keeping the row and the latch")
    func closingWindowRefusesProducersAndKeepsTheRow() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        recording.status.begin()
        #expect(
            recording.append(
                sentence: archiveSentence(0, text: "こんにちは"),
                metadata: archiveMetadata(target: "en")
            )
        )
        await recording.drain()
        let id = try #require(recording.status.recordingID, "the append creates the row")

        recording.status.closeWindow()
        #expect(!recording.status.acceptsWrites, "the closed window refuses writes")
        #expect(recording.status.recordingID == id, "the close keeps the row")
        #expect(!recording.isFailed, "the close is not a failure")
        #expect(
            !recording.append(
                sentence: archiveSentence(1, text: "さようなら"),
                metadata: archiveMetadata(target: "en")
            ),
            "a closed window refuses appends"
        )
        #expect(
            !recording.land(
                translation: SentenceTranslation(lang: "en", text: "Hello"), index: 0
            ),
            "a closed window refuses landings"
        )
        await recording.drain()
        #expect(((try? store.sessionResult(id: id).get()) ?? nil)?.entries.count == 1, "the refused producers queued nothing")

        recording.status.begin()
        #expect(recording.status.acceptsWrites, "the next begin reopens the window")
        #expect(
            recording.append(
                sentence: archiveSentence(1, text: "さようなら"),
                metadata: archiveMetadata(target: "en")
            )
        )
        await recording.drain()
        let newID = try #require(recording.status.recordingID, "the reopened session resolves a row again")
        #expect(newID != id, "the reopened session writes its own row")
    }

    // MARK: - Finish

    @Test("finish with no row reports noRow and runs no finalize")
    func finishWithNoRowReportsNoRow() async {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        recording.status.begin()
        var finalizedRows: [Int64] = []

        let outcome = await recording.finish { row in
            finalizedRows.append(row)
            return true
        }

        #expect(outcome == .noRow)
        #expect(finalizedRows.isEmpty, "an empty session has nothing to finalize")
        #expect(!recording.status.acceptsWrites, "the finish closes the window")
        #expect(recording.status.recordingID == nil)
        #expect(((try? store.summaryResult(id: 1).get()) ?? nil) == nil, "no recording row was created")
    }

    @Test("finish with a row finalizes it and forgets the row")
    func finishWithRowFinalizesAndForgets() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        recording.status.begin()
        #expect(
            recording.append(
                sentence: archiveSentence(0, text: "こんにちは"),
                metadata: archiveMetadata(target: "en")
            )
        )
        var finalizedRows: [Int64] = []

        let outcome = await recording.finish { row in
            finalizedRows.append(row)
            return store.finalize(session: row, durationMS: 4000, saved: false)
        }

        #expect(outcome == .finalized)
        let row = try #require(finalizedRows.first, "the finalize closure receives the row id")
        #expect(recording.status.recordingID == nil, "the finish forgets the row")
        #expect(!recording.status.acceptsWrites, "the finish closes the window")
        #expect(
            !recording.land(
                translation: SentenceTranslation(lang: "en", text: "Hello"), index: 0
            ),
            "a finished recording refuses a later landing"
        )
        let loaded = try #require((try? store.sessionResult(id: row).get()) ?? nil, "the finalized row exists")
        #expect(loaded.summary.status == .complete)
        #expect(loaded.entries.map { entry in entry.sentence.text } == ["こんにちは"])
    }

    @Test("finish after a pre-finalize lost write abandons the row")
    func finishAfterLostWriteAbandons() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        recording.status.begin()
        #expect(
            recording.append(
                sentence: archiveSentence(0, text: "こんにちは"),
                metadata: archiveMetadata(target: "en")
            )
        )
        await recording.drain()
        let id = try #require(recording.status.recordingID, "the append creates the row")
        #expect(store.delete(id: id), "the row vanishes underneath the session")
        #expect(
            recording.land(
                translation: SentenceTranslation(lang: "en", text: "Hello"), index: 0
            )
        )
        await recording.drain()
        #expect(recording.isFailed, "the lost write latches the session")
        var finalizedRows: [Int64] = []

        let outcome = await recording.finish { row in
            finalizedRows.append(row)
            return true
        }

        #expect(outcome == .abandoned, "the lost write leaves the row for the launch sweep")
        #expect(finalizedRows.isEmpty, "an abandoned row is never finalized")
        #expect(recording.isFailed, "the finish keeps the latch")
        #expect(recording.status.recordingID == nil)
    }

    @Test("a lost finalize reports finalizeLost and leaves the latch to the composition")
    func lostFinalizeReportsFinalizeLost() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        recording.status.begin()
        #expect(
            recording.append(
                sentence: archiveSentence(0, text: "こんにちは"),
                metadata: archiveMetadata(target: "en")
            )
        )
        await recording.drain()
        let id = try #require(recording.status.recordingID, "the append creates the row")
        var finalizedRows: [Int64] = []

        let outcome = await recording.finish { row in
            finalizedRows.append(row)
            return false
        }

        #expect(outcome == .finalizeLost)
        #expect(finalizedRows == [id], "the closure receives the row it could not finalize")
        #expect(!recording.isFailed, "the module leaves the verdict to the composition")
        #expect(recording.status.recordingID == nil)
        #expect(
            ((try? store.summaryResult(id: id).get()) ?? nil)?.status == .recording,
            "the unfinalized row stays for the launch sweep"
        )
    }

    // MARK: - Silent latch

    @Test("the silent latch is cleared by the next begin")
    func silentLatchIsClearedByNextBegin() async throws {
        let store = isolatedArchive()
        let recording = LiveRecording(store: store)
        let failures = FailureLog()
        recording.bind(writeFailed: {
            failures.failureCount += 1
        })
        recording.status.begin()
        #expect(
            recording.append(
                sentence: archiveSentence(0, text: "こんにちは"),
                metadata: archiveMetadata(target: "en")
            )
        )
        await recording.drain()
        let id = try #require(recording.status.recordingID, "the append creates the row")

        recording.status.latch()
        #expect(recording.isFailed, "the latch places the failure without a write")
        #expect(!recording.status.acceptsWrites, "a latched session is not writable")
        #expect(
            !recording.append(
                sentence: archiveSentence(1, text: "さようなら"),
                metadata: archiveMetadata(target: "en")
            ),
            "a latched session refuses appends"
        )
        #expect(
            !recording.land(
                translation: SentenceTranslation(lang: "en", text: "Hello"), index: 0
            ),
            "a latched session refuses landings"
        )
        recording.status.latch()
        #expect(recording.isFailed, "latching twice is still one verdict")
        #expect(failures.failureCount == 0, "the silent latch posts no failure report")
        await recording.drain()
        #expect(((try? store.sessionResult(id: id).get()) ?? nil)?.entries.count == 1, "the refused producers queued nothing")

        recording.status.begin()
        #expect(!recording.isFailed, "the begin clears the latch")
        #expect(recording.status.acceptsWrites, "and reopens the window")
    }
}
