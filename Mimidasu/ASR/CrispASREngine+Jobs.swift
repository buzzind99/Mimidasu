import Foundation
import OSLog

private let asrLog = Logger(subsystem: "mimidasu.app", category: "asr")

/// DEBUG-only diagnostic line for the ASR engine jobs.
private func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        let message = message()
        asrLog.debug("\(message, privacy: .public)")
    #endif
}

// MARK: - Scheduling & jobs (decoding and VAD)

//
// Scheduling decisions and the job bodies live apart from the core lifecycle;
// they interlock with it only through the state mutex and the in-flight flags.

/// One span-entry attempt's verdict (see `CrispASREngine.tryEnterSpanDecode`).
private enum SpanDecodeEntry {
    case open(OpaquePointer)
    case closed
    case noSession
    case spanBusy
    case streamingBusy
}

extension CrispASREngine {
    /// Caller holds `state` (`withLock` scope). Dispatches any due VAD pass
    /// (on its own queue) plus at most one decode job: an endpoint (final)
    /// decode first, else a step-spaced window (partial) decode. VAD and
    /// decode jobs run concurrently — the VAD is what feeds the endpoint and
    /// partial gates, so it must keep flowing while a multi-second decode
    /// occupies the decode queue.
    func maybeScheduleWork(_ state: inout State) {
        // A running span decode owns the session alone (see `decodeSpan`),
        // and a registered span waiter owns the next free window: never
        // dispatch streaming work behind either. Their exits re-run this
        // scheduling pass after clearing their markers.
        guard state.session != nil, !state.finishing, state.spanInFlight == 0,
              state.spanWaiters == 0
        else { return }
        maybeScheduleVAD(&state)
        if maybeScheduleFinal(&state) {
            return
        }
        maybeSchedulePartial(&state)
    }

    /// Caller holds `state`. Returns true if an endpoint (final) decode or a
    /// discard was dispatched.
    @discardableResult
    private func maybeScheduleFinal(_ state: inout State) -> Bool {
        guard state.session != nil, !state.finishing, state.decodeInFlight == 0,
              !state.utterance.isEmpty
        else { return false }

        // Silence endpoint: the VAD confirmed a ≥`vadMinSilenceMS` gap by
        // ending the last speech span, and has analyzed at least
        // `endpointSamples` of audio past it (so a lagging VAD pass can't
        // finalize mid-speech). The endpoint redecodes the whole utterance
        // span for a clean final.
        if let speechEnd = state.vadLastSpeechEndSample,
           state.vadAnalyzedThroughSample - speechEnd >= Self.endpointSamples
        {
            debugLog(String(
                format: "[asr] endpoint: %.2fs of confirmed silence after speech",
                Double(state.vadAnalyzedThroughSample - speechEnd) / AudioSpec.sampleRate
            ))
            dispatchFinal(&state, end: speechEnd)
            return true
        }

        // Forced-final cap: safety net under VAD, and the only endpoint in
        // degraded mode. Never decodes a buffer `hasDecodableSpeech` rejects.
        if state.utterance.count >= Self.utteranceCapSamples {
            if Self.hasDecodableSpeech(state) {
                debugLog("[asr] endpoint: utterance cap reached")
                dispatchFinal(&state, end: state.utteranceStartSample + state.utterance.count)
            } else {
                debugLog("[asr] discard: silent utterance reached cap")
                discardUtterance(&state)
            }
            return true
        }
        return false
    }

    /// The one rule for whether the open utterance holds anything worth
    /// decoding. VAD-confirmed speech always counts; the RMS backstop counts
    /// only while the VAD has not ruled on the loud audio yet — while it is
    /// out of the loop, has analyzed nothing, or has not reached the last
    /// loud chunk. A loud tail after a speechless VAD pass is speech the VAD
    /// has simply not heard yet, so it must not be dropped.
    static func hasDecodableSpeech(_ state: State) -> Bool {
        state.utteranceHasSpeech
            || (state.utteranceHasLoudAudio
                && (!state.vadActive
                    || state.vadAnalyzedThroughSample == 0
                    || state.lastLoudSample > state.vadAnalyzedThroughSample))
    }

