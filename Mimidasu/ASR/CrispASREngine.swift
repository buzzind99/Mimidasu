import Foundation
import OSLog
import Synchronization

private let asrLog = Logger(subsystem: "mimidasu.app", category: "asr")

/// DEBUG-only diagnostic line for the ASR engine.
private func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        let message = message()
        asrLog.debug("\(message, privacy: .public)")
    #endif
}

/// Swift wrapper over `libcrispasr.dylib` (stable C session ABI, bound at
/// runtime with dlopen/dlsym so the app builds and launches before the native
/// runtime is installed).
///
/// Runs the CrispASR backend detected from the GGUF's architecture header
/// (`crispasr_detect_backend_from_gguf` — `sensevoice` for Lite, `parakeet`
/// for Balanced's Haas GGUF, `funasr` for Full; none has cache-aware
/// streaming) — the sliding window lives here instead of in the C library:
///
///   - `push` appends 160 ms chunks to a rolling utterance buffer (bounded by
///     a forced-final cap) plus a 10 s window used for partial decodes.
///   - FireRedVAD (via `crispasr_vad_slices`) runs on a dedicated VAD queue
///     every 500 ms and is the authoritative speech signal: it separates
///     speech from BGM, gates partial decodes, and finalizes an utterance
///     once it has confirmed `endpointSamples` of silence after the last
///     speech span. Speechless buffers of at least 2 s are discarded without
///     decoding.
///   - A cheap per-chunk RMS check (`utteranceHasLoudAudio`) is only a
///     backstop so truly silent audio is never decoded — including in
///     degraded mode (VAD model unavailable: cap-only finals, no partials).
///   - A `step`-spaced window decode posts `.partial` events (HUD draft text);
///     the endpoint redecodes the buffered utterance PCM (CrispASR's
///     "redecode" final mode) and posts one clean `.final`.
///
/// Threading: pushes land on the caller's audio thread but only take the
/// state mutex; actual decoding runs on a dedicated serial queue so the main
/// thread's 60 ms `poll()` loop never blocks behind a multi-second decode.
/// VAD analysis runs on its own serial queue: an AR decode takes seconds,
/// and endpointing must never wait behind one (a starved VAD freezes both
/// the partial gate and silence detection). The two job types interlock
/// only through the state mutex; the C library serializes VAD access to the
/// cached model internally.
///
/// Sendability: all mutable engine state lives in `State` behind a `Mutex`
/// (`state`), and `prepareMutex` serializes prepare/close, so the engine is
/// safe to hand across concurrency domains (e.g. `finish()` runs detached
/// from the main actor on session stop). `@unchecked` remains for
/// `onEngineError` and the injected library seam, neither of which the
/// compiler can see as thread-confined.
final class CrispASREngine: ASREngine, @unchecked Sendable {
    let isMock = false

    /// Called on an arbitrary thread when a decode fails or the VAD degrades
    /// to cap-only finalization. Decode failures are throttled to the first
    /// failure and then once every 32 consecutive ones; the VAD reports its
    /// degrade on the third consecutive failure (or immediately when the
    /// model cannot load).
    var onEngineError: ((String) -> Void)?

    /// Writes a process environment variable. Injectable so tests can observe
    /// the FunASR cache workaround without mutating the real environment.
    typealias EnvironmentSetter = @Sendable (String, String) -> Void

    private let modelPath: String
    let languageCode: String
    let lib: any CrispASRLibraryAPI
    private let setEnvironment: EnvironmentSetter

