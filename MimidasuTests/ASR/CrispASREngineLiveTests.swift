import AVFoundation
import Foundation
@testable import Mimidasu
import Testing

/// Live-runtime suite for `CrispASREngine`: exercises the real dlopen-bound
/// `CrispASRLibrary` — symbol binding (`bind(from:)` via `open()`), the VAD
/// model-path resolution, `openSession` over the dev GGUF, the
/// `transcribeText` FFI marshalling, the `vadSlices` ABI parameters — plus
/// one end-to-end prepare → openStream → push → poll → finish pass with
/// synthesized 16 kHz speech/silence cycles.
///
/// `.serialized`: the real library's dlopen handle and the C library's VAD
/// model cache are process-global. Gated on
/// `TestEnvironment.crispRuntimeAvailable` (dylib binds + dev model
/// installed); cancels everywhere else. The VAD model is deliberately not
/// part of the gate — when it is missing the engine degrades to the
/// forced-final cap, which the end-to-end pass pins deterministically. All
/// waits are bounded (~30 s budget); no bare sleeps.
@Suite(
    "CrispASREngine (live runtime)", .serialized,
    .enabled(if: TestEnvironment.crispRuntimeAvailable), Tier3Trait(),
    .timeLimit(.minutes(2))
)
struct CrispASREngineLiveTests {

    // MARK: - Helpers

    private func session(_ engine: CrispASREngine) -> OpaquePointer? {
        engine.state.withLock { current in current.session }
    }

    private func makePreparedEngine() throws -> CrispASREngine {
        let modelURL = try #require(ModelTestFixtures.repoModelURL)
        let engine = try CrispASREngine(modelPath: modelURL)
        try engine.prepare()
        return engine
    }

    /// Alternating 0.25 s bursts of a 220 Hz sine and silence — speech-like
    /// for the VAD, loud for the RMS backstop.
    private func speechCycles(samples: Int) -> [Float] {
        (0 ..< samples).map { index -> Float in
            guard (index / (CrispASREngine.sampleRate / 4)) % 2 == 0 else { return 0 }
            let phase = Float(index) * 220.0 / Float(CrispASREngine.sampleRate) * 2 * .pi
            return 0.2 * sin(phase)
        }
    }

