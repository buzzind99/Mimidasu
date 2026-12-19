import Foundation
@testable import Mimidasu
import Testing

/// Tests `CrispASREngine`'s span decode and VAD span APIs and the closed
/// latch over the scripted fake library, split from the lifecycle suite to
/// keep each file focused. Runs without a model or the native runtime.
@Suite("CrispASREngine (fake library, span)", Tier2Trait())
struct CrispASREngineSpanTests {
    private let tmp: TemporaryDirectory

    init() throws {
        tmp = try TemporaryDirectory(prefix: "mimidasu-crisp-span")
    }

    private var loudSecond: [Float] {
        [Float](repeating: 0.1, count: CrispASREngine.sampleRate)
    }

    // MARK: - decodeSpan / vadSpans

    @Test("decodeSpan returns sanitized segments with centisecond timings")
    func decodeSpanReturnsSanitizedSegments() throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[
            DecodedSegment(text: " こんにちは。 ", t0cs: 12, t1cs: 40),
            DecodedSegment(text: "<sil>", t0cs: 40, t1cs: 50),
            DecodedSegment(text: "世界。", t0cs: 50, t1cs: 100)
        ]]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let segments = try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")

        #expect(segments.count == 3, "segments that sanitize to empty are kept for the caller to count")
        #expect(segments[0].text == "こんにちは。" && segments[0].t0cs == 12 && segments[0].t1cs == 40)
        #expect(segments[1].text == "" && segments[1].t0cs == 40 && segments[1].t1cs == 50)
        #expect(segments[2].text == "世界。" && segments[2].t0cs == 50 && segments[2].t1cs == 100)
        #expect(library.transcribeSegmentCalls.count == 1)
        #expect(
            library.transcribeSegmentCalls.first?.pcmCount == 2 * CrispASREngine.sampleRate,
            "a short span is zero-padded like decode()"
        )
        #expect(engine.poll() == nil, "span decodes never post streaming events")
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
    }

    @Test("decodeSpan clamps padded-buffer timings to the unpadded span duration")
    func decodeSpanClampsTimingsToUnpaddedDuration() throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[
            DecodedSegment(text: "はい。", t0cs: 0, t1cs: 200),
            DecodedSegment(text: "負の開始。", t0cs: -5, t1cs: 200),
            DecodedSegment(text: "はみ出し。", t0cs: 340, t1cs: 350)
        ]]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let oneSecond = try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")
        #expect(
            oneSecond.map(\.t0cs) == [0, -5, 100],
            "starts clamp to 100 cs; a negative start stays negative for the mapper to drop"
        )
        #expect(
            oneSecond.map(\.t1cs) == [100, 100, 100],
            "the padded buffer's 200 cs clamps to the 1 s of real audio"
        )

        let halfSecond = Array(loudSecond.prefix(CrispASREngine.sampleRate / 2))
        let half = try engine.decodeSpan(pcm: halfSecond, languageCode: "ja")
        #expect(half.map(\.t0cs) == [0, -5, 50])
        #expect(half.map(\.t1cs) == [50, 50, 50], "a 0.5 s span clamps to 50 cs")

        let underFloor = [Float](repeating: 0.1, count: 30000)
        let nearFloor = try engine.decodeSpan(pcm: underFloor, languageCode: "ja")
        #expect(nearFloor.map(\.t0cs) == [0, -5, 187])
        #expect(
            nearFloor.map(\.t1cs) == [187, 187, 187],
            "30000 real samples are 187 cs even though the fake receives the padded 32000"
        )
        #expect(
            library.transcribeSegmentCalls.map(\.pcmCount) == [32000, 32000, 32000],
            "each sub-floor span is zero-padded before the library call"
        )
    }

    @Test("decodeSpan keeps valid timings for a span at or above the padding floor")
    func decodeSpanKeepsValidLongSpanTimings() throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [[
            DecodedSegment(text: "前半。", t0cs: 25, t1cs: 125),
            DecodedSegment(text: "後半。", t0cs: 125, t1cs: 300),
            DecodedSegment(text: "はみ出し。", t0cs: 290, t1cs: 420)
        ]]
        let engine = try makePreparedCrispEngine(library, in: tmp)
        let threeSeconds = [Float](repeating: 0.1, count: 3 * CrispASREngine.sampleRate)

        let segments = try engine.decodeSpan(pcm: threeSeconds, languageCode: "ja")

        #expect(segments.map(\.t0cs) == [25, 125, 290])
        #expect(
            segments.map(\.t1cs) == [125, 300, 300],
            "in-range timings stay; one past the 3 s span clamps to 300 cs"
        )
        #expect(
            library.transcribeSegmentCalls.first?.pcmCount == 48000,
            "a span at or above the floor is not padded"
        )
    }

    @Test("decodeSpan falls back to the scripted transcribe replies when no segment replies are set")
    func decodeSpanFallsBackToTranscribeReplies() throws {
        let library = FakeCrispASRLibrary()
        library.transcribeReplies = ["fallback。"]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let segments = try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")

        #expect(segments.count == 1)
        #expect(segments[0].text == "fallback。" && segments[0].t0cs == 0 && segments[0].t1cs == 0)
    }

    @Test("the fake serves segment replies in order, repeating the last")
    func fakeTranscribeSegmentsRoundTrip() throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [
            [DecodedSegment(text: "one", t0cs: 1, t1cs: 2)],
            [DecodedSegment(text: "two", t0cs: 3, t1cs: 4), DecodedSegment(text: "three", t0cs: 5, t1cs: 6)]
        ]
        let pcm: [Float] = [0.1, 0.2]
        func call() -> [DecodedSegment]? {
            pcm.withUnsafeBufferPointer { buffer in
                library.transcribeSegments(
                    session: nil, pcm: Span(_unsafeElements: buffer), languageCode: "ja"
                )
            }
        }

        let first = try #require(call())
        let second = try #require(call())
        let repeated = try #require(call())

        #expect(first.count == 1 && first[0].text == "one" && first[0].t0cs == 1 && first[0].t1cs == 2)
        #expect(second.count == 2 && second[1].text == "three" && second[1].t0cs == 5)
        #expect(repeated.count == 2 && repeated[0].text == "two", "the last reply repeats")
        #expect(library.transcribeSegmentCalls.count == 3)
    }

    @Test("decodeSpan throws instead of returning empty when the segment decode fails")
    func decodeSpanThrowsOnFailedSegmentDecode() throws {
        let library = FakeCrispASRLibrary()
        library.transcribeSegmentReplies = [nil]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let thrown = #expect(throws: ASREngineError.self) {
            try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")
        }
        let error = try #require(thrown)

        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(
            crispEngineState(engine) { current in current.spanInFlight } == 0,
            "the counter is released on failure"
        )
    }

    @Test("decodeSpan after close throws .engineClosed")
    func decodeSpanAfterCloseThrows() throws {
        let library = FakeCrispASRLibrary()
        let engine = try makePreparedCrispEngine(library, in: tmp)

        engine.close()

        let thrown = #expect(throws: ASREngineError.self) {
            try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")
        }
        let error = try #require(thrown)
        #expect(error == ASREngineError.engineClosed)
    }

    @Test("prepare after close throws .engineClosed, while warm reuse still works before it")
    func prepareAfterCloseThrowsEngineClosed() throws {
        let library = FakeCrispASRLibrary()
        let engine = try makePreparedCrispEngine(library, in: tmp)

        try engine.prepare() // warm reuse of the still-open session
        #expect(library.openSessionCount == 1)

        engine.close()

        let thrown = #expect(throws: ASREngineError.self) { try engine.prepare() }
        let error = try #require(thrown)
        #expect(error == ASREngineError.engineClosed)
        #expect(library.openSessionCount == 1, "a closed engine never reopens a session")
    }

    @Test("openStream after close throws .engineClosed")
    func openStreamAfterCloseThrowsEngineClosed() throws {
        let library = FakeCrispASRLibrary()
        let engine = try makePreparedCrispEngine(library, in: tmp)

        engine.close()

        let thrown = #expect(throws: ASREngineError.self) { try engine.openStream() }
        let error = try #require(thrown)
        #expect(error == ASREngineError.engineClosed)
        #expect(crispEngineState(engine) { current in current.closed }, "the closed latch stays set")
        #expect(
            crispEngineState(engine) { current in current.finishing },
            "a refused open must not reset the stream state"
        )
        #expect(library.openSessionCount == 1, "a closed engine never reopens a session")
    }

    @Test("close frees the session only after an in-flight span decode drains")
    func closeFreesAfterInFlightSpanDecodeDrains() async throws {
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

        let closeTask = Task.detached { engine.close() }
        #expect(
            await pollUntilOffMain { crispEngineState(engine) { current in current.closed } },
            "close latched closed while the span decode is held"
        )
        library.transcribeHoldSemaphore?.signal()
        library.transcribeHoldSemaphore = nil // an unexpected second decode must not hang the suite
        let closed = await closeTask.value
        let segments = try await spanTask.value

        #expect(segments.first?.text == "span。")
        #expect(closed, "the span decode finished within the grace, so the session was freed")
        #expect(library.closeSessionCount == 1)
        #expect(
            !library.freedUnderTranscribe,
            "the free must follow the drained span decode, never overlap it"
        )
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
    }

    @Test("vadSpans returns speech spans in seconds and frees the span buffer")
    func vadSpansReturnsSpansInSeconds() throws {
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.spans([(start: 0.5, end: 1.5), (start: 2.0, end: 2.75)])]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let spans = try engine.vadSpans(pcm: loudSecond)

        #expect(spans.count == 2)
        #expect(spans[0].startS == 0.5 && spans[0].endS == 1.5)
        #expect(spans[1].startS == 2.0 && spans[1].endS == 2.75)
        #expect(library.vadFreeCount == 1, "the span buffer is freed")
    }

    @Test("vadSpans throws .vadUnavailable when the VAD pass fails or is unavailable")
    func vadSpansThrowsWhenVADFailsOrUnavailable() throws {
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failure(-3), .unavailable]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let failed = #expect(throws: ASREngineError.self) { try engine.vadSpans(pcm: loudSecond) }
        let failureError = try #require(failed)
        guard case .vadUnavailable = failureError else {
            Issue.record("expected .vadUnavailable for a failed VAD pass")
            return
        }
        let unavailable = #expect(throws: ASREngineError.self) { try engine.vadSpans(pcm: loudSecond) }
        let unavailableError = try #require(unavailable)
        guard case .vadUnavailable = unavailableError else {
            Issue.record("expected .vadUnavailable for an unavailable VAD dispatcher")
            return
        }
    }

    // MARK: - Span/VAD failure shapes

    @Test("decodeSpan before prepare throws instead of decoding without a session")
    func decodeSpanWithoutSessionThrows() throws {
        let library = FakeCrispASRLibrary()
        let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
        let engine = try CrispASREngine(modelPath: modelURL, library: library)

        let thrown = #expect(throws: ASREngineError.self) {
            try engine.decodeSpan(pcm: loudSecond, languageCode: "ja")
        }
        let error = try #require(thrown)

        guard case .createFailed = error else {
            Issue.record("expected .createFailed, got \(error)")
            return
        }
        #expect(crispEngineState(engine) { current in current.spanInFlight } == 0)
        #expect(library.transcribeSegmentCalls.isEmpty, "no decode ran without a session")
    }

    @Test("vadSpans throws .vadUnavailable when the engine has no VAD model")
    func vadSpansWithoutVADModelThrows() throws {
        let library = FakeCrispASRLibrary()
        library.vadModelPathValue = nil
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let thrown = #expect(throws: ASREngineError.self) { try engine.vadSpans(pcm: loudSecond) }
        let error = try #require(thrown)

        guard case .vadUnavailable = error else {
            Issue.record("expected .vadUnavailable, got \(error)")
            return
        }
    }

    @Test("vadSpans frees a span buffer returned together with a failure code")
    func vadSpansFreesBufferOnFailureCode() throws {
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.failureWithSpans(-2)]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let thrown = #expect(throws: ASREngineError.self) { try engine.vadSpans(pcm: loudSecond) }
        let error = try #require(thrown)

        guard case .vadUnavailable = error else {
            Issue.record("expected .vadUnavailable, got \(error)")
            return
        }
        #expect(library.vadFreeCount == 1, "the failure buffer is freed before the throw")
    }

    @Test("vadSpans throws when the runtime reports spans without data")
    func vadSpansThrowsOnSpansWithoutData() throws {
        let library = FakeCrispASRLibrary()
        library.vadReplies = [.spansWithoutData(2)]
        let engine = try makePreparedCrispEngine(library, in: tmp)

        let thrown = #expect(throws: ASREngineError.self) { try engine.vadSpans(pcm: loudSecond) }
        let error = try #require(thrown)

        guard case .vadUnavailable = error else {
            Issue.record("expected .vadUnavailable, got \(error)")
            return
        }
    }

    @Test("prepare applies the FunASR cache workaround through the default environment setter")
    func prepareUsesDefaultEnvironmentSetter() throws {
        let library = FakeCrispASRLibrary()
        library.detectBackendResult = "funasr"
        let modelURL = try tmp.write(Data("gguf".utf8), named: "funasr-default.gguf")
        let engine = try CrispASREngine(modelPath: modelURL, library: library)
        defer { unsetenv("CRISPASR_FUNASR_ENC_CACHE") }

        try engine.prepare()

        #expect(library.openSessionBackends == ["funasr"])
        #expect(getenv("CRISPASR_FUNASR_ENC_CACHE") != nil, "the default setter wrote the process environment")
    }

    // MARK: - Library surface defaults

    @Test("VAD parameters default the sample rate to the audio spec")
    func vadParametersDefaultSampleRate() {
        let parameters = CrispASRVADParameters(
            threshold: 0.5, minSpeechMS: 160, minSilenceMS: 800, padMS: 30
        )

        #expect(parameters.sampleRate == CrispASREngine.sampleRate)
        #expect(parameters.threshold == 0.5)
        #expect(parameters.minSpeechMS == 160)
    }

    @Test("library doubles that omit the optional requirements get the protocol defaults")
    func libraryProtocolDefaults() {
        let library = MinimalCrispASRLibrary()
        let pcm: [Float] = [0.1]
        let segments = pcm.withUnsafeBufferPointer { buffer in
            library.transcribeSegments(
                session: nil, pcm: Span(_unsafeElements: buffer), languageCode: "ja"
            )
        }

        #expect(segments == nil, "the default segment harvest reports failure, not zero segments")
        #expect(library.hasSegmentTimings == false, "the default reports no segment timings")
        #expect(library.detectBackend(modelPath: "/tmp/model.gguf") == nil)
        library.shutdown()
    }

    @Test("firstMissingRequiredSymbol names the first missing symbol in bind order")
    func firstMissingRequiredSymbolOrder() {
        #expect(
            CrispASRLibrary.firstMissingRequiredSymbol(boundNames: [])
                == "crispasr_set_gpu_backend"
        )
        #expect(
            CrispASRLibrary.firstMissingRequiredSymbol(boundNames: ["crispasr_set_gpu_backend"])
                == "crispasr_session_open_explicit"
        )
        let allButLast = Set(CrispASRLibrary.requiredSymbolNames.dropLast())
        #expect(
            CrispASRLibrary.firstMissingRequiredSymbol(boundNames: allButLast)
                == "crispasr_detect_backend_from_gguf"
        )
        #expect(
            CrispASRLibrary.firstMissingRequiredSymbol(
                boundNames: Set(CrispASRLibrary.requiredSymbolNames)
            ) == nil
        )
    }
}

/// A `CrispASRLibraryAPI` double implementing only the requirements that
/// have no protocol default, so the defaults themselves are exercised.
private final class MinimalCrispASRLibrary: CrispASRLibraryAPI, @unchecked Sendable {
    var vadModelPath: String? {
        nil
    }

    func setGpuBackend(_ name: String) {}

    func openSession(modelPath: String, backend: String) -> OpaquePointer? {
        nil
    }

    func closeSession(_ session: OpaquePointer?) {}

    func transcribeText(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> String? {
        nil
    }

    func vadSlices(
        modelPath: String,
        pcm: borrowing Span<Float>,
        parameters: CrispASRVADParameters
    ) -> (count: Int32, spans: UnsafeMutablePointer<Float>?)? {
        nil
    }

    func vadFree(_ spans: UnsafeMutablePointer<Float>?) {}
}
