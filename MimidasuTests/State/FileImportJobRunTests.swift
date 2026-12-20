import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The cancel, producer-death, degradation, and quit cases of the import
/// job suites, split from the main declaration at the type-body-length
/// gate. Fixtures live in `FileImportJobFixtures`.
@MainActor
@Suite("FileImportJob run", Tier2Trait())
struct FileImportJobRunTests {

    enum PromptAnswer {
        case keep
        case discard
    }

    @Test(
        "cancel with landed sentences prompts by persisted count; keep finalizes interrupted, discard deletes the partial record",
        arguments: [PromptAnswer.keep, .discard]
    )
    func promptAnswerTerminal(answer: PromptAnswer) async {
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
        switch answer {
        case .keep:
            #expect(harness.job.staging.jobState == .prompting)
            harness.job.resolvePrompt(keep: true)
            #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
            guard case let .interruptedKeep(sessionID) = harness.recorder.terminals.first else {
                Issue.record("expected interruptedKeep, got \(harness.recorder.terminals)")
                return
            }
            let summary = harness.projection.summaries.first { candidate in candidate.id == sessionID }
            #expect(summary?.status == .interrupted)
            #expect(FileImportJobFixtures.storedEntries(harness, id: sessionID).count == 1)
        case .discard:
            harness.job.resolvePrompt(keep: false)
            #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals == [.discarded] })
            #expect(harness.projection.summaries.isEmpty)
        }
    }