    // Window/endpointing knobs (mirrors the CLI defaults where sensible).
    static let sampleRate = Int(AudioSpec.sampleRate)
    static let stepSamples = 1 * sampleRate // decode cadence
    static let lengthSamples = 10 * sampleRate // rolling window cap
    /// How much confirmed silence after the last VAD speech span triggers a
    /// final. Must stay ≥ the VAD's `min_silence_ms` (below) — that is what
    /// makes a span end + this much analyzed audio a *confirmed* silence gap.
    static let endpointSamples = 1 * sampleRate
    /// Forced-final cap: safety net under VAD, and the only endpoint when the
    /// VAD model is unavailable (degraded mode).
    static let utteranceCapSamples = 12 * sampleRate
    /// Tail kept in the rolling window after a final, for decode context
    /// (200 ms).
    static let windowKeepTailSamples = sampleRate / 5
    static let minDecodeSamples = 2 * sampleRate // encoder conv-kernel floor
    /// Centisecond upper bound for harvested segment timings over
    /// `sampleCount` unpadded input samples. Short spans are zero-padded to
    /// `minDecodeSamples` for the encoder floor and backends report times
    /// over the padded buffer, so callers clamp times to this bound.
    static func maxSegmentTimingCS(sampleCount: Int) -> Int32 {
        Int32(clamping: Int64(sampleCount) * 100 / Int64(sampleRate))
    }

    /// Backstop only (never used for endpointing): marks a buffer as not
    /// truly silent so the cap path never decodes known-silent audio.
    static let speechRMS: Float = AudioLevels.silenceFloorRMS
    /// Total budget for `finish()` to wait out in-flight decode/VAD jobs.
    /// Bounds the whole drain, not each semaphore wait — a hung C call never
    /// clears its in-flight flag, so per-wait timeouts alone would re-arm
    /// forever. (The synchronous flush decode stays unbounded by this
    /// budget — it is a single direct C call on the session, and aborting
    /// mid-call would leave the C library using a session this side has
    /// already torn down — but it holds `prepareMutex`, so `close()` can
    /// never free the session underneath it.)
    static let drainTimeout: TimeInterval = 30
    /// Per-instance drain budget — defaults to the static budget above.
    /// Injectable so tests can exercise the bounded wait against a held job
    /// without waiting out the full 30 s.
    var drainTimeout = CrispASREngine.drainTimeout
    /// Budget for `close()` to wait out in-flight decode/VAD jobs before it
    /// leaks the session instead of freeing it. Short on purpose: when
    /// `close()` follows a `finish()` that already waited out the full
    /// `drainTimeout`, a job still in flight there is hung — this grace only
    /// covers a job that finished in between (or a close with no preceding
    /// finish) and bounds the extra wait on a known-hung one.
    static let closeDrainTimeout: TimeInterval = 5
    /// Per-instance close-drain budget — defaults to the static budget above.
    /// Injectable so tests can exercise the leak path without waiting out the
    /// full grace.
    var closeDrainTimeout = CrispASREngine.closeDrainTimeout

    // FireRedVAD (via the dispatcher-backed crispasr_vad_slices ABI; the
    // model is process-cached in the C library after the first call).
    static let vadCheckIntervalSamples = sampleRate / 2 // 500 ms
    static let vadThreshold: Float = 0.7
    static let vadMinSpeechMS = 160
    /// Kept below `endpointSamples` — see the comment there.
    static let vadMinSilenceMS = 800
    static let vadPadMS = 30
    /// Don't discard a short speechless buffer on a single VAD pass — onsets
    /// can be missed on very short windows; wait until the buffer is at
    /// least this long before trusting a zero-span verdict.
    static let vadMinDiscardSamples = 2 * sampleRate

    /// Backend name used when `crispasr_detect_backend_from_gguf` can't name
    /// one (unparsable GGUF): the model family
    /// guessed from the GGUF's file name. Every shipped GGUF names its
    /// family (`sensevoice-small-q8_0.gguf`, `haas-ja-v1.0-q8_0.gguf`,
    /// `funasr-nano-2512-q8_0.gguf`). Haas and parakeet files both open
    /// through the runtime's `parakeet` backend.
    static func fallbackBackend(modelPath: String) -> String {
        let name = URL(fileURLWithPath: modelPath).lastPathComponent.lowercased()
        if name.contains("funasr") {
            return "funasr"
        }
        if name.contains("haas") || name.contains("parakeet") {
            return "parakeet"
        }
        return "sensevoice"
    }