    /// Caller holds `state`. Re-runs the VAD over the utterance after
    /// `vadCheckIntervalSamples` of new audio. Returns true if dispatched.
    @discardableResult
    private func maybeScheduleVAD(_ state: inout State) -> Bool {
        guard state.vadActive, state.vadInFlight == 0, !state.utterance.isEmpty,
              state.totalSamples - state.lastVADDispatchSample >= Self.vadCheckIntervalSamples
        else { return false }
        state.lastVADDispatchSample = state.totalSamples
        let pcm = state.utterance
        let start = state.utteranceStartSample
        let generation = state.utteranceGeneration
        state.vadInFlight += 1
        vadQueue.async { [weak self] in
            self?.runVADJob(pcm: pcm, utteranceStart: start, generation: generation)
        }
        return true
    }

    /// Caller holds `state`. Dispatches the step-spaced partial decode, gated
    /// on VAD-confirmed speech (BGM-only stretches must not put hallucinated
    /// drafts on the HUD) and on the VAD having found new speech since the
    /// last partial — a pause must not re-decode an unchanged window (which
    /// would just freeze the HUD draft on identical text).
    private func maybeSchedulePartial(_ state: inout State) {
        guard state.session != nil, !state.finishing, state.decodeInFlight == 0,
              !state.utterance.isEmpty, state.utteranceHasSpeech,
              (state.vadLastSpeechEndSample ?? 0) > state.lastPartialSpeechEndSample,
              state.totalSamples - state.lastDecodeDispatchSample >= Self.stepSamples
        else { return }
        let pcm = state.window
        let end = state.totalSamples
        state.lastPartialSpeechEndSample = state.vadLastSpeechEndSample ?? 0
        state.decodeInFlight += 1
        decodeQueue.async { [weak self] in
            self?.runDecode(pcm: pcm, start: max(0, end - pcm.count), end: end, isFinal: false)
        }
        state.lastDecodeDispatchSample = state.totalSamples
    }

    /// Caller holds `state`.
    private func dispatchFinal(_ state: inout State, end: Int) {
        let pcm = state.utterance
        let start = state.utteranceSpanStart
        debugLog(String(
            format: "[asr] final dispatch: %.2fs utterance [%.2fs..%.2fs]",
            Double(pcm.count) / AudioSpec.sampleRate,
            Double(start) / AudioSpec.sampleRate,
            Double(end) / AudioSpec.sampleRate
        ))
        state.decodeInFlight += 1
        decodeQueue.async { [weak self] in
            self?.runDecode(pcm: pcm, start: start, end: end, isFinal: true)
        }
    }

    /// One `crispasr_vad_slices` pass over `pcm` with the engine's tuning
    /// knobs. Lock-free (the C library serializes access to the cached
    /// model internally); nil when the dispatcher ABI is unavailable.
    private func runVADPass(
        pcm: [Float], modelPath: String
    ) -> (count: Int32, spans: UnsafeMutablePointer<Float>?)? {
        pcm.withUnsafeBufferPointer { buf in
            lib.vadSlices(
                modelPath: modelPath, pcm: Span(_unsafeElements: buf),
                parameters: CrispASRVADParameters(
                    threshold: Self.vadThreshold,
                    minSpeechMS: Self.vadMinSpeechMS, minSilenceMS: Self.vadMinSilenceMS,
                    padMS: Self.vadPadMS
                )
            )
        }
    }

