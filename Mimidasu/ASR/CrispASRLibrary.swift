import Foundation

/// VAD tuning knobs passed through to `crispasr_vad_slices`.
struct CrispASRVADParameters {
    let sampleRate: Int = .init(AudioSpec.sampleRate)
    let threshold: Float
    let minSpeechMS: Int
    let minSilenceMS: Int
    let padMS: Int
}

/// One decoded segment with its timing in centiseconds.
struct DecodedSegment: Equatable, Sendable {
    let text: String
    let t0cs: Int32
    let t1cs: Int32
}

/// The library surface `CrispASREngine` drives. Exposed as a protocol so
/// tests can inject a scripted fake without dlopen — the real class keeps
/// the process-global dlopen cache behind `open()`, which stays the engine
/// init's default (`library: nil`).
protocol CrispASRLibraryAPI: AnyObject {
    /// Absolute path of the bundled FireRedVAD model, or nil.
    var vadModelPath: String? { get }
    func setGpuBackend(_ name: String)
    func openSession(modelPath: String, backend: String) -> OpaquePointer?
    func closeSession(_ session: OpaquePointer?)
    func transcribeText(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> String?
    /// Decodes `pcm` like `transcribeText`, but returns each result segment
    /// with its timing in centiseconds; `decodeSpan` clamps the times to the
    /// unpadded input duration. Nil when the C call failed or the
    /// segment-timing symbols are unbound — a failed decode is never
    /// conflated with a successful decode that produced zero segments.
    /// Segment text is copied verbatim (unsanitized); sanitizing is the
    /// engine's job, matching the `transcribeText` path.
    func transcribeSegments(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> [DecodedSegment]?
    func vadSlices(
        modelPath: String,
        pcm: borrowing Span<Float>,
        parameters: CrispASRVADParameters
    ) -> (count: Int32, spans: UnsafeMutablePointer<Float>?)?
    func vadFree(_ spans: UnsafeMutablePointer<Float>?)
    /// True when the segment-timing symbols are bound, so a span decode can
    /// harvest per-segment times. A runtime without them still serves the
    /// streaming `transcribeText` path; only span decodes fail.
    var hasSegmentTimings: Bool { get }
    /// Detects the CrispASR backend name from a GGUF's `general.architecture`
    /// header. Nil when the file can't be parsed — callers fall back to a
    /// known-good backend name.
    func detectBackend(modelPath: String) -> String?
    /// Frees the runtime's process-cached Silero, MarbleNet, and EncDec
    /// models at quit; FireRedVAD stays resident until the process exits.
    /// Default no-op: runtimes without the symbol degrade to OS reclaim.
    func shutdown()
}

extension CrispASRLibraryAPI {
    func transcribeSegments(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> [DecodedSegment]? {
        nil
    }

    var hasSegmentTimings: Bool {
        false
    }

    func detectBackend(modelPath: String) -> String? {
        nil
    }

    func shutdown() {}
}

extension CrispASRLibrary: CrispASRLibraryAPI {}

/// Process-wide dlopen/dlsym binding of `libcrispasr.dylib` (stable C session
/// ABI). The dylib is optional at build time: the app builds and launches
/// before the native runtime is installed, and `ASREngineError.runtimeNotFound`
/// surfaces a clear message when it is missing. Typed methods shield the
/// engine from the raw C ABI.
final class CrispASRLibrary {
    private typealias FnSetGpuBackend = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias FnOpenExplicit = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32
    ) -> OpaquePointer?
    private typealias FnSessionClose = @convention(c) (OpaquePointer?) -> Void
    private typealias FnTranscribeLang = @convention(c) (
        OpaquePointer?, UnsafePointer<Float>?, Int32, UnsafePointer<CChar>?
    ) -> OpaquePointer?
    private typealias FnResultNSegments = @convention(c) (OpaquePointer?) -> Int32
    private typealias FnResultSegmentText = @convention(c) (OpaquePointer?, Int32) -> UnsafePointer<CChar>?
    /// `crispasr_session_result_segment_t0` / `_t1`: segment start/end in
    /// centiseconds (the header's `int64_t` return; negative = unavailable).
    private typealias FnResultSegmentTime = @convention(c) (OpaquePointer?, Int32) -> Int64
    private typealias FnResultFree = @convention(c) (OpaquePointer?) -> Void
    /// `crispasr_vad_slices`: returns the slice count (≥ 0), or negative on
    /// error (-1 bad args, -2 alloc failed, -3 model could not be loaded).
    /// Spans are malloc'd float pairs [start_s, end_s] relative to the input
    /// PCM, freed with `crispasr_vad_free`.
    private typealias FnVadSlices = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<Float>?, Int32, Int32,
        Float, Int32, Int32, Int32, Float, Int32,
        UnsafeMutablePointer<UnsafeMutablePointer<Float>?>?
    ) -> Int32
    private typealias FnVadFree = @convention(c) (UnsafeMutablePointer<Float>?) -> Void
    /// Frees the runtime's process-cached VAD models — Silero, MarbleNet, and
    /// EncDec. FireRedVAD is not covered: its cache stays resident until the
    /// process exits, and its GPU backend is released when its model loads.
    /// Bound from two optional names: `crispasr_shutdown` (the C ABI a future
    /// runtime may export) or, on the pinned runtime, the C++-mangled
    /// `crispasr_vad_free_cache()` (`void()`, defined without `extern "C"`).
    /// Absent → the OS reclaims the cache at exit; never bind a mismatching
    /// signature.
    private typealias FnShutdown = @convention(c) () -> Void
    /// `crispasr_detect_backend_from_gguf`: >0 with the backend name written
    /// into `out_name`; 0 = unknown architecture; negative on bad args /
    /// unreadable GGUF / missing or non-string key / undersized buffer.
    private typealias FnDetectBackend = @convention(c) (
        UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int32
    ) -> Int32

    /// `n_threads` for `crispasr_session_open_explicit` — see the vendored
    /// ABI header `Mimidasu/native/include/crispasr/crispasr_session.h`.
    private static let sessionThreads: Int32 = 4

    private var fnSetGpuBackend: FnSetGpuBackend!
    private var fnOpenExplicit: FnOpenExplicit!
    private var fnSessionClose: FnSessionClose!
    private var fnTranscribeLang: FnTranscribeLang!
    private var fnResultNSegments: FnResultNSegments!
    private var fnResultSegmentText: FnResultSegmentText!
    private var fnResultSegmentT0: FnResultSegmentTime?
    private var fnResultSegmentT1: FnResultSegmentTime?
    private var fnResultFree: FnResultFree!
    private var fnVadSlices: FnVadSlices?
    private var fnVadFree: FnVadFree?
    private var fnDetectBackend: FnDetectBackend!
    private var fnShutdown: FnShutdown?
    /// Buffer for `crispasr_detect_backend_from_gguf` output — backend names
    /// ("whisper", "parakeet", "qwen3", …) are far below 64 bytes.
    private static let detectBackendBufferCap = 64
    /// Directory containing the loaded libcrispasr.dylib (from `dladdr`).
    /// Companion files (the VAD model) live next to it in every layout.
    private var dylibDirectory: String?

    /// Process-global dlopen cache: the dylib is opened once per process, so
    /// re-creating engines (warm restarts, model swaps) never re-opens it.
    /// dlopen is refcounted internally — the handle stays valid forever.
    /// `nonisolated(unsafe)`: the handle is process-immutable after this
    /// one-time initialization and dlopen is internally refcounted.
    private nonisolated(unsafe) static let library: Result<UnsafeMutableRawPointer, ASREngineError> = {
        do { return try .success(openLibrary()) } catch let error as ASREngineError {
            return .failure(error)
        } catch {
            return .failure(.runtimeNotFound(error.localizedDescription))
        }
    }()

    /// Binds the C symbols; throws `.runtimeNotFound` when the dylib cannot
    /// be loaded or lacks a required symbol.
    static func open() throws -> CrispASRLibrary {
        let handle: UnsafeMutableRawPointer
        switch library {
        case let .success(h): handle = h
        case let .failure(error): throw error
        }
        return try CrispASRLibrary(handle: handle)
    }

    private init(handle: UnsafeMutableRawPointer) throws {
        try bind(from: handle)
    }

    // MARK: - Symbols

    /// True when the runtime carries the optional VAD dispatcher ABI.
    var hasVADSymbols: Bool {
        fnVadSlices != nil && fnVadFree != nil
    }

    /// True when both segment-timing symbols bound. Optional at bind time:
    /// a runtime without them still transcribes streaming text, and span
    /// decodes fail cleanly instead of launching without timings.
    var hasSegmentTimings: Bool {
        fnResultSegmentT0 != nil && fnResultSegmentT1 != nil
    }

    /// Absolute path of the bundled FireRedVAD model, or nil. Resolution
    /// order: the DEBUG-only `MIMIDASU_VAD_MODEL` env override; next to
    /// libcrispasr.dylib (covers both the dev checkout — where RPATH resolves
    /// the dylib but cwd/Bundle.main don't locate the model — and the bundled
    /// app); bundle Frameworks; then, DEBUG only, the `local/frameworks`
    /// fallback under the working directory.
    var vadModelPath: String? {
        guard hasVADSymbols else { return nil }
        let vadModelFile = "firered-vad.gguf"
        #if DEBUG
            if let env = ProcessInfo.processInfo.environment["MIMIDASU_VAD_MODEL"], !env.isEmpty {
                return FileManager.default.fileExists(atPath: env) ? env : nil
            }
        #endif
        var candidates: [String?] = [
            dylibDirectory.map { directory in directory + "/\(vadModelFile)" },
            Bundle.main.privateFrameworksPath.map { frameworksPath in
                frameworksPath + "/crispasr/\(vadModelFile)"
            }
        ]
        #if DEBUG
            candidates.append(FileManager.default.currentDirectoryPath
                + "/local/frameworks/crispasr/\(vadModelFile)")
        #endif
        for path in candidates.compactMap(\.self)
            where FileManager.default.fileExists(atPath: path)
        {
            return path
        }
        return nil
    }

    func setGpuBackend(_ name: String) {
        fnSetGpuBackend(name)
    }

    func openSession(modelPath: String, backend: String) -> OpaquePointer? {
        let pathStorage = modelPath.utf8CString
        let backendStorage = backend.utf8CString
        return pathStorage.withUnsafeBufferPointer { path in
            backendStorage.withUnsafeBufferPointer { backend in
                fnOpenExplicit(path.baseAddress, backend.baseAddress, Self.sessionThreads)
            }
        }
    }

    func closeSession(_ session: OpaquePointer?) {
        fnSessionClose(session)
    }

    /// Decodes `pcm` on the session and returns the concatenated segment
    /// text (untrimmed), or nil when the C call failed.
    func transcribeText(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> String? {
        let result = pcm.withUnsafeBufferPointer { buf -> OpaquePointer? in
            languageCode.withCString { lang in
                fnTranscribeLang(session, buf.baseAddress, Int32(buf.count), lang)
            }
        }
        guard let result else { return nil }
        defer { fnResultFree(result) }
        var text = ""
        let n = fnResultNSegments(result)
        for i in 0 ..< max(0, n) {
            if let seg = fnResultSegmentText(result, i) {
                text += String(cString: seg)
            }
        }
        return text
    }

    /// Decodes `pcm` on the session and returns per-segment text with
    /// centisecond timings (untrimmed text), or nil when the C call failed
    /// or the timing symbols are unbound. Inputs shorter than the encoder
    /// floor are zero-padded first, mirroring the engine's `decode()`;
    /// returned timings are clamped to the unpadded input duration so the
    /// padding cannot stretch them.
    func transcribeSegments(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String
    ) -> [DecodedSegment]? {
        let floor = CrispASREngine.minDecodeSamples
        let originalCount = pcm.count
        guard pcm.count < floor else {
            return harvestSegments(
                session: session, pcm: pcm, languageCode: languageCode,
                originalCount: originalCount
            )
        }
        var padded = pcm.withUnsafeBufferPointer { buffer in Array(buffer) }
        padded.append(contentsOf: [Float](repeating: 0, count: floor - padded.count))
        return padded.withUnsafeBufferPointer { buffer in
            harvestSegments(
                session: session, pcm: Span(_unsafeElements: buffer),
                languageCode: languageCode, originalCount: originalCount
            )
        }
    }

    /// One `transcribe_lang` pass harvested into segments. The timing
    /// bindings are checked before the C call runs, so a runtime without
    /// them fails without spending a decode; the result is freed on every
    /// exit and each segment's text is copied out before that free. Each
    /// segment's times are clamped to the centisecond duration of the
    /// `originalCount` unpadded input samples; negative times stay as
    /// reported so callers still reject invalid timing.
    private func harvestSegments(
        session: OpaquePointer?, pcm: borrowing Span<Float>, languageCode: String,
        originalCount: Int
    ) -> [DecodedSegment]? {
        guard let fnResultSegmentT0, let fnResultSegmentT1 else { return nil }
        let result = pcm.withUnsafeBufferPointer { buf -> OpaquePointer? in
            languageCode.withCString { lang in
                fnTranscribeLang(session, buf.baseAddress, Int32(buf.count), lang)
            }
        }
        guard let result else { return nil }
        defer { fnResultFree(result) }
        let n = fnResultNSegments(result)
        var segments: [DecodedSegment] = []
        segments.reserveCapacity(max(0, Int(n)))
        let maxCS = CrispASREngine.maxSegmentTimingCS(sampleCount: originalCount)
        for i in 0 ..< max(0, n) {
            let text = fnResultSegmentText(result, i).map { segment in String(cString: segment) } ?? ""
            segments.append(DecodedSegment(
                text: text,
                t0cs: min(Int32(clamping: fnResultSegmentT0(result, i)), maxCS),
                t1cs: min(Int32(clamping: fnResultSegmentT1(result, i)), maxCS)
            ))
        }
        return segments
    }

    /// Runs `crispasr_vad_slices` over `pcm`; returns the slice count and the
    /// malloc'd span pairs (free with `vadFree`), or nil when the VAD
    /// symbols are unbound; a C failure returns a negative count.
    func vadSlices(
        modelPath: String,
        pcm: borrowing Span<Float>,
        parameters: CrispASRVADParameters
    ) -> (count: Int32, spans: UnsafeMutablePointer<Float>?)? {
        guard let fnVadSlices else { return nil }
        var spansPtr: UnsafeMutablePointer<Float>?
        let count = pcm.withUnsafeBufferPointer { buf -> Int32 in
            modelPath.withCString { path in
                fnVadSlices(
                    path, buf.baseAddress, Int32(buf.count), Int32(parameters.sampleRate),
                    parameters.threshold, Int32(parameters.minSpeechMS),
                    Int32(parameters.minSilenceMS), Int32(parameters.padMS), 0, 0, &spansPtr
                )
            }
        }
        return (count, spansPtr)
    }

    func vadFree(_ spans: UnsafeMutablePointer<Float>?) {
        fnVadFree?(spans)
    }

    /// Frees process-cached Silero, MarbleNet, and EncDec models; FireRedVAD
    /// stays resident until the process exits. Quit-time only — a session
    /// teardown must not evict the cache the next session reuses. No-op on
    /// runtimes without the symbol.
    func shutdown() {
        fnShutdown?()
    }

    func detectBackend(modelPath: String) -> String? {
        let pathStorage = modelPath.utf8CString
        var name = [CChar](repeating: 0, count: Self.detectBackendBufferCap)
        let rc = pathStorage.withUnsafeBufferPointer { path in
            fnDetectBackend(path.baseAddress, &name, Int32(name.count))
        }
        guard rc > 0 else { return nil }
        let end = name.firstIndex(of: 0) ?? name.count
        return String(bytes: name[..<end].map(UInt8.init(bitPattern:)), encoding: .utf8)
    }

    // MARK: - Library binding

    private static let dylibCandidates: [String?] = DylibLoader.candidates(
        named: "libcrispasr.dylib",
        debugEnvKey: "MIMIDASU_ASR_DYLIB",
        debugFallbackSubdirectory: "crispasr"
    )

    /// Every symbol `bind` requires, in bind order. The first entry absent
    /// from a bound set is the one `bind` names in its refusal.
    static let requiredSymbolNames: [String] = [
        "crispasr_set_gpu_backend",
        "crispasr_session_open_explicit",
        "crispasr_session_close",
        "crispasr_session_transcribe_lang",
        "crispasr_session_result_n_segments",
        "crispasr_session_result_segment_text",
        "crispasr_session_result_free",
        "crispasr_detect_backend_from_gguf"
    ]

    /// The first required symbol (in bind order) missing from
    /// `boundNames`, or nil when every required symbol bound. Pure over
    /// the name table so the ordering is unit-testable without a dylib.
    static func firstMissingRequiredSymbol(boundNames: Set<String>) -> String? {
        requiredSymbolNames.first { name in !boundNames.contains(name) }
    }

    private static func openLibrary() throws -> UnsafeMutableRawPointer {
        let result = DylibLoader.open(candidates: dylibCandidates)
        guard let handle = result.handle else {
            throw ASREngineError.runtimeNotFound(result.lastError ?? "no candidate paths")
        }
        return handle
    }

    private func bind(from handle: UnsafeMutableRawPointer) throws {
        func fn<T>(_ name: String, _ type: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: type)
        }
        fnSetGpuBackend = fn("crispasr_set_gpu_backend", FnSetGpuBackend.self)
        fnOpenExplicit = fn("crispasr_session_open_explicit", FnOpenExplicit.self)
        fnSessionClose = fn("crispasr_session_close", FnSessionClose.self)
        fnTranscribeLang = fn("crispasr_session_transcribe_lang", FnTranscribeLang.self)
        fnResultNSegments = fn("crispasr_session_result_n_segments", FnResultNSegments.self)
        fnResultSegmentText = fn("crispasr_session_result_segment_text", FnResultSegmentText.self)
        fnResultFree = fn("crispasr_session_result_free", FnResultFree.self)
        // Optional: a runtime without segment timings cannot harvest
        // per-segment results; `transcribeSegments` then fails cleanly
        // instead of launching without them.
        fnResultSegmentT0 = fn("crispasr_session_result_segment_t0", FnResultSegmentTime.self)
        fnResultSegmentT1 = fn("crispasr_session_result_segment_t1", FnResultSegmentTime.self)
        // Optional: a runtime older than the VAD dispatcher degrades to
        // cap-only finalization instead of failing to launch.
        fnVadSlices = fn("crispasr_vad_slices", FnVadSlices.self)
        fnVadFree = fn("crispasr_vad_free", FnVadFree.self)
        // Required: backend detection decides the session backend, and a
        // runtime without it is refused below rather than guessed at.
        fnDetectBackend = fn("crispasr_detect_backend_from_gguf", FnDetectBackend.self)
        // Optional: quit-time release of process-cached models. Prefer the
        // C ABI name; fall back to the C++-mangled `crispasr_vad_free_cache()`
        // the pinned runtime exports (Itanium mangling of `void()`).
        fnShutdown = fn("crispasr_shutdown", FnShutdown.self)
            ?? fn("_Z23crispasr_vad_free_cachev", FnShutdown.self)

        // A missing required symbol throws (naming the first one missing,
        // in bind order) rather than trapping: a stale dylib must surface
        // as `.runtimeNotFound` so the factory can fall back or fail Start
        // with the real reason. The timing, VAD, and shutdown symbols stay
        // optional — see their bindings above.
        let symbolPresence: [String: Bool] = [
            "crispasr_set_gpu_backend": fnSetGpuBackend != nil,
            "crispasr_session_open_explicit": fnOpenExplicit != nil,
            "crispasr_session_close": fnSessionClose != nil,
            "crispasr_session_transcribe_lang": fnTranscribeLang != nil,
            "crispasr_session_result_n_segments": fnResultNSegments != nil,
            "crispasr_session_result_segment_text": fnResultSegmentText != nil,
            "crispasr_session_result_free": fnResultFree != nil,
            "crispasr_detect_backend_from_gguf": fnDetectBackend != nil
        ]
        let boundNames = Set(
            Self.requiredSymbolNames.filter { name in symbolPresence[name] == true }
        )
        if let missing = Self.firstMissingRequiredSymbol(boundNames: boundNames) {
            throw ASREngineError.runtimeNotFound("missing required symbol \(missing)")
        }

        // The function pointer lives inside the dylib, so dladdr recovers
        // its on-disk path regardless of which candidate loaded it.
        var info = Dl_info()
        let addr = UnsafeRawPointer(unsafeBitCast(fnSetGpuBackend, to: UnsafeRawPointer.self))
        if dladdr(addr, &info) != 0, let cPath = info.dli_fname {
            dylibDirectory = URL(fileURLWithPath: String(cString: cPath))
                .deletingLastPathComponent().path
        }
    }
}