    /// Whether a session for this model must disable FunASR's encoder graph
    /// cache. On the runtime this was observed against, replaying an
    /// equal-length buffer returned a corrupted decode (the second one
    /// was garbage); the pinned runtime re-allocates the cached graph on
    /// every call, so re-validate before dropping the opt-out. The app's
    /// partial window is capped at 10 s, so once the cap is reached every
    /// partial has the same length — this would break Full about 11 s
    /// into continuous speech.
    ///
    /// A FunASR backend or a FunASR-named file disables it; the file-name
    /// check also catches a runtime that mislabels the model.
    static func disablesFunASRCache(backend: String, modelPath: String) -> Bool {
        if backend.lowercased() == "funasr" {
            return true
        }
        return URL(fileURLWithPath: modelPath).lastPathComponent
            .lowercased()
            .contains("funasr")
    }

    /// Applies the cache rule above before the model loads. Process-wide,
    /// but `prepare` is the app's only session opener, so one set is enough
    /// for every later FunASR session in this process.
    private func applyFunASRCacheWorkaround(backend: String, modelPath: String) {
        guard Self.disablesFunASRCache(backend: backend, modelPath: modelPath) else { return }
        setEnvironment("CRISPASR_FUNASR_ENC_CACHE", "0")
    }

    /// FunASR-family models tag non-speech audio in their decode output
    /// (`<sil>`, `/sil`, …, optionally pipe-wrapped). Stripped before the
    /// empty-text gates in `runDecode` so a silence-only decode emits no
    /// event instead of a tag literal.
    ///
    /// `nonisolated(unsafe)`: the SDK does not mark `Regex` `Sendable`, but it
    /// is a value type with `let` internals, safe to share across threads.
    nonisolated(unsafe) static let nonSpeechTag =
        #/(?:<\|?|</|/)(?:sil|noise|music|bar|unk|laugh|breath)\|?>?/#.ignoresCase()

    /// Whitespace runs collapsed to one space by `sanitizeDecodeText`.
    /// Hoisted like `nonSpeechTag`: `Regex` is a value type with `let`
    /// internals, safe to share across threads.
    nonisolated(unsafe) static let whitespaceRun = #/\s+/#