    /// Runs on `vadQueue`. One job at a time (guarded by `vadInFlight` and
    /// the serial queue). Updates speech state under the state mutex; the
    /// `crispasr_vad_slices` call itself is lock-free (the C library
    /// serializes access to the cached model internally).
    private func runVADJob(pcm: [Float], utteranceStart: Int, generation: Int) {
        defer {
            state.withLock { current in
                current.vadInFlight -= 1
                // The VAD verdict may make an endpoint (or a decode step) due.
                maybeScheduleWork(&current)
            }
            // Signal *after* the flag reset (semaphore counts, so a waiter
            // that checked the flag before this point still wakes): the old
            // order let `finish` miss the signal and stall for its full
            // 30 s timeout. `jobFinished` wakes drains; `streamingFinished`
            // wakes waiting span decodes without consuming a drain's wake-up.
            jobFinished.signal()
            streamingFinished.signal()
        }
        guard let vadModelPath = state.withLock({ current in current.vadModelPath }) else {
            return
        }

        #if DEBUG
            let vadStart = ContinuousClock.now
        #endif
        guard let slices = runVADPass(pcm: pcm, modelPath: vadModelPath) else { return }
        let count = slices.count
        #if DEBUG
            debugLog("[asr] vad: \(pcm.count) samples -> \(count) spans in \(ContinuousClock.now - vadStart)")
        #endif
        // The malloc'd spans are freed on every exit from here on — the
        // failure arm included: a buffer returned with a negative code is
        // still the caller's to free. The stale-result arm, the speechless
        // arm, and the span-processing arm below return through this defer.
        defer { lib.vadFree(slices.spans) }
        guard count >= 0 else {
            handleVADFailure(code: count)
            return
        }
        // A positive count with no span buffer is a malformed result:
        // report it as a VAD failure instead of folding it into the
        // speechless arm below, which would advance the analysis cursor and
        // discard the utterance as BGM.
        if count > 0, slices.spans == nil {
            debugLog("[asr] vad: \(count) spans without data — treating as VAD failure")
            handleVADFailure(code: -1)
            return
        }

        state.withLock { current in
            // A final/discard reset the utterance while this pass was running —
            // the result no longer matches live state.
            guard generation == current.utteranceGeneration, current.vadEnabled else {
                debugLog("[asr] vad: dropped stale result (generation \(generation) vs \(current.utteranceGeneration), vadEnabled=\(current.vadEnabled))")
                return
            }
            current.vadAnalyzedThroughSample = utteranceStart + pcm.count

            if count == 0 {
                // Speechless buffer (VAD is authoritative over BGM): drop it so
                // the forced-final cap can't decode speechless audio later.
                if pcm.count >= Self.vadMinDiscardSamples {
                    debugLog(String(
                        format: "[asr] vad: speechless buffer (%.2fs) — discarded",
                        Double(pcm.count) / AudioSpec.sampleRate
                    ))
                    discardUtterance(&current)
                }
                return
            }
            guard let spansPtr = slices.spans else { return }

            // Spans are float pairs [start_s, end_s] relative to the snapshot.
            // Every pass re-analyzes the whole utterance, so the latest pass's
            // last span end supersedes earlier ones. This matters during the
            // first `vadMinSilenceMS` of a pause: the VAD still reports the
            // open segment flushed at the analyzed-buffer end (firered closes a
            // span only after `min_silence_ms` of silence), which lies *inside*
            // the silence. Keeping a max() would ratchet speechEnd forward and
            // blind the endpoint until `speechEnd + endpointSamples` — merging
            // any sentence gap shorter than that. The closed span from the
            // confirming pass must therefore replace the flushed value.
            let firstStart = utteranceStart
                + Int(spansPtr.pointee * Float(AudioSpec.sampleRate))
            let lastEnd = utteranceStart
                + Int(spansPtr[2 * (Int(count) - 1) + 1] * Float(AudioSpec.sampleRate))
            current.vadFirstSpeechStartSample = current.vadFirstSpeechStartSample ?? firstStart
            current.vadLastSpeechEndSample = lastEnd
            current.utteranceHasSpeech = true
        }
    }

    /// Caller holds `state`. Resets everything endpointing tracks for the
    /// current utterance; callers keep the utterance/window-specific bits.
    func resetEndpointState(_ state: inout State) {
        state.utteranceGeneration += 1
        state.utteranceHasSpeech = false
        state.lastPartialSpeechEndSample = 0
        state.vadLastSpeechEndSample = nil
        state.vadAnalyzedThroughSample = 0
        state.vadFirstSpeechStartSample = nil
    }