    @Test("a token latched before producer death follows the cancel sequence, not failedWithLanded")
    func tokenPlusDeathFollowsCancel() async {
        let slot = FileImportJobSlot()
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .failure(.createFailed("boom"))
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
        #expect(harness.job.pendingFailureNotice?.title == "Transcription failed")
        #expect(
            harness.job.pendingFailureNotice?.body.contains("after 1 sentence had been saved") == true
        )
        #expect(harness.job.pendingFailureNotice?.body.contains("before any sentences") == false)
        #expect(harness.job.staging.noticeTitle == "Transcription failed")
        #expect(harness.job.staging.noticeBody?.contains("after 1 sentence had been saved") == true)
        harness.job.resolvePrompt(keep: true)
        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case .interruptedKeep = harness.recorder.terminals.first else {
            Issue.record("expected interruptedKeep, got \(harness.recorder.terminals)")
            return
        }
    }

    @Test("span decode failure at zero persisted restages with the processing copy")
    func spanFailureAtZeroRestages() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.failure(.createFailed("boom"))]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Transcription failed")
        #expect(harness.job.staging.noticeBody?.contains("Try again") == true)
    }

    @Test("span decode failure after a landing finalizes interrupted as failedWithLanded")
    func spanFailureAfterLandingFailsWithLanded() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .failure(.createFailed("boom"))
            ]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: FileImportFakeDecoder())

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals.count == 1 })
        guard case let .failedWithLanded(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected failedWithLanded, got \(harness.recorder.terminals)")
            return
        }
        let summary = harness.projection.summaries.first { candidate in candidate.id == sessionID }
        #expect(summary?.status == .interrupted)
        #expect(FileImportJobFixtures.storedEntries(harness, id: sessionID).count == 1)
        #expect(
            harness.job.pendingFailureNotice == nil,
            "the landed failure falls back to the saved-aware interrupted copy"
        )
    }

    @Test("the decoded-samples backstop aborts before any decode")
    func backstopAborts() async {
        let asr = FileImportFakeASR()
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.forcedTotal = FileImportJob.backstopSamples + 1
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Transcription stopped")
        #expect(asr.decodeCalls == 0)
    }

    @Test("a writer failure restages with the store copy at zero persisted")
    func writerFailureRestagesStoreCopy() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            appendFn: { _, _, _ in nil }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Couldn’t save the transcript")
    }

    @Test("decoder initialization failure restages with the decode copy")
    func decoderInitFailureRestages() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            makeDecoderFn: { _, _, _ in throw FileDecodeError.audioFileOpenFailed("fake") }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeBody?.contains("could not be decoded") == true)
    }

    @Test("checkout engine failure restages with the model copy")
    func checkoutFailureRestagesModelCopy() async {
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            checkoutFn: { _, _ in throw ASREngineError.createFailed("no model") }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Couldn’t prepare the model")
    }

    @Test("cancel during checkout restages with the cancelled copy")
    func checkoutCancelRestagesCancelledCopy() async {
        let slot = FileImportJobSlot()
        let harness = FileImportJobFixtures.makeHarness(
            asr: FileImportFakeASR(), decoder: FileImportFakeDecoder(),
            checkoutFn: { _, _ in
                slot.flags?.latchCancel()
                throw CancellationError()
            }
        )
        slot.job = harness.job
        slot.flags = harness.job.flags

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Transcription cancelled")
    }

    @Test("VAD failure forces whole-window pieces and decodes loud audio")
    func vadFailureDecodesLoudPieces() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spansError = .vadUnavailable("no vad")
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in state.sampleValue = 0.5 }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals.count == 1 })
        guard case .completed = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 1)
    }

    @Test("VAD failure skips silent pieces but progress still advances")
    func vadFailureSkipsSilentPieces() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spansError = .vadUnavailable("no vad")
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in state.sampleValue = 0 }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil { harness.recorder.terminals == [.restaged] })
        #expect(asr.decodeCalls == 0)
        let lastProgress = harness.recorder.snapshots.compactMap(\.progress).last
        #expect(lastProgress?.processedMS == 3000)
    }

    enum QuitBudget {
        case withinBudget
        case pastBudget
    }

    @Test(
        "quit within budget finalizes interrupted silently; quit past budget reports false, then settles after release",
        arguments: [QuitBudget.withinBudget, .pastBudget]
    )
    func quitBudgetFinishesOrSettlesAfterRelease(budget: QuitBudget) async {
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
        // Gate placement: one serve is 1 s of audio and a decode window is
        // 60 serves, so window one (decode + persist enqueue) completes
        // during serve 60. Parking serve 65 therefore latches the quit
        // only after the first sentence has persisted — the abandoned
        // in-flight window is the second one, never the first.
        decoder.configure { state in
            state.chunkCount = 70
            state.gate = gate
            state.gateAtServe = 65
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)
        #expect(await pollUntil { gate.isEntered })
        #expect(asr.decodeCalls == 1, "window one decoded before the gate was reached")

        switch budget {
        case .withinBudget:
            let quit = Task { await harness.job.finishForQuit(timeout: .seconds(5)) }
            // Release only once the quit latch has actually landed, so the
            // producer cannot race past it into a clean-EOF classification.
            #expect(await pollUntil { harness.job.flags.isQuitRequested })
            gate.open()
            let finished = await quit.value
            #expect(finished)
            #expect(await pollUntil { !harness.projection.summaries.isEmpty })
        case .pastBudget:
            // The budget expires while the producer is parked: false returns
            // without waiting for the gate, and the latch is already down.
            let finished = await harness.job.finishForQuit(timeout: .milliseconds(300))
            #expect(!finished)
            // Released, the abandoned producer honors the latched cancel,
            // drains window one's sentence, and settles it interrupted —
            // silently: no terminal reaches the recorder.
            gate.open()
            #expect(await pollUntil(timeout: resultTimeout) { !harness.projection.summaries.isEmpty })
        }
        #expect(harness.projection.summaries.first?.status == .interrupted)
        #expect(harness.recorder.terminals.isEmpty)
    }

    @Test("VAD absence skips silent forced pieces but decodes the loud one")
    func vadAbsentSkipsSilentForcedPiece() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spansError = .vadUnavailable("no vad")
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        let decoder = FileImportFakeDecoder()
        // A 24 s tail window splits into two 12 s forced pieces; only the
        // second carries signal (serve 13), so the first skips its decode.
        decoder.configure { state in
            state.chunkCount = 24
            state.sampleValue = 0
            state.sampleValuesByServe = [13: 0.05]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case .completed = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.vadCalls == 1, "the VAD failure was taken once, then forced pieces took over")
        #expect(asr.decodeCalls == 1, "only the loud forced piece decoded")
    }

    @Test("a writer failure landing mid-run stops the producer at the enqueue gate")
    func writerFailureStopsProducerAtEnqueue() async {
        let appendReturned = DispatchSemaphore(value: 0)
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment("一つ目")]),
                .success([FileImportJobFixtures.jaSegment("二つ目")])
            ]
            // Park the second decode until the writer's first batch has
            // failed, so the failure latch is down before the next enqueue.
            state.onDecode = { call in
                if call == 2 {
                    appendReturned.wait()
                }
            }
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            appendFn: { _, _, _ in
                appendReturned.signal()
                return nil
            }
        )

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals == [.restaged] })
        #expect(harness.job.staging.noticeTitle == "Couldn’t save the transcript")
        #expect(asr.decodeCalls == 2, "the producer stopped instead of decoding on")
    }
}

/// Pre-start and pre-decode edges of the import producer: aborts latched
/// before or during preflight, cancels landing at the post-checkout stat
/// recheck, the transcribing publish, and the VAD pass. Fixtures live in
/// `FileImportJobFixtures`.
@MainActor
@Suite("FileImportJob pre-start edges", Tier2Trait())
struct FileImportJobPreStartEdgeTests {

    enum PreStartLatch {
        case abortBeforePreflight
        case abortDuringStat
        case cancelAtStatRecheck
        case cancelOnTranscribingPublish
        case cancelDuringVAD

        func configureASR(_ asr: FileImportFakeASR, slot: FileImportJobSlot) {
            asr.configure { state in
                switch self {
                case .cancelAtStatRecheck, .cancelOnTranscribingPublish:
                    state.spans = [(startS: 0, endS: 2)]
                    state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
                case .cancelDuringVAD:
                    state.spans = [(startS: 0, endS: 1), (startS: 1, endS: 2)]
                    state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
                    state.onVAD = {
                        slot.flags?.latchCancel()
                    }
                case .abortBeforePreflight, .abortDuringStat:
                    break
                }
            }
        }
    }