    /// Removes non-speech tags from a decode result, collapses whitespace,
    /// and joins the ASR's space-separated CJK tokens; "" when nothing spoken
    /// remains.
    static func sanitizeDecodeText(_ raw: String) -> String {
        droppingInterCJKWhitespace(
            raw
                .replacing(nonSpeechTag, with: " ")
                .replacing(whitespaceRun, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Kana, kanji, and CJK punctuation — surfaces that never take an
    /// inter-word space in Japanese.
    static func isCJKSurface(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3001 ... 0x303F, // 、。「々〆…
             0x3041 ... 0x309F, // hiragana
             0x30A1 ... 0x30FF, // katakana incl. ー
             0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF: // kanji
            true
        default:
            false
        }
    }

    /// Removes whitespace runs whose neighbors on both sides are CJK
    /// surfaces. The models emit space-separated CJK tokens, and the gaps
    /// fragment words at dictionary stem boundaries (思 って) so the reading
    /// annotator loses whole fragments; spaces touching Latin or digits stay
    /// ("600 回" keeps its gap — numeral fusion already tolerates it).
    static func droppingInterCJKWhitespace(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar.properties.isWhitespace, i > 0, isCJKSurface(scalars[i - 1]) {
                var j = i
                while j < scalars.count, scalars[j].properties.isWhitespace {
                    j += 1
                }
                if j < scalars.count, isCJKSurface(scalars[j]) {
                    i = j
                    continue
                }
            }
            result.append(scalar)
            i += 1
        }
        return String(result)
    }

    /// `library` is injectable so tests can drive the full state machine over
    /// a scripted fake without dlopen; nil (the default) binds the real dylib.
    /// `setEnvironment` is likewise injectable; its default writes the real
    /// process environment for the FunASR cache workaround.
    init(
        modelPath: URL,
        languageCode: String = TargetLanguage.japaneseCode,
        library: (any CrispASRLibraryAPI)? = nil,
        setEnvironment: @escaping EnvironmentSetter = { name, value in
            _ = setenv(name, value, 1)
        }
    ) throws {
        self.modelPath = modelPath.path
        self.languageCode = languageCode
        self.setEnvironment = setEnvironment
        lib = try library ?? CrispASRLibrary.open()
        let vadModelPath = lib.vadModelPath
        vadUnavailableReason = if vadModelPath == nil {
            "VAD unavailable (missing firered-vad.gguf or libcrispasr VAD symbols) — " +
                "finalization falls back to the \(Self.utteranceCapSamples / Self.sampleRate)s cap"
        } else {
            nil
        }
        state = Mutex(State(vadModelPath: vadModelPath))
    }

    // MARK: - State

    /// All mutable engine state, guarded by `state`: jobs mutate it on the
    /// decode/VAD queues, pushes on the audio thread, `finish`/`close` on
    /// their callers. Every access runs inside a `state.withLock` scope;
    /// helpers that need the locked state take it as an explicit `inout`
    /// parameter and must only be called from such a scope.
    ///
    /// `@unchecked` only for the C session handle: `OpaquePointer` is an
    /// opaque token the compiler can't see as safe to copy across threads —
    /// the mutex is what serializes every mutation.
    struct State: @unchecked Sendable {
        var session: OpaquePointer?
        var totalSamples = 0
        var window: [Float] = [] // last `lengthSamples` samples
        var utterance: [Float] = [] // PCM since the last final
        var utteranceStartSample = 0
        /// Bumped on every final/discard so stale VAD results (snapshot taken
        /// before the reset) can be ignored.
        var utteranceGeneration = 0
        var lastDecodeDispatchSample = 0
        /// `vadLastSpeechEndSample` at the time the last partial was dispatched.
        /// Partials only re-decode when the VAD has confirmed speech beyond this,
        /// so a pause doesn't chain identical window redecodes (which would both
        /// freeze the HUD draft and starve the VAD on the serial decode queue).
        var lastPartialSpeechEndSample = 0
        var processedCount = 0
        /// Streaming decodes dispatched or running (decode queue jobs and
        /// the synchronous flush decode). A counter, not a flag: each job
        /// increments at dispatch and decrements exactly once in its defer,
        /// so no completion can clear another job's marker. The flush
        /// decode increments only from zero (see `decodeFlushedSnapshot`).
        var decodeInFlight = 0
        /// VAD passes dispatched or running, counted like `decodeInFlight`.
        var vadInFlight = 0
        /// Span decodes currently inside a C call (`decodeSpan`). At most
        /// one runs at a time, and never alongside a streaming decode or a
        /// flush decode: `decodeSpan` waits for the streaming jobs to idle
        /// and throws when a span is already in flight, while
        /// `maybeScheduleWork` refuses to dispatch streaming work behind a
        /// running span (or a registered span waiter, see `spanWaiters`).
        /// Two concurrent transcribes on one session are undefined in the
        /// runtime, so the overlap is fenced here rather than left to
        /// callers. Counted into `awaitIdleJobs` so `close()` can never
        /// free the session under a running span decode.
        var spanInFlight = 0
        /// Span decodes registered in `enterSpanDecode`'s wait loop.
        /// While any are registered, `maybeScheduleWork` dispatches no new
        /// streaming work, so a waiting span cannot be starved by a
        /// continuous push stream; the waiter's exit re-runs scheduling.
        var spanWaiters = 0
        var finishing = false
        /// Latched at `close()` entry, in the same lock scope as `finishing`.
        /// Never reset anywhere — a closed engine never reopens a session.
        var closed = false
        var inbox: [ASREvent] = []
        var consecutiveDecodeFailures = 0

        /// VAD state.
        var vadModelPath: String?
        /// Flipped off at runtime on VAD failure → degraded mode for the session.
        var vadEnabled = true
        var consecutiveVADFailures = 0
        var lastVADDispatchSample = 0
        /// True once the VAD has found a speech span in the current utterance.
        var utteranceHasSpeech = false
        /// RMS backstop: any chunk since the last final/discard was not silent.
        var utteranceHasLoudAudio = false
        /// Absolute end sample of the last loud chunk since the last
        /// final/discard (0 = none). Lets the speech predicate separate a
        /// loud tail the VAD has not analyzed yet from loud audio it has
        /// already judged speechless.
        var lastLoudSample = 0
        /// Absolute sample of the end of the last VAD speech span (nil = none yet).
        var vadLastSpeechEndSample: Int?
        /// Absolute sample through which VAD results are valid for the current
        /// utterance (0 = nothing analyzed). Endpointing only trusts a span end
        /// once analysis has progressed past it.
        var vadAnalyzedThroughSample = 0
        /// Absolute sample of the start of the first speech span in the utterance.
        var vadFirstSpeechStartSample: Int?
        /// Set once in `prepare` when the VAD can't be used; reported once.
        var vadUnavailableReported = false

        /// True when the VAD is actually in the loop (symbols bound, model
        /// present, not runtime-disabled). Everything else is degraded mode.
        var vadActive: Bool {
            vadEnabled && vadModelPath != nil
        }

        /// Start sample of the open utterance's speech span: the first VAD
        /// speech start when known, else the utterance start.
        var utteranceSpanStart: Int {
            vadFirstSpeechStartSample ?? utteranceStartSample
        }

        /// Zeroes every per-stream field for a fresh stream, preserving the
        /// open C session, the VAD model path, the unavailable-VAD report
        /// latch, and the closed latch. The utterance generation advances
        /// (rather than restarting) so a job snapshot from a previous stream
        /// can never match this one. Any decode, VAD pass, or span decode
        /// still in flight at this point is a programming error: the
        /// counters are deliberately not cleared here, because dropping
        /// them would blind `awaitIdleJobs` to C calls still running on the
        /// session — each job owns its decrement. `openStream` (the only
        /// caller) refuses while any counter is non-zero, so this
        /// precondition is the internal invariant behind that guard.
        mutating func resetForStream() {
            if spanInFlight != 0 || decodeInFlight != 0 || vadInFlight != 0 {
                preconditionFailure("resetForStream while ASR work is in flight")
            }
            totalSamples = 0
            window = []
            utterance = []
            utteranceStartSample = 0
            utteranceGeneration += 1
            lastDecodeDispatchSample = 0
            lastPartialSpeechEndSample = 0
            processedCount = 0
            finishing = false
            inbox = []
            lastVADDispatchSample = 0
            utteranceHasSpeech = false
            utteranceHasLoudAudio = false
            lastLoudSample = 0
            vadLastSpeechEndSample = nil
            vadAnalyzedThroughSample = 0
            vadFirstSpeechStartSample = nil
            consecutiveDecodeFailures = 0
            consecutiveVADFailures = 0
            vadEnabled = true
        }
    }

    /// All shared mutable state; `withLock` scopes are the only access.
    let state: Mutex<State>
    /// Serializes `prepare` (and `close`) so a background warm-up and a
    /// session start can never both open a C session (the second opener
    /// would leak the first). Held across the multi-second session open.
    let prepareMutex = Mutex<Void>(())
    let decodeQueue = DispatchQueue(label: "mimidasu.asr.decode", qos: .userInitiated)
    let vadQueue = DispatchQueue(label: "mimidasu.asr.vad", qos: .userInitiated)
    /// Signaled after every decode, VAD, or span completion so `finish` and
    /// `close` can wait out in-flight work. Never waited on by the job paths
    /// themselves.
    let jobFinished = DispatchSemaphore(value: 0)
    /// Signaled alongside `jobFinished` when streaming work (a decode, VAD
    /// pass, or flush decode) or a span decode completes. Only the span-entry
    /// path (`enterSpanDecode` / `awaitStreamingIdleSlice`) waits on this
    /// semaphore; `finish`/`close` drains (`awaitIdleJobs`) wait on
    /// `jobFinished`, so a waiting span never consumes a drain's wake-up.
    let streamingFinished = DispatchSemaphore(value: 0)

    /// Set in init when the VAD can't be used; reported once in `prepare`.
    private let vadUnavailableReason: String?

    var processedSamples: Int {
        state.withLock { current in current.processedCount }
    }

    var pushedSamples: Int {
        state.withLock { current in current.totalSamples }
    }

    // MARK: - ASREngine

    func prepare() throws(ASREngineError) {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw ASREngineError.modelNotFound(modelPath)
        }
        // `Mutex.withLock` rethrows untyped, so the typed failure comes out
        // of the scope as a value and is thrown at its edge.
        let failure: ASREngineError? = prepareMutex.withLock { _ in
            // Warm restart: the C session from a previous run is still open —
            // reuse it and skip the multi-second GGUF load + Metal compile.
            // Read both flags in one snapshot: warm reuse of a still-open
            // session stays legal, but a closed engine whose session was
            // released (or leaked) must never open a new one.
            let (alreadyOpen, closed) = state.withLock { current -> (Bool, Bool) in
                (current.session != nil, current.closed)
            }
            if alreadyOpen {
                debugLog("[asr] prepare: reusing warm session (model already loaded)")
                return nil
            }
            if closed {
                return ASREngineError.engineClosed
            }
            // TLS-backed GPU preference: must be set on the same thread that
            // opens the session (prepare runs once, before any decode starts).
            let backend = lib.detectBackend(modelPath: modelPath) ?? Self.fallbackBackend(modelPath: modelPath)
            debugLog("[asr] prepare: opening C session (\(backend)/metal)")
            applyFunASRCacheWorkaround(backend: backend, modelPath: modelPath)
            lib.setGpuBackend("metal")
            guard let handle = lib.openSession(modelPath: modelPath, backend: backend) else {
                return ASREngineError.createFailed(
                    "crispasr_session_open_explicit failed (backend \(backend))"
                )
            }
            // Publish the handle under the state mutex: `close()` nils it
            // there, and finish/runDecode snapshot it there.
            state.withLock { current in current.session = handle }
            return nil
        }
        if let failure {
            throw failure
        }
        if let reason = vadUnavailableReason {
            let shouldReport = state.withLock { current -> Bool in
                guard !current.vadUnavailableReported else { return false }
                current.vadUnavailableReported = true
                return true
            }
            if shouldReport {
                debugLog("[asr] \(reason)")
                onEngineError?(reason)
            }
        }
    }