    /// Caller holds `state`. Drops the current utterance (speechless audio)
    /// and shrinks the window so stale audio can't leak into later decodes.
    func discardUtterance(_ state: inout State) {
        state.utterance = []
        state.utteranceStartSample = 0
        resetEndpointState(&state)
        state.utteranceHasLoudAudio = false
        state.lastLoudSample = 0
        trimWindow(&state, throughSample: state.totalSamples)
    }

    /// One locked evaluation of `handleVADFailure`'s degrade policy.
    private struct VADFailureDecision {
        let shouldDisable: Bool
        let alreadyDisabled: Bool
        let consecutiveFailures: Int
    }

    private func handleVADFailure(code: Int32) {
        let decision = state.withLock { current -> VADFailureDecision in
            current.consecutiveVADFailures += 1
            // -3 (model could not be loaded) is persistent — degrade
            // immediately; transient errors get a few retries first.
            let shouldDisable = code == -3 || current.consecutiveVADFailures >= 3
            let alreadyDisabled = !current.vadEnabled
            if shouldDisable {
                current.vadEnabled = false
            }
            return VADFailureDecision(
                shouldDisable: shouldDisable,
                alreadyDisabled: alreadyDisabled,
                consecutiveFailures: current.consecutiveVADFailures
            )
        }

        if decision.shouldDisable, !decision.alreadyDisabled {
            reportEngineError(
                "VAD failed (\(code)) — falling back to cap-only finalization",
                notify: true
            )
        } else if Self.shouldReportFailure(decision.consecutiveFailures) {
            reportEngineError("VAD pass failed (×\(decision.consecutiveFailures))", notify: false)
        }
    }

    /// One `transcribeText` pass over `pcm`, zero-padded first when shorter
    /// than the encoder's conv-kernel floor (`minDecodeSamples` — backends
    /// with convolutional encoders reject audio shorter than the first
    /// kernel, ~2 s at 16 kHz). Nil on library failure.
    func decode(pcm: [Float], session: OpaquePointer?) -> String? {
        var pcm = pcm
        if pcm.count < Self.minDecodeSamples {
            pcm.append(contentsOf: [Float](repeating: 0, count: Self.minDecodeSamples - pcm.count))
        }
        return pcm.withUnsafeBufferPointer { buf in
            lib.transcribeText(
                session: session, pcm: Span(_unsafeElements: buf),
                languageCode: languageCode
            )
        }
    }

    /// One `transcribeSegments` pass over `pcm`, zero-padded first when
    /// shorter than the encoder floor (as `decode` does). Nil on library
    /// failure. Timings come back over the padded buffer; `decodeSpan`
    /// clamps them to the unpadded span's duration.
    private func decodeSegments(
        pcm: [Float], session: OpaquePointer?, languageCode: String
    ) -> [DecodedSegment]? {
        var pcm = pcm
        if pcm.count < Self.minDecodeSamples {
            pcm.append(contentsOf: [Float](repeating: 0, count: Self.minDecodeSamples - pcm.count))
        }
        return pcm.withUnsafeBufferPointer { buf in
            lib.transcribeSegments(
                session: session, pcm: Span(_unsafeElements: buf),
                languageCode: languageCode
            )
        }
    }