    /// Reference box for a counter shared with the `@Sendable` probe/stat closures.
    final class PreStartCounter: Sendable {
        private let value = Mutex(0)

        func bump() -> Int {
            value.withLock { current in
                current += 1
                return current
            }
        }

        var current: Int {
            value.withLock { current in current }
        }
    }

    struct PreStartFixture {
        var harness: FileImportJobFixtures.Harness
        var asr: FileImportFakeASR
        var probeCalls: PreStartCounter
    }

    private func preStartProbeFn(
        latch: PreStartLatch, probeCalls: PreStartCounter
    ) -> (@Sendable (URL, Bool) async -> FileProbeOutcome)? {
        switch latch {
        case .abortBeforePreflight, .abortDuringStat:
            { _, _ in
                _ = probeCalls.bump()
                return .ready(FileImportJobFixtures.probeResult(), route: .audioFile)
            }
        case .cancelAtStatRecheck, .cancelOnTranscribingPublish, .cancelDuringVAD:
            nil
        }
    }

    private func preStartStatFn(
        latch: PreStartLatch, slot: FileImportJobSlot, statCalls: PreStartCounter,
        expected: FileImportFileStat
    ) -> (@Sendable (URL) -> FileImportFileStat?)? {
        switch latch {
        case .abortBeforePreflight, .cancelOnTranscribingPublish, .cancelDuringVAD:
            nil
        case .abortDuringStat:
            { _ in
                slot.flags?.abortPress()
                return expected
            }
        case .cancelAtStatRecheck:
            { _ in
                let call = statCalls.bump()
                if call == 2 {
                    slot.flags?.latchCancel()
                }
                return expected
            }
        }
    }

    private func preStartFixture(latch: PreStartLatch) -> PreStartFixture {
        let slot = FileImportJobSlot()
        let probeCalls = PreStartCounter()
        let statCalls = PreStartCounter()
        let expected = FileImportFileStat(
            sizeBytes: 12345, modificationDate: nil, pathExtension: "m4a"
        )
        let asr = FileImportFakeASR()
        latch.configureASR(asr, slot: slot)
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            probeFn: preStartProbeFn(latch: latch, probeCalls: probeCalls),
            statFn: preStartStatFn(
                latch: latch, slot: slot, statCalls: statCalls, expected: expected
            )
        )
        slot.job = harness.job
        slot.flags = harness.job.flags
        if latch == .cancelOnTranscribingPublish {
            let recorder = harness.recorder
            let job = harness.job
            job.onStagingChange = { (snapshot: FileImportStaging) in
                recorder.snapshots.append(snapshot)
                if snapshot.jobState == .transcribing {
                    job.latchCancel()
                }
            }
        }
        return PreStartFixture(harness: harness, asr: asr, probeCalls: probeCalls)
    }

    @Test(
        "a latch at a pre-start point aborts or restages before the first decode",
        arguments: [
            PreStartLatch.abortBeforePreflight, .abortDuringStat, .cancelAtStatRecheck,
            .cancelOnTranscribingPublish, .cancelDuringVAD
        ]
    )
    func preStartLatchRestoresBeforeDecode(latch: PreStartLatch) async {
        let fixture = preStartFixture(latch: latch)
        let harness = fixture.harness
        let asr = fixture.asr
        let probeCalls = fixture.probeCalls

        switch latch {
        case .abortBeforePreflight, .abortDuringStat:
            if latch == .abortBeforePreflight {
                harness.job.abortPress()
            }
            let preparation = await harness.job.preparePress(
                picks: harness.job.staging.picks, settingsTarget: "en"
            )
            #expect(preparation == .aborted)
            #expect(harness.job.staging.jobState == .staged)
            #expect(harness.job.staging.progress == nil)
            #expect(probeCalls.current == 0)
        case .cancelAtStatRecheck, .cancelOnTranscribingPublish, .cancelDuringVAD:
            await FileImportJobFixtures.pressAndProceed(harness)
            switch latch {
            case .cancelAtStatRecheck:
                #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals == [.restaged] })
                #expect(harness.job.staging.noticeTitle == "Transcription cancelled")
                #expect(!harness.recorder.snapshots.map(\.jobState).contains(.transcribing))
                #expect(asr.decodeCalls == 0)
            case .cancelOnTranscribingPublish:
                #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals == [.restaged] })
                #expect(harness.job.staging.noticeTitle == "Transcription cancelled")
                #expect(harness.recorder.snapshots.map(\.jobState).contains(.transcribing))
                #expect(asr.decodeCalls == 0)
            case .cancelDuringVAD:
                #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals == [.discarded] })
                #expect(asr.vadCalls == 1)
                #expect(asr.decodeCalls == 0)
            case .abortBeforePreflight, .abortDuringStat:
                break
            }
        }
    }
}