    func openStream() throws(ASREngineError) {
        // A closed engine never reopens: `close()` released (or leaked) the
        // session for good, and `resetForStream` preserves the closed latch.
        // Any in-flight decode, VAD pass, or span decode still owns the
        // session: resetting the stream underneath it would strand its
        // completion accounting (and, in a span waiter's wait window,
        // zero flags under live jobs), so refuse the open instead. This
        // covers the waiter window too: a registered waiter is only
        // waiting while a counter below is non-zero. `resetForStream`
        // keeps its precondition as the internal invariant behind this
        // guard.
        let failure: ASREngineError? = state.withLock { current -> ASREngineError? in
            if current.closed {
                return .engineClosed
            }
            guard current.spanInFlight == 0, current.decodeInFlight == 0,
                  current.vadInFlight == 0
            else {
                return .createFailed("cannot open a stream while ASR work is in flight")
            }
            current.resetForStream()
            return nil
        }
        if let failure {
            throw failure
        }
    }

    func push(_ samples: [Float]) {
        state.withLock { current in
            guard current.session != nil, !current.finishing else { return }
            current.window.append(contentsOf: samples)
            if current.window.count > Self.lengthSamples {
                current.window.removeFirst(current.window.count - Self.lengthSamples)
            }
            current.totalSamples += samples.count

            // Every chunk feeds the utterance (bounded by the forced-final cap);
            // speech vs. silence is the VAD's call, not an energy threshold's.
            if current.utterance.isEmpty {
                current.utteranceStartSample = current.totalSamples - samples.count
            }
            current.utterance.append(contentsOf: samples)

            // RMS backstop: track whether this buffer is not truly silent.
            if AudioLevels.rms(of: samples) > Self.speechRMS {
                current.utteranceHasLoudAudio = true
                current.lastLoudSample = current.totalSamples
            }

            maybeScheduleWork(&current)
        }
    }
}