    /// Decodes one span of PCM on the open session and returns its segments
    /// with centisecond timings, text sanitized exactly like a streaming
    /// decode (segments that sanitize to empty are kept; the caller decides
    /// what counts as speech). Value-returning only: the streaming inbox
    /// and utterance state are untouched, and no work is scheduled from
    /// here. Each segment's timings are clamped to the unpadded input
    /// duration, so zero-padding a short span to the encoder floor cannot
    /// stretch its reported times past the audio actually submitted; a
    /// negative `t0cs` stays negative so the caller still drops invalid
    /// timing.
    ///
    /// Entry is atomic under one state-lock scope — closed check, session
    /// snapshot, and the `spanInFlight` increment cannot interleave with
    /// `close()`'s latch (the same lock), so the session can never be freed
    /// under this call: `close()` drains the counter before freeing.
    ///
    /// Exclusivity is enforced here, not left to callers: two concurrent
    /// transcribes on one session are undefined in the runtime, so a span
    /// decode registers as a waiter, waits (bounded by `drainTimeout`,
    /// like `awaitIdleJobs`) until no streaming decode or VAD job is in
    /// flight, and throws `.createFailed` when another span decode is
    /// already running. While a waiter is registered or a span is running,
    /// `maybeScheduleWork` dispatches no new streaming work, so the span
    /// cannot be starved by a continuous push stream and never overlaps
    /// one. The segment-timings check runs before entry, so a runtime
    /// without them throws immediately without spending a wait.
    /// `finishing` is deliberately not required —
    /// production callers latch it at checkout, but the wait above keeps
    /// an unlatched caller safe too. Throws `.engineClosed` on a closed
    /// engine and `.createFailed` when no session is open, when the
    /// runtime lacks the segment-timing symbols, or when the C call
    /// fails, so a failed decode is never read as a zero-segment
    /// (no-speech) result.
    func decodeSpan(
        pcm: [Float], languageCode: String
    ) throws(ASREngineError) -> [DecodedSegment] {
        guard lib.hasSegmentTimings else {
            throw ASREngineError.createFailed(
                "ASR runtime lacks segment timing symbols (crispasr_session_result_segment_t0/t1)"
            )
        }
        let originalCount = pcm.count
        let sessionHandle = try enterSpanDecode()
        defer {
            state.withLock { current in
                current.spanInFlight -= 1
                // Streaming work held back by the span may be due now.
                maybeScheduleWork(&current)
            }
            // Signal after the decrement — see runVADJob. Drains wait on
            // `jobFinished`; `streamingFinished` wakes any span waiter,
            // whose next entry attempt observes whatever is now in flight.
            jobFinished.signal()
            streamingFinished.signal()
        }
        guard let segments = decodeSegments(
            pcm: pcm, session: sessionHandle, languageCode: languageCode
        ) else {
            throw ASREngineError.createFailed("crispasr transcribe failed for span decode")
        }
        let maxCS = Self.maxSegmentTimingCS(sampleCount: originalCount)
        return segments.map { segment in
            DecodedSegment(
                text: Self.sanitizeDecodeText(segment.text),
                t0cs: min(segment.t0cs, maxCS), t1cs: min(segment.t1cs, maxCS)
            )
        }
    }

    /// One locked span-entry attempt: the closed and session checks, the
    /// exclusivity checks, and (only when entering) the `spanInFlight`
    /// increment happen in a single `state` scope, so the increment cannot
    /// interleave with `close()`'s latch or a streaming dispatch.
    private func tryEnterSpanDecode() -> SpanDecodeEntry {
        state.withLock { current in
            if current.closed {
                return .closed
            }
            guard let session = current.session else { return .noSession }
            if current.spanInFlight > 0 {
                return .spanBusy
            }
            if current.decodeInFlight > 0 || current.vadInFlight > 0 {
                return .streamingBusy
            }
            current.spanInFlight += 1
            return .open(session)
        }
    }

    /// Waits one bounded slice (at most one second) for streaming work to
    /// idle, throwing once `deadline` has passed. Slicing lets the caller
    /// re-check entry each pass (as `awaitIdleJobs` does), so a close
    /// landing mid-wait is observed promptly instead of at the deadline.
    /// Waits on `streamingFinished` (only span waiters consume it), leaving
    /// `jobFinished` signals to drains.
    private func awaitStreamingIdleSlice(
        until deadline: ContinuousClock.Instant
    ) throws(ASREngineError) {
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else {
            throw ASREngineError.createFailed(
                "ASR engine did not become idle for span decode"
            )
        }
        let components = remaining.components
        let nanoseconds = components.seconds * 1_000_000_000
            + components.attoseconds / 1_000_000_000
        let sliceNanoseconds = Int(min(nanoseconds, 1_000_000_000))
        _ = streamingFinished.wait(timeout: .now() + .nanoseconds(sliceNanoseconds))
    }

