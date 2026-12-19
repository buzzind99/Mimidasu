import Foundation
@testable import Mimidasu
import Testing

/// Tests `CrispASREngine` span-decode exclusivity (concurrent spans, stream
/// opening, and the independence of span waiters from drain wake-ups) and
/// the unbound-timings refusal over the scripted fake library, split from
/// the span suite to keep each file focused. Runs without a model or the
/// native runtime.
@Suite("CrispASREngine (fake library, span exclusivity)", Tier2Trait())
struct CrispASREngineSpanExclusivityTests {
    private let tmp: TemporaryDirectory

    init() throws {
        tmp = try TemporaryDirectory(prefix: "mimidasu-crisp-span-exclusivity")
    }

    private var loudSecond: [Float] {
        [Float](repeating: 0.1, count: CrispASREngine.sampleRate)
    }

    @Test("a second concurrent span decode throws while one is in flight")
    func concurrentSpanDecodeThrows() async throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 100)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let engine = try makePreparedCrispEngine(library, in: tmp)
        let pcm = loudSecond

        let spanTask = Task.detached { try engine.decodeSpan(pcm: pcm, languageCode: "ja") }
        try #require(
            await pollUntilOffMain { library.transcribeEntered },
            "the first span decode entered the fake and is held"
        )
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }

        let thrown = #expect(throws: ASREngineError.self) {
            try engine.decodeSpan(pcm: pcm, languageCode: "ja")
        }
        let error = try #require(thrown)
        #expect(error == ASREngineError.createFailed("ASR span decode already in flight"))

        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        let segments = try await spanTask.value

        #expect(segments.first?.text == "span。", "the held span completes once released")
        #expect(library.transcribeSegmentCalls.count == 1, "the rejected span never reached the fake")
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
    }

    @Test("openStream throws while a span decode is in flight instead of trapping")
    func openStreamThrowsWhileSpanDecodeInFlight() async throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 100)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let engine = try makePreparedCrispEngine(library, in: tmp)
        let pcm = loudSecond

        let spanTask = Task.detached { try engine.decodeSpan(pcm: pcm, languageCode: "ja") }
        try #require(
            await pollUntilOffMain { library.transcribeEntered },
            "the span decode entered the fake and is held"
        )
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }

        let thrown = #expect(throws: ASREngineError.self) { try engine.openStream() }
        let error = try #require(thrown)
        #expect(
            error == ASREngineError.createFailed(
                "cannot open a stream while ASR work is in flight"
            )
        )

        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        _ = try await spanTask.value
        try engine.openStream() // succeeds once the span has drained
    }

    @Test("decodeSpan throws a distinct error when the runtime lacks segment timings")
    func decodeSpanThrowsWhenTimingsUnbound() throws {
        let library = FakeCrispASRLibrary()
        library.hasSegmentTimings = false
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let thrown = #expect(throws: ASREngineError.self) {
            try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")
        }
        let error = try #require(thrown)

        #expect(
            error == ASREngineError.createFailed(
                "ASR runtime lacks segment timing symbols (crispasr_session_result_segment_t0/t1)"
            )
        )
        #expect(library.transcribeSegmentCalls.isEmpty, "no decode is spent without timings")
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
    }

    @Test("the transcribe-reply fallback consumes the shared script in call order across both paths")
    func transcribeFallbackSharesOrdinalAcrossPaths() {
        let library = FakeCrispASRLibrary()
        library.transcribeReplies = ["text-one", "seg-fallback", "text-two"]
        let pcm: [Float] = [0.1]
        let text = pcm.withUnsafeBufferPointer { buffer in
            library.transcribeText(
                session: nil, pcm: Span(_unsafeElements: buffer), languageCode: "ja"
            )
        }
        let segments = pcm.withUnsafeBufferPointer { buffer in
            library.transcribeSegments(
                session: nil, pcm: Span(_unsafeElements: buffer), languageCode: "ja"
            )
        }
        let textAgain = pcm.withUnsafeBufferPointer { buffer in
            library.transcribeText(
                session: nil, pcm: Span(_unsafeElements: buffer), languageCode: "ja"
            )
        }

        #expect(text == "text-one")
        #expect(
            segments?.first?.text == "seg-fallback",
            "the segment fallback continues the shared script instead of restarting it"
        )
        #expect(textAgain == "text-two")
    }

    @Test("decodeSpan waits for an in-flight streaming decode then succeeds after release")
    func decodeSpanWaitsForStreamingDecode() async throws {
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3)] // degrade → deterministic cap finals
        library.transcribeReplies = ["キャップ。"]
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 100)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let engine = try makePreparedCrispEngine(library, in: tmp)
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }

        engine.push([Float](repeating: 0.1, count: CrispASREngine.utteranceCapSamples)) // loud cap decode
        try #require(
            await pollUntilOffMain { library.transcribeEntered },
            "the cap decode entered the fake and is held"
        )

        let pcm = loudSecond
        let spanTask = Task.detached { try engine.decodeSpan(pcm: pcm, languageCode: "ja") }
        // Give the span time to register and reach its idle wait. Entry is
        // impossible while the streaming decode holds the session (the
        // check-and-increment is one lock scope), so the assertions do not
        // depend on this settling.
        _ = await pollUntilOffMain(timeout: 0.2) { false }
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
        #expect(
            library.transcribeSegmentCalls.isEmpty,
            "the span has not entered the fake while streaming is busy"
        )

        library.transcribeHoldSemaphore?.signal()
        try #require(
            await pollUntilOffMain { crispEngineState(engine) { current in current.spanInFlight } == 1 },
            "the span entered once the streaming decode completed"
        )
        #expect(crispEngineState(engine) { current in current.decodeInFlight } == 0)
        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        let segments = try await spanTask.value

        #expect(segments.first?.text == "span。", "the waited-for span completes after release")
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
        #expect(crispEngineState(engine) { current in current.spanWaiters } == 0)
    }

    @Test("decodeSpan throws when streaming work does not idle within the drain budget")
    func decodeSpanThrowsWhenStreamingStaysBusy() throws {
        let library = FakeCrispASRLibrary()
        let engine = try makePreparedCrispEngine(library, in: tmp)
        engine.drainTimeout = 0.05
        engine.state.withLock { current in current.decodeInFlight += 1 }
        defer { engine.state.withLock { current in current.decodeInFlight -= 1 } }

        let thrown = #expect(throws: ASREngineError.self) {
            try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")
        }
        let error = try #require(thrown)

        #expect(
            error == ASREngineError.createFailed("ASR engine did not become idle for span decode")
        )
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
        #expect(library.transcribeSegmentCalls.isEmpty, "no span decode ran")
    }

    @Test("close wakes a waiting span decode and returns without burning its drain grace")
    func closeWakesWaitingSpanDecodePromptly() async throws {
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3)] // degrade → deterministic cap final
        library.transcribeReplies = ["キャップ。"]
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 100)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let engine = try makePreparedCrispEngine(library, in: tmp)
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }
        let pcm = loudSecond

        engine.push([Float](repeating: 0.1, count: CrispASREngine.utteranceCapSamples))
        try #require(
            await pollUntilOffMain { library.transcribeEntered },
            "the streaming cap decode entered the fake and is held"
        )

        let spanTask = Task.detached { try engine.decodeSpan(pcm: pcm, languageCode: "ja") }
        try #require(
            await pollUntilOffMain {
                crispEngineState(engine) { current in current.spanWaiters } == 1
                    && crispEngineState(engine) { current in current.spanInFlight } == 0
            },
            "the span decode registered as a waiter while the streaming decode is held"
        )
        // Let the waiter reach its idle wait before close latches (waiting
        // itself mutates no state this test can observe).
        _ = await pollUntilOffMain(timeout: 0.2) { false }

        let closeTask = Task.detached { engine.close() }
        try #require(
            await pollUntilOffMain { crispEngineState(engine) { current in current.closed } },
            "close latched closed and entered its drain"
        )

        let releasedAt = ContinuousClock.now
        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        let closed = await closeTask.value
        let closeElapsed = ContinuousClock.now - releasedAt

        #expect(closed, "the drained decode let close free the session")
        #expect(
            closeElapsed < .seconds(2),
            "close must wake on the decode completion, not wait out its 5 s grace"
        )
        #expect(library.closeSessionCount == 1)
        #expect(
            !library.freedUnderTranscribe,
            "the span waiter must not reach the session after the close"
        )
        let thrown = await #expect(throws: ASREngineError.self) { try await spanTask.value }
        let error = try #require(thrown)
        #expect(error == ASREngineError.engineClosed, "the waiter observes the closed latch")
        #expect(crispEngineState(engine) { current in current.spanWaiters } == 0)
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
    }

    @Test("streaming work is not dispatched behind a running span decode")
    func streamingWorkWaitsBehindSpanDecode() async throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[DecodedSegment(text: "span。", t0cs: 0, t1cs: 100)]]
        library.transcribeHoldSemaphore = DispatchSemaphore(value: 0)
        let engine = try makePreparedCrispEngine(library, in: tmp)
        let pcm = loudSecond
        defer {
            library.transcribeHoldSemaphore?.signal()
            library.transcribeHoldSemaphore = nil
        }

        let spanTask = Task.detached { try engine.decodeSpan(pcm: pcm, languageCode: "ja") }
        try #require(
            await pollUntilOffMain { library.transcribeEntered },
            "the span decode entered the fake and is held"
        )

        // A dispatch would set its in-flight flag synchronously under the
        // state lock, so these reads are decisive immediately after push.
        engine.push(pcm)
        #expect(
            crispEngineState(engine) { current in current.vadInFlight } == 0,
            "no VAD job is dispatched behind the span"
        )
        #expect(crispEngineState(engine) { current in current.decodeInFlight } == 0)
        #expect(library.vadCalls.isEmpty)
        #expect(library.transcribeCalls.isEmpty)

        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil
        _ = try await spanTask.value
        #expect(
            await pollUntilOffMain { !library.vadCalls.isEmpty },
            "held-back streaming work dispatches once the span completes"
        )
    }
}