    /// The first seconds of the checkout's Japanese test clip (16 kHz mono)
    /// when present; nil when the clip or a decodable buffer is unavailable,
    /// so callers can fall back to synthesized audio.
    private func jaTestSpeechPcm(maxSeconds: Double = 3) throws -> [Float]? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent(
            "build/asr-bench/crispasr-0850/tools/kaggle/whisper-ja-760M-convert/ja_test.wav"
        )
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try AVAudioFile(forReading: url)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: file.fileFormat.sampleRate,
            channels: 1, interleaved: false
        ) else { return nil }
        let frames = AVAudioFrameCount(
            min(Double(file.length), maxSeconds * file.fileFormat.sampleRate)
        )
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        else { return nil }
        try file.read(into: buffer, frameCount: frames)
        guard let channelData = buffer.floatChannelData else { return nil }
        return (0 ..< Int(buffer.frameLength)).map { frame in channelData[0][frame] }
    }

    // MARK: - Library binding

    @Test("the real library binds the C symbols and resolves the VAD model when present")
    func libraryBindsAndResolvesVADModel() throws {
        let library = try CrispASRLibrary.open()

        #expect(library.hasVADSymbols)
        if let vadPath = library.vadModelPath {
            #expect(FileManager.default.fileExists(atPath: vadPath))
        }
    }

    @Test("the real library shutdown runs")
    func libraryShutdownRuns() throws {
        let library = try CrispASRLibrary.open()

        library.shutdown()
    }

    @Test("the environment VAD model override resolves when the named file exists")
    func vadModelPathEnvOverride() throws {
        let library = try CrispASRLibrary.open()
        guard library.hasVADSymbols else {
            try Test.cancel("VAD dispatcher symbols are unavailable")
        }
        let probeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-vad-env-\(UUID().uuidString).gguf")
        _ = FileManager.default.createFile(atPath: probeURL.path, contents: Data("vad".utf8))
        // The environment is process-global: save any prior value and
        // restore it exactly, rather than destroying it with an unset.
        let priorValue = getenv("MIMIDASU_VAD_MODEL").map { value in String(cString: value) }
        defer {
            try? FileManager.default.removeItem(at: probeURL)
            if let priorValue {
                setenv("MIMIDASU_VAD_MODEL", priorValue, 1)
            } else {
                unsetenv("MIMIDASU_VAD_MODEL")
            }
        }
        setenv("MIMIDASU_VAD_MODEL", probeURL.path, 1)

        #expect(library.vadModelPath == probeURL.path)
    }

    @Test("vadSlices round-trips the ABI on the real VAD model")
    func vadSlicesABIRoundTrip() throws {
        let library = try CrispASRLibrary.open()
        guard library.hasVADSymbols, let vadPath = library.vadModelPath else {
            try Test.cancel("VAD dispatcher or firered-vad.gguf is unavailable (engine degrades to cap-only)")
        }

        let pcm = speechCycles(samples: 4 * CrispASREngine.sampleRate)
        let sliceResult = pcm.withUnsafeBufferPointer { buf in
            library.vadSlices(
                modelPath: vadPath, pcm: Span(_unsafeElements: buf),
                parameters: CrispASRVADParameters(
                    threshold: CrispASREngine.vadThreshold,
                    minSpeechMS: CrispASREngine.vadMinSpeechMS,
                    minSilenceMS: CrispASREngine.vadMinSilenceMS, padMS: CrispASREngine.vadPadMS
                )
            )
        }
        let slices = try #require(sliceResult, "the dispatcher-backed ABI must not return nil")

        #expect(slices.count >= 0, "a present model must not fail the C call (negative code)")
        if slices.count > 0 {
            let spans = try #require(slices.spans)
            for span in 0 ..< Int(slices.count) {
                let start = spans[2 * span]
                let end = spans[2 * span + 1]
                #expect(start >= 0 && end <= 4.0 && start <= end, "spans are seconds within the input")
            }
        }
        library.vadFree(slices.spans)
    }

    // MARK: - Session FFI

    @Test("prepare opens a C session over the dev model and close releases it")
    func prepareOpensAndCloseReleasesSession() throws {
        let engine = try makePreparedEngine()

        #expect(session(engine) != nil)
        #expect(engine.languageCode == "ja")
        engine.close()
        #expect(session(engine) == nil)
    }

    @Test("transcribeText round-trips PCM through the FFI and returns concatenated segment text")
    func transcribeTextMarshalling() throws {
        let engine = try makePreparedEngine()
        defer { engine.close() }

        let pcm = [Float](repeating: 0, count: 2 * CrispASREngine.sampleRate) // 2 s at the conv floor
        let text = pcm.withUnsafeBufferPointer { buf in
            engine.lib.transcribeText(
                session: session(engine), pcm: Span(_unsafeElements: buf), languageCode: "ja"
            )
        }

        #expect(text != nil, "the FFI call must round-trip; empty text is a valid result")
    }

    @Test("transcribeSegments zero-pads sub-floor input and clamps timings to the unpadded duration")
    func transcribeSegmentsPadsShortInput() throws {
        let engine = try makePreparedEngine()
        defer { engine.close() }

        // Just under the encoder floor (still padded internally): real
        // speech from the test clip when present, synthesized bursts
        // otherwise.
        let clipPcm = try jaTestSpeechPcm(maxSeconds: 3)
        let source = clipPcm ?? speechCycles(samples: CrispASREngine.minDecodeSamples)
        let pcm = Array(source.prefix(CrispASREngine.minDecodeSamples - 2000))
        let maxCS = CrispASREngine.maxSegmentTimingCS(sampleCount: pcm.count)
        let segments = pcm.withUnsafeBufferPointer { buf in
            engine.lib.transcribeSegments(
                session: session(engine), pcm: Span(_unsafeElements: buf), languageCode: "ja"
            )
        }

        let harvested = try #require(segments, "the padded FFI call must round-trip")
        #expect(maxCS == 187, "30000 unpadded samples are 187 cs")
        if clipPcm != nil {
            #expect(!harvested.isEmpty, "real speech under the floor still harvests segments")
        }
        for segment in harvested {
            #expect(segment.t0cs >= 0 && segment.t1cs >= segment.t0cs)
            #expect(
                segment.t1cs <= maxCS,
                "padded-buffer timings are clamped to the unpadded 30000-sample input"
            )
        }
        if clipPcm != nil, !harvested.isEmpty {
            #expect(
                harvested.contains { segment in segment.t1cs > segment.t0cs },
                "real speech keeps a positive timing duration"
            )
        }
    }

    @Test("decodeSpan harvests real segments with timings clamped to the input duration")
    func decodeSpanHarvestsSegments() throws {
        let engine = try makePreparedEngine()
        defer { engine.close() }

        // Real speech when the test clip is present; synthesized bursts
        // otherwise. Both spans must harvest with ordered timings bounded by
        // the unpadded input duration.
        let clipPcm = try jaTestSpeechPcm()
        let pcm = clipPcm ?? speechCycles(samples: 3 * CrispASREngine.sampleRate)
        let durationCS = CrispASREngine.maxSegmentTimingCS(sampleCount: pcm.count)
        let segments = try engine.decodeSpan(pcm: pcm, languageCode: "ja")
        for segment in segments {
            #expect(segment.t0cs >= 0 && segment.t1cs >= segment.t0cs)
            #expect(segment.t1cs <= durationCS, "timings never exceed the unpadded span duration")
        }
        if clipPcm != nil {
            #expect(!segments.isEmpty, "real speech harvests at least one segment")
            #expect(
                segments.contains { segment in segment.t1cs > segment.t0cs },
                "real speech reports a positive duration"
            )
        }
        #expect(engine.poll() == nil, "span decodes never post streaming events")

        // A sub-floor span exercises the zero-padding harvest path: the
        // padded buffer's 200 cs must clamp to the 1 s of real audio.
        let short = Array(pcm.prefix(CrispASREngine.sampleRate))
        let shortDurationCS = CrispASREngine.maxSegmentTimingCS(sampleCount: short.count)
        let shortSegments = try engine.decodeSpan(pcm: short, languageCode: "ja")
        #expect(shortDurationCS == 100, "a 1 s span is 100 cs")
        for segment in shortSegments {
            #expect(segment.t0cs >= 0 && segment.t1cs >= segment.t0cs)
            #expect(segment.t1cs <= shortDurationCS, "the padded sub-floor span clamps to 100 cs")
        }
        if clipPcm != nil, !shortSegments.isEmpty {
            #expect(
                shortSegments.contains { segment in segment.t1cs > segment.t0cs },
                "real speech in the short span keeps a positive duration"
            )
        }
    }

    // MARK: - End-to-end

    /// Degraded mode makes the pipeline deterministic on synthesized audio:
    /// with VAD off, the 12 s forced-final cap is the only endpoint, and the
    /// RMS backstop guarantees loud audio reaches the decode. Pinned via the
    /// latency readback (processed samples), not ASR output quality.
    @Test("prepare → openStream → push → poll → finish processes a capped utterance end-to-end")
    func endToEndSessionPipeline() async throws {
        let engine = try makePreparedEngine()
        try engine.openStream()
        // openStream re-enables VAD; degrade after it so the 12 s forced-final
        // cap is the only endpoint on synthesized audio.
        engine.state.withLock { current in current.vadEnabled = false }

        let cap = CrispASREngine.utteranceCapSamples
        var pushed = 0
        while pushed < cap {
            let chunk = min(CrispASREngine.sampleRate, cap - pushed)
            engine.push(speechCycles(samples: chunk))
            pushed += chunk
        }

        #expect(
            await pollUntilOffMain(timeout: 30) { engine.processedSamples >= cap },
            "the cap final must decode the whole utterance"
        )

        #expect(engine.processedSamples == cap, "the cap final must decode the whole utterance")
        let drained = engine.finish()
        // Output quality is not pinned: the cap final only reaches the inbox
        // when the model produced text on the synthesized audio. When events
        // drain at all, they must be finals only.
        for event in drained {
            guard case .final = event else {
                Issue.record("finish must drain only finals, got \(event)")
                continue
            }
        }
        engine.close()
    }
}