    /// Resolves span entry, waiting out in-flight streaming jobs within
    /// `drainTimeout`. Registers as a span waiter first (which blocks new
    /// streaming dispatch via `maybeScheduleWork`, so the wait cannot be
    /// starved) and unregisters on every exit, re-running scheduling so
    /// work held back by the wait resumes. The idle wait uses its own
    /// `streamingFinished` semaphore, so a waiting span never consumes the
    /// `jobFinished` wake-up a drain is waiting for. On return the session
    /// handle is snapshotted and `spanInFlight` has been incremented; the
    /// caller balances it (see `decodeSpan`'s defer).
    private func enterSpanDecode() throws(ASREngineError) -> OpaquePointer {
        // Drop completion credits left by jobs that finished with no span
        // waiter (normal streaming): a counting semaphore would otherwise
        // spin through them in zero-time waits before the first real block.
        while streamingFinished.wait(timeout: .now()) == .success {
            // Stale credit consumed; keep draining until none remain.
        }
        state.withLock { current in current.spanWaiters += 1 }
        defer {
            state.withLock { current in
                current.spanWaiters -= 1
                // Work held back by the wait may be due now (on the
                // success path a running span still blocks dispatch via
                // `spanInFlight`; on throw paths this resumes streaming).
                maybeScheduleWork(&current)
            }
        }
        let deadline = ContinuousClock.now + Duration.seconds(drainTimeout)
        while true {
            switch tryEnterSpanDecode() {
            case let .open(handle):
                return handle
            case .closed:
                throw ASREngineError.engineClosed
            case .noSession:
                throw ASREngineError.createFailed("ASR session is not open")
            case .spanBusy:
                throw ASREngineError.createFailed("ASR span decode already in flight")
            case .streamingBusy:
                try awaitStreamingIdleSlice(until: deadline)
            }
        }
    }

    /// Runs VAD over `pcm` with the engine's live tuning and returns the
    /// speech spans as `[start_s, end_s]` seconds relative to `pcm` — the
    /// float pairs `runVADJob` consumes, in seconds (not centiseconds).
    /// Throws `.vadUnavailable` when the VAD model or dispatcher is
    /// unavailable or the runtime reports an error code, so callers can
    /// degrade explicitly instead of reading a failure as "no speech".
    func vadSpans(pcm: [Float]) throws(ASREngineError) -> [(startS: Double, endS: Double)] {
        guard let modelPath = state.withLock({ current in current.vadModelPath }) else {
            throw ASREngineError.vadUnavailable("VAD model is not available")
        }
        guard let result = runVADPass(pcm: pcm, modelPath: modelPath) else {
            throw ASREngineError.vadUnavailable("VAD dispatcher is unavailable")
        }
        guard result.count >= 0 else {
            if let spansPtr = result.spans {
                lib.vadFree(spansPtr)
            }
            throw ASREngineError.vadUnavailable("crispasr_vad_slices failed (\(result.count))")
        }
        defer { lib.vadFree(result.spans) }
        guard result.count > 0 else { return [] }
        guard let spansPtr = result.spans else {
            throw ASREngineError.vadUnavailable("VAD returned \(result.count) spans without data")
        }
        var spans: [(startS: Double, endS: Double)] = []
        spans.reserveCapacity(Int(result.count))
        for index in 0 ..< Int(result.count) {
            spans.append((
                startS: Double(spansPtr[2 * index]),
                endS: Double(spansPtr[2 * index + 1])
            ))
        }
        return spans
    }

    /// Logs a decode/VAD failure message; `notify` forwards it to the
    /// `onEngineError` consumer.
    private func reportEngineError(_ message: String, notify: Bool) {
        debugLog("[asr] \(message)")
        if notify {
            onEngineError?(message)
        }
    }

    /// Report the first failure, then every 32nd consecutive one.
    static func shouldReportFailure(_ n: Int) -> Bool {
        n == 1 || n % 32 == 0
    }

