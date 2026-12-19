import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests the file import job against scripted decoder and ASR fakes: the
/// segment-to-sentence mapping landing hidden in the store, the no-speech
/// classification, cancel token precedence over producer death,
/// the failure splits, the VAD-absent degradation, the writer failure
/// latch, the backstop, finalize-lost, progress/ETA publication, and the
/// quit hook. Every collaborator is injected through the job seams.
@MainActor
@Suite("FileImportJob", Tier1Trait())
struct FileImportJobTests {

    // MARK: - Happy path and classification

    @Test("mapped sentences persist hidden and a clean pass completes", Tier0Trait())
    func happyPathCompletes() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0.5, endS: 2.5)]
            state.decodeResults = [.success([
                FileImportJobFixtures.segment("hello there", 160, 200),
                FileImportJobFixtures.jaSegment(),
                FileImportJobFixtures.segment("こんにちは", 300, 300),
                FileImportJobFixtures.segment("・・・", 210, 220)
            ])]
        }
        let decoder = FileImportFakeDecoder()
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        let done = await pollUntil { !harness.recorder.terminals.isEmpty }
        #expect(done)
        #expect(harness.recorder.terminals.count == 1)
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 1)
        #expect(entries.first?.sentence.index == 0)
        #expect(entries.first?.sentence.startS == 1.0)
        #expect(entries.first?.sentence.endS == 2.0)
        #expect(entries.first?.sentence.lang == "ja")
        let summary = harness.projection.summaries.first { candidate in candidate.id == sessionID }
        #expect(summary?.status == .complete)
        #expect(summary?.durationS == 3)
        #expect(summary?.isFileImport == true)
    }

    @Test("zero raw segments restage as no speech with no row", Tier0Trait())
    func noSpeechRestages() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([])]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.jobState == .staged)
        #expect(harness.job.staging.noticeTitle == "No speech detected")
        #expect(harness.projection.summaries.isEmpty)
    }

    @Test("raw segments passing no gate restage as no Japanese speech")
    func noJapaneseRestages() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.segment("hello there", 0, 100)])]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "No Japanese speech detected")
    }

    // MARK: - Cancel

    @Test("cancel with nothing persisted discards directly with no prompt")
    func cancelAtZeroDiscards() async {
        let slot = FileImportJobSlot()
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 10
            state.onServe = { serve in
                if serve == 2 {
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(asr: FileImportFakeASR(), decoder: decoder)
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.discarded] })
        #expect(harness.recorder.prompts.isEmpty)
        #expect(harness.projection.summaries.isEmpty)
    }

    // MARK: - Finalize

    @Test("a finalize that fails twice is finalizeLost with the row left recording")
    func finalizeLostAfterRetry() async {
        final class Counter: @unchecked Sendable {
            let calls = Mutex(0)
        }
        let counter = Counter()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            finalizeCompleteFn: { _, _ in
                counter.calls.withLock { current in current += 1 }
                return false
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.finalizeLost] })
        #expect(counter.calls.withLock { current in current } == 2)
        #expect(harness.projection.summaries.isEmpty)
    }

    // MARK: - Progress

    @Test("ETA appears only after five speech windows")
    func etaAfterFiveSpeechWindows() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 30)]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in state.chunkCount = 360 }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder, durationMS: 360_000)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 10) { harness.recorder.terminals == [.restaged] })
        let progresses = harness.recorder.snapshots.compactMap(\.progress)
        let etaIndexes = progresses.enumerated().compactMap { index, progress in
            progress.etaSeconds != nil ? index : nil
        }
        #expect(!etaIndexes.isEmpty)
        #expect((etaIndexes.first ?? 0) >= 4)
    }

    // MARK: - Preflight refusals

    @Test("preflight probe failure restages with the probe reason")
    func preflightProbeFailure() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            probeFn: { _, _ in .failed(.unreadable) }
        )

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en"
        )

        #expect(preparation == .refused)
        #expect(harness.job.staging.failureReason == .unreadable)
        #expect(harness.job.staging.jobState == .staged)
    }

    @Test("a cancelled preflight probe reads as aborted with no failure published", Tier0Trait())
    func preflightCancelledProbeAborts() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            probeFn: { _, _ in .failed(.cancelled) }
        )

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en"
        )

        #expect(preparation == .aborted)
        #expect(harness.job.staging.jobState == .staged, "an aborted probe restores the staged shell")
        #expect(harness.job.staging.progress == nil)
        #expect(harness.job.staging.failureReason == nil, "a cancellation is not a refusal reason")
        #expect(harness.job.staging.noticeTitle == nil)
        guard case .ready = harness.job.staging.probeOutcome else {
            Issue.record("prior ready outcome stands, got \(String(describing: harness.job.staging.probeOutcome))")
            return
        }
    }

    @Test("preflight refuses while the archive store is degraded")
    func preflightStoreDegraded() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(), storeDegraded: true
        )

        let preparation = await harness.job.preparePress(
            picks: harness.job.staging.picks, settingsTarget: "en"
        )

        #expect(preparation == .refused)
        #expect(harness.job.staging.noticeTitle == "Archive unavailable")
    }

    // MARK: - Cancel before transcribing

    @Test("cancel latched while the decoder opens restages without publishing transcribing", Tier0Trait())
    func cancelDuringPreparingRestagesWithoutTranscribing() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: decoder,
            makeDecoderFn: { _, _, _ in
                slot.flags?.latchCancel()
                return decoder
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.jobState == .staged)
        #expect(harness.job.staging.noticeTitle == "Transcription cancelled")
        let states = harness.recorder.snapshots.map(\.jobState)
        #expect(states.contains(.preparing))
        #expect(!states.contains(.transcribing), "a latched cancel never publishes transcribing")
        #expect(asr.decodeCalls == 0)
    }

    @Test("a decoder failure racing a latched cancel restages cancelled, not decode-failed")
    func decoderFailureWithCancelRestagesCancelled() async {
        let slot = FileImportJobSlot()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            makeDecoderFn: { _, _, _ in
                slot.flags?.latchCancel()
                throw FileDecodeError.audioFileOpenFailed("fake")
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Transcription cancelled")
        #expect(harness.job.staging.noticeBody?.contains("could not be decoded") == false)
        #expect(!harness.recorder.snapshots.map(\.jobState).contains(.transcribing))
    }

    @Test("cancel latched during a checkout that still returns the engine restages cancelled")
    func checkoutCancelThatReturnsEngineRestagesCancelled() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            checkoutFn: { _, _ in
                slot.flags?.latchCancel()
                return asr
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Transcription cancelled")
        #expect(!harness.recorder.snapshots.map(\.jobState).contains(.preparing))
        #expect(!harness.recorder.snapshots.map(\.jobState).contains(.transcribing))
        #expect(asr.decodeCalls == 0)
    }

    // MARK: - Short quiet speech without VAD

    @Test("VAD absence decodes a forced piece carrying a short quiet burst")
    func vadAbsentDecodesShortQuietBurst() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spansError = .vadUnavailable("no vad")
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        // 0.25 s at 0.005 inside a silent 12 s piece: whole-piece RMS is
        // ~0.00072 (under the floor) while the peak 1 s slice is ~0.0025.
        let burst = Array(repeating: Float(0.005), count: 4000)
            + Array(repeating: Float(0), count: 12000)
        decoder.configure { state in
            state.chunkCount = 12
            state.sampleValue = 0
            state.customChunksByServe = [1: burst]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.vadCalls == 1)
        #expect(asr.decodeCalls == 1, "the quiet burst's peak slice clears the forced-piece gate")
        #expect(FileImportJobFixtures.storedEntries(harness, id: sessionID).count == 1)
    }

    // MARK: - Failed discard delete

    @Test("a failed prompt-discard delete retries once then finalize-lost keeps the row")
    func failedPromptDiscardDeleteRetriesThenFinalizeLost() async {
        let slot = FileImportJobSlot()
        let deleteRows = FileImportObservedLog<[Int64]>([])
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
            deleteFn: { row in
                deleteRows.mutate { current in current.append(row) }
                return false
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { harness.recorder.prompts == [1] })
        harness.job.resolvePrompt(keep: false)

        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals == [.finalizeLost] })
        #expect(deleteRows.value.count == 2, "the failed delete retries once")
        let row = deleteRows.value.first ?? 0
        let summary = harness.store.summaryResult(id: row).successValue ?? nil
        #expect(summary?.status == .recording, "the undiscarded partial row stays recording")
        #expect(harness.projection.summaries.isEmpty, "a recording row is never listed")
    }

    // MARK: - Store failure racing a cancel

    @Test("a store failure latched before a racing cancel reports the saved-aware store notice")
    func storeFailureRacingCancelReportsStoreNotice() async {
        let slot = FileImportJobSlot()
        let store = isolatedArchive()
        let appendFailed = DispatchSemaphore(value: 0)
        let appendCalls = Mutex(0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2), (startS: 2, endS: 3)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")]),
                .success([FileImportJobFixtures.jaSegment("三つ目")])
            ]
            state.onDecode = { call in
                if call == 3 {
                    appendFailed.wait()
                    slot.flags?.latchCancel()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            appendFn: { sentences, sessionID, metadata in
                let call = appendCalls.withLock { current -> Int in
                    current += 1
                    return current
                }
                if call == 1 {
                    return store.appendBatch(
                        sentences: sentences, sessionID: sessionID, metadata: metadata
                    )
                }
                appendFailed.signal()
                return nil
            },
            archive: store
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: 5) { harness.recorder.prompts == [1] })
        #expect(harness.job.pendingFailureNotice?.title == "Couldn’t save the transcript")
        #expect(harness.job.pendingFailureNotice?.body.contains("after 1 sentence had been saved") == true)
        #expect(harness.job.pendingFailureNotice?.body.contains("nothing was kept") == false)
        #expect(harness.job.staging.noticeTitle == "Couldn’t save the transcript")
        #expect(harness.job.staging.noticeBody?.contains("after 1 sentence had been saved") == true)

        harness.job.resolvePrompt(keep: true)
        #expect(await pollUntil(timeout: 5) { harness.recorder.terminals.count == 1 })
        guard case let .interruptedKeep(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected interruptedKeep, got \(harness.recorder.terminals)")
            return
        }
        let summary = harness.projection.summaries.first { candidate in candidate.id == sessionID }
        #expect(summary?.status == .interrupted)
    }
}