    /// Runs on `decodeQueue`. One decode at a time (guarded by `decodeInFlight`
    /// and the serial queue); posts results into the inbox under the state
    /// mutex.
    private func runDecode(pcm: [Float], start: Int, end: Int, isFinal: Bool) {
        #if DEBUG
            let decodeStart = ContinuousClock.now
        #endif
        defer {
            state.withLock { current in
                current.decodeInFlight -= 1
                // A decode finishing may mean the next step (or a due VAD pass)
                // is already pending.
                maybeScheduleWork(&current)
            }
            // Signal after the flag reset — see runVADJob. Both completion
            // semaphores: drains wait on `jobFinished`, span waiters on
            // `streamingFinished`.
            jobFinished.signal()
            streamingFinished.signal()
        }
        // Snapshot the session under the state mutex at job start: `close()`
        // nils it there, and the decode must not race that read.
        let sessionHandle = state.withLock { current in current.session }
        guard let sessionHandle else { return }

        guard let raw = decode(pcm: pcm, session: sessionHandle) else {
            reportDecodeFailure()
            if isFinal {
                // A failed final must still close out the utterance: leaving
                // it open keeps the endpoint/cap conditions true and
                // re-decodes the same buffer forever (same rationale as the
                // empty-text final below). Partials are step-gated and
                // simply retry on the next step.
                state.withLock { current in
                    finalizeUtterance(&current, end: end)
                }
            }
            return
        }
        #if DEBUG
            debugLog("[asr] \(isFinal ? "final" : "partial") decode: \(pcm.count) samples in \(ContinuousClock.now - decodeStart)")
        #endif
        let text = Self.sanitizeDecodeText(raw)
        #if DEBUG
            if text.isEmpty {
                debugLog("[asr] \(isFinal ? "final" : "partial") decode returned no text (\(pcm.count) samples)")
            }
        #endif

        state.withLock { current in
            current.processedCount = max(current.processedCount, end)
            if isFinal {
                if !text.isEmpty {
                    current.inbox.append(.final(text: text, startSample: start, endSample: end))
                }
                // Close out the utterance even when the decode produced nothing:
                // leaving it open would keep the endpoint/cap conditions true and
                // re-decode the same buffer forever (finals wedge, partials die).
                finalizeUtterance(&current, end: end)
            } else if !text.isEmpty {
                current.inbox.append(.partial(text: text))
            }
        }
    }

    /// Caller holds `state`. Closes out the utterance through `end` (the span
    /// a final decode covered): drops the finalized span, re-seeding any
    /// speech that resumed while the decode was in flight as the start of
    /// the next utterance, and resets all endpoint state.
    /// (Internal, not private: the pause flush in `+Teardown.swift` closes
    /// the utterance out through the same rule.)
    func finalizeUtterance(_ state: inout State, end: Int) {
        let finalized = end - state.utteranceStartSample
        if finalized >= 0, finalized < state.utterance.count {
            state.utterance.removeFirst(finalized)
            state.utteranceStartSample = end
            if !state.utterance.isEmpty {
                state.utteranceHasLoudAudio = true
            }
            // The remainder re-seeds as a new utterance, so its loud position
            // can never sit before its start (the first sample kept).
            state.lastLoudSample = max(state.lastLoudSample, end)
        } else {
            state.utterance = []
            state.utteranceStartSample = 0
            state.utteranceHasLoudAudio = false
            state.lastLoudSample = 0
        }
        resetEndpointState(&state)
        trimWindow(&state, throughSample: end)
    }

    /// Caller holds `state`. Drops the finalized span from the rolling window
    /// (plus a short tail for decode context) so the next step-spaced partial
    /// decodes only post-final audio instead of re-transcribing the sentence
    /// that was just finalized.
    private func trimWindow(_ state: inout State, throughSample end: Int) {
        let windowStart = state.totalSamples - state.window.count
        let drop = min(state.window.count, max(0, end + Self.windowKeepTailSamples - windowStart))
        if drop > 0 {
            state.window.removeFirst(drop)
        }
    }

    private func reportDecodeFailure() {
        let n = state.withLock { current -> Int in
            current.consecutiveDecodeFailures += 1
            return current.consecutiveDecodeFailures
        }
        guard Self.shouldReportFailure(n) else { return }
        reportEngineError("ASR decode failed (×\(n))", notify: true)
    }
}
