import Foundation
import OSLog

private let sessionLog = Logger(subsystem: "mimidasu.app", category: "session")

/// DEBUG-only diagnostic line for session control.
func sessionDebugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        let message = message()
        sessionLog.debug("\(message, privacy: .public)")
    #endif
}

/// Owns the mechanics of a live capture → ASR session: engine lifecycle and
/// warm-up scheduling, system-audio capture wiring, sentence emission, and
/// the 60 ms poll timer. Published UI state, translation configuration, and
/// export delegation stay in `AppModel`, which plugs in via the callbacks.
@MainActor
final class SessionController {
    /// Upper bound for the translation-tail drain in `stop()` — the instance
    /// default; tests whose queue no worker will ever consume inject a shorter
    /// `translationDrainTimeout`. Also part of the quit-time watchdog budget
    /// in `AppDelegate`.
    static let translationDrainTimeout: TimeInterval = 5

    /// Grace window after the session reaches `.running` before the no-audio warning fires:
    /// the tap needs a beat to spin up, and a couple of seconds of silence is
    /// otherwise indistinguishable from denied system-audio permission.
    static let noAudioWarningDelay: Duration = .seconds(8)

    private let live: LivePartialState
    private let latency: LatencyState
    private let audioLevel: AudioLevelState
    /// Chunk RMS staged off-main by `handleCaptureChunk`, drained onto
    /// `audioLevel` by the 60 ms poll tick (see `MeterHandoff`).
    private let meterHandoff = MeterHandoff()
    /// Sticky audio-presence latch fed by the same chunks; read by the
    /// no-audio watchdog and the one-shot `onAudioDetected` (see
    /// `AudioPresenceHandoff`).
    private let audioPresence = AudioPresenceHandoff()
    private let translationQueue: TranslationQueue
    let makeEngine: @Sendable (URL?, Bool) -> ASREngineBuild
    private let makeCapture: () -> any AudioCapturing
    let warmUpEnabled: () -> Bool

    /// A session is about to run: clear transcript state.
    var onSessionBegin: (() -> Void)?
    /// The engine was created for a new session: its mock-ness, the model
    /// URL, and the native failure the mock stands in for (nil for a native
    /// engine and for a mock standing in for an absent model).
    var onEngineChosen: ((_ isMock: Bool, _ modelURL: URL?, _ failure: ASREngineError?) -> Void)?
    /// The engine could not be used: the build refused the mock for a failed
    /// native load, or a chosen engine failed to prepare or open its stream.
    /// `begin()` fails with this reason.
    var onEngineUnavailable: ((ASREngineError) -> Void)?
    /// A checkout resolved its engine and is about to return it: its
    /// mock-ness (always false — checkout rejects mock engines) and the
    /// model URL checked out. Lets the owner clear engine-failure and
    /// mock state without `onEngineChosen`, which belongs to live
    /// session begins. Fires only on delivery, never for an aborted or
    /// failed checkout.
    var onCheckoutResolved: ((_ isMock: Bool, _ modelURL: URL?) -> Void)?
    /// A sentence left the buffer (append to transcript + enqueue translation).
    var onSentence: ((Sentence) -> Void)?
    /// The engine surfaced an internal error.
    var onEngineError: ((String) -> Void)?
    /// The capture stream died mid-session.
    var onCaptureError: ((String) -> Void)?
    /// A fresh capture delivered no chunk above the silence floor within
    /// `silenceGracePeriod` — the denied-permission / muted-source case.
    var onNoAudioDetected: (() -> Void)?
    /// The first chunk above the silence floor arrived; lets the UI retire a
    /// posted no-audio warning once capture starts working.
    var onAudioDetected: (() -> Void)?

    /// Metadata captured at the start of the most recent session (export).
    private(set) var sessionMetadata: SessionMetadata?

    private var engine: ASREngine?
    private var capture: (any AudioCapturing)?
    private var sentenceBuffer: SentenceBuffer?
    private var pollTimer: Timer?
    /// One-shot silence watchdog for the current capture; cancelled on stop
    /// and re-armed by every `startCapture`.
    private var noAudioWatchdog: Task<Void, Never>?
    /// Serializes the engine's flush/finish calls for this session and owns
    /// the exactly-once pause-flush handoff (see `SessionEngineChannel`).
    private let engineChannel = SessionEngineChannel()
    /// Serial tail of the capture transitions: `pause()`, `resume()`,
    /// `restartCapture()`, and `stop()` enqueue behind it, so their capture
    /// and engine calls run strictly in request order.
    var transitionTail: Task<Void, Never>?
    /// The task returned by the most recent `pause()` enqueue; the deferred
    /// resume reads it through `awaitPauseCompletion()`.
    var pauseCompletedTask: Task<Void, Never>?
    /// Latched synchronously by `stop()` before its first suspension: an
    /// airborne pause/resume/restart observes it after every await and sheds
    /// the work the stop now owns.
    var stopRequested = false
    /// One-shot guard: the queued teardown runs at most once per session.
    var hasStopped = false
    private let silenceGracePeriod: Duration
    /// Bound for `stop()`'s translation-tail drain; `Self.translationDrainTimeout`
    /// unless a test injects a shorter one.
    private let translationDrainTimeout: TimeInterval
    /// Path of the model the warm-up last loaded (nil = none yet). Keyed on
    /// path so the warm-up re-arms when the user switches models: the new
    /// GGUF gets prepared in the background instead of loading synchronously
    /// inside the first `begin` after the switch. Set only after a
    /// successful prepare (warm-up, checkout, or a native `begin`) and
    /// cleared unconditionally on any failure, whichever path was
    /// recorded — a failed swap closes
    /// the previously warmed engine, so its path must not be trusted
    /// afterwards either. A `begin` that falls back to the mock for a
    /// requested model also forgets it: the native attempt evicted the
    /// cached engine first. Repeat calls with the same warmed path are
    /// no-ops.
    var warmedModelPath: String?
    /// The retained warm-up task, while it is still in flight. Later
    /// warm-up calls and checkout join it instead of racing a parallel
    /// load; a task clears its own slot on completion (see
    /// `warmUpTaskToken`).
    var warmUpTask: Task<Void, Never>?
    /// Identity of the retained task: the task clears the retained
    /// storage on completion only while its token is still current, so a
    /// late-finishing task never drops a successor's task.
    var warmUpTaskToken: UUID?
    /// True while a checkout facade owns the factory engine. A warm-up
    /// requested in that window is swallowed instead of spawning: its load
    /// for another path would swap the engine out from under the
    /// checkout's prepare. Swallowing is safe — the checkout syncs
    /// `warmedModelPath` for its own path on success, and a publication
    /// pass landing in this window never reaches the warm-up at all: the
    /// refresh tail defers whole under the import lock
    /// (`pendingModelRefresh`) and re-runs at lock release, where the
    /// warm-up is scheduled afresh.
    var checkoutInProgress = false
    /// True while a `begin` is in flight: claimed synchronously at entry
    /// (before the transition-tail wait) and released on every exit. A
    /// checkout requested in that window refuses instead of swapping
    /// the engine under begin's build — the symmetric half of the
    /// `checkoutInProgress` backstop above. Plain Bool, not a refcount:
    /// one begin at a time is the phase machine's composition contract.
    var beginInProgress = false
    #if DEBUG
        private var debugIngressChunks = 0
    #endif

    /// Injection seams for tests: engine and capture default to the real
    /// implementations; tests inject doubles so `begin()` and the event
    /// paths run without the audio HAL or the native runtime.
    /// `makeEngine` receives `allowMock` (true from `begin`, false from the
    /// warm-up, which must never fall back to the mock) and reports the real
    /// native failure alongside any mock substitute. `warmUpEnabled`
    /// defaults to off inside a unit-test host: that app runs the real launch
    /// path during `xcodebuild test`, and its detached warm-up would construct
    /// a real engine that races the suites' own engine constructions into a
    /// permanent ggml-metal init wedge. Warm-up tests opt back in explicitly.
    init(
        live: LivePartialState,
        latency: LatencyState,
        audioLevel: AudioLevelState = AudioLevelState(),
        translationQueue: TranslationQueue,
        makeEngine: @escaping @Sendable (URL?, Bool) -> ASREngineBuild = { modelURL, allowMock in
            ASREngineFactory.makeEngine(modelURL: modelURL, allowMock: allowMock)
        },
        makeCapture: @escaping () -> any AudioCapturing = { SystemAudioCapture() },
        warmUpEnabled: @escaping () -> Bool = {
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        },
        silenceGracePeriod: Duration = SessionController.noAudioWarningDelay,
        translationDrainTimeout: TimeInterval = SessionController.translationDrainTimeout
    ) {
        self.live = live
        self.latency = latency
        self.audioLevel = audioLevel
        self.translationQueue = translationQueue
        self.makeEngine = makeEngine
        self.makeCapture = makeCapture
        self.warmUpEnabled = warmUpEnabled
        self.silenceGracePeriod = silenceGracePeriod
        self.translationDrainTimeout = translationDrainTimeout
    }

    // MARK: - Session control

    /// Brings up engine → capture → buffer. Returns `false` when no model is
    /// available (caller maps that to `.needsModel`); throws an
    /// `ASREngineError` when the build refuses to substitute a mock for a
    /// failed native load (before any capture exists) or when the chosen
    /// engine cannot prepare or open its stream (after rollback), and
    /// otherwise throws when capture setup fails. `modelURL` comes from the
    /// caller's resolved state (single resolve, no second verify on the start
    /// path); `modelID` is the active choice's id for session metadata;
    /// `targetLang` is the selected translation target's BCP-47 code for
    /// session metadata.
    func begin(modelURL: URL?, modelID: String, targetLang: String = "en") async throws -> Bool {
        // Claim the begin slot synchronously at entry, before any
        // suspension (transition tail, capture, prepare): a checkout
        // arriving while this begin is suspended still sees the claim
        // and refuses, instead of swapping the engine under the build
        // below.
        beginInProgress = true
        defer { beginInProgress = false }
        // A new session starts only after any in-flight transition settled: a
        // stop still tearing down must not interleave with this start.
        await transitionTail?.value
        // A checkout owns the factory engine exclusively (see
        // `checkoutWarmEngine`'s caller contract): building against it
        // here would swap the engine under the checkout's prepare, so
        // refuse instead. Production composition already prevents this
        // overlap; this is the backstop.
        if checkoutInProgress {
            let failure = ASREngineError.createFailed(
                "Session start refused while an engine checkout is in progress"
            )
            onEngineUnavailable?(failure)
            throw failure
        }
        stopRequested = false
        hasStopped = false
        pauseCompletedTask = nil
        // A new session starts the engine channel clean (a capture object is
        // never restarted after `stop()`, but the controller is).
        engineChannel.reset()
        // No TCC preflight: the tap needs no Microphone permission — the
        // system prompts for audio-capture access at the aggregate's first
        // IO (driven by NSAudioCaptureUsageDescription). That first IO is the
        // capture's `AudioDeviceStart`, which TCC blocks until the user
        // answers (verified on device); an unpermitted start therefore throws
        // from `startCapture` below instead of running silent.
        let build = makeEngine(modelURL, true)
        guard let engine = build.engine else {
            // A native failure the build refuses to paper over with the mock
            // fails Start with its real reason; no engine and no failure just
            // means no model resolved.
            guard let failure = build.failure else { return false }
            // The failed build attempted the native load: a path change
            // evicted the previously warmed engine before constructing,
            // and nothing is warmed now either way — forget the stale
            // path so the next warm-up actually reloads.
            warmedModelPath = nil
            onEngineUnavailable?(failure)
            throw failure
        }
        // A mock built for a requested model is the DEBUG fallback for a
        // failed native load: the factory dropped any previously cached
        // engine before that attempt, so the recorded warm path is stale.
        // A mock with no model builds nothing and leaves the cache intact.
        if engine.isMock, modelURL != nil {
            warmedModelPath = nil
        }
        self.engine = engine
        onEngineChosen?(engine.isMock, modelURL, build.failure)
        engine.onEngineError = { [weak self] message in
            Task { @MainActor in self?.onEngineError?(message) }
        }

        onSessionBegin?()
        clearLiveSurfaces(resetLatency: true)

        let buffer = SentenceBuffer()
        buffer.onSentence = { [weak self] sentence in
            self?.onSentence?(sentence)
        }
        sentenceBuffer = buffer

        do {
            try await acquireEngineSession(for: engine)
        } catch {
            // A native build may have evicted the previously warmed engine
            // before capture, prepare, or openStream failed: forget the
            // recorded path so the next warm-up actually reloads.
            if !engine.isMock {
                warmedModelPath = nil
            }
            throw error
        }
        engineChannel.started()

        sessionMetadata = SessionMetadata(
            startedAt: Date(),
            sourceLang: TargetLanguage.japaneseCode,
            targetLang: targetLang,
            model: engine.isMock ? "mock" : modelID,
            chunkMS: 160
        )

        // A native engine that prepared and opened is the warmed engine
        // for its path; a mock loads nothing, so it never sets this.
        if !engine.isMock, let modelURL {
            warmedModelPath = modelURL.path
        }

        return true
    }

    /// The acquisition segment of `begin()`: capture start, then the
    /// engine's prepare + stream open, with a stop check between steps.
    /// A failure rolls the half-built session back; a failure thrown by
    /// the engine itself surfaces on the unavailable channel (the UI
    /// must name the engine, not imply the capture rig broke), while
    /// capture failures and cancellation keep their own paths.
    private func acquireEngineSession(for engine: ASREngine) async throws {
        do {
            try throwIfStopRequested()
            try await startCapture(for: engine)
            try throwIfStopRequested()
            // `prepare` may wait out a multi-second GGUF load + Metal compile
            // (when the background warm-up hasn't finished) — keep it off the
            // main actor. `prepareMutex` still serializes it against the warm-up.
            try await Task.detached(priority: .userInitiated) { try engine.prepare() }.value
            try throwIfStopRequested()
            try engine.openStream()
            try throwIfStopRequested()
        } catch {
            rollbackFailedBegin()
            if let engineError = error as? ASREngineError {
                sessionDebugLog("[session] engine unavailable: \(engineError.localizedDescription)")
                onEngineUnavailable?(engineError)
            }
            throw error
        }
    }

    /// Latch check between the acquisition steps of `begin()`: a stop
    /// requested while an acquisition is airborne cancels the remaining
    /// setup so the queued stop owns the teardown.
    private func throwIfStopRequested() throws {
        if stopRequested {
            throw CancellationError()
        }
    }

    /// Undoes the visible pieces of a half-built session after a failed
    /// acquisition: the capture is stopped and every owned surface cleared so
    /// a failed start cannot leak a live rig or export stale metadata. The
    /// engine is dropped without `finish`/`flush` — the stream may already be
    /// open, and a queued stop may already own the channel. `stopRequested` /
    /// `hasStopped` are left for that queued stop to consume.
    private func rollbackFailedBegin() {
        capture?.stop()
        capture = nil
        engine = nil
        sentenceBuffer = nil
        sessionMetadata = nil
        stopTimers()
        disarmNoAudioWatchdog()
        clearLiveSurfaces(resetLatency: true)
    }

    /// Builds, wires, and starts a new capture stream for `engine`. Shared
    /// by `begin()` and `restartCapture()`. The engine is captured strongly:
    /// a session owns exactly one engine, and chunks must not read
    /// main-actor state from the capture IO queue. `capture.stop()` fences
    /// chunks after teardown.
    private func startCapture(for engine: ASREngine) async throws {
        let capture = makeCapture()
        capture.onChunk = { [weak self] chunk in
            guard let self else { return }
            handleCaptureChunk(chunk, engine: engine)
        }
        capture.onIOError = { [weak self] error in
            Task { @MainActor in self?.onCaptureError?(error.localizedDescription) }
        }
        self.capture = capture

        // Reset the presence tracker for this stream before `start()`: IO
        // callbacks can land the instant the device starts, and a chunk that
        // beat the reset would be lost. A watchdog left over from a previous
        // capture (restart path) is cancelled here instead of relying on the
        // owner to re-arm it; the owner arms a fresh one once the phase is
        // actually `.running`.
        disarmNoAudioWatchdog()
        clearAudioStaging()

        sessionDebugLog("[session] start: whole-system process-tap audio capture")
        try await capture.start()
    }

    /// Starts the one-shot silence watchdog: after the grace window it fires
    /// `onNoAudioDetected` unless a chunk above the silence floor has already
    /// been staged. The owner arms it at `.running` on begin/restart;
    /// `performResume` arms it as the IOProc restarts, just before the host
    /// flips the phase. It is not armed at capture start — a first-launch
    /// TCC prompt keeps the session in
    /// `.starting`, and counting that wait as silence would warn before the
    /// user can even grant access. TCC blocks the aggregate's first IO
    /// (`AudioDeviceStart`) while the prompt is up (verified on device), so
    /// the IO proc delivers no callbacks and stages no silence before the
    /// `.running` arm point; silence observed after it is genuine. A prior
    /// watchdog is cancelled first, so a restart re-arms cleanly.
    func armNoAudioWatchdog() {
        noAudioWatchdog?.cancel()
        noAudioWatchdog = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: silenceGracePeriod)
            guard !Task.isCancelled, !audioPresence.hasHeardAudio() else { return }
            onNoAudioDetected?()
        }
    }

    private func disarmNoAudioWatchdog() {
        noAudioWatchdog?.cancel()
        noAudioWatchdog = nil
    }

    /// Clears the staged meter level and the presence latch: a capture built
    /// or torn down must not leak a stale level or latch into the next stream.
    private func clearAudioStaging() {
        meterHandoff.clear()
        audioPresence.clear()
    }

    /// Clears the live surfaces a session transition resets together: the
    /// partial draft, optionally the latency estimate, the audio level, and
    /// the staged chunk handoffs. The stop arm passes `resetLatency: false`
    /// — the estimate stays as the last session left it.
    private func clearLiveSurfaces(resetLatency: Bool) {
        live.partial = ""
        if resetLatency {
            latency.reset()
        }
        audioLevel.reset()
        clearAudioStaging()
    }

    /// The queued body of `restartCapture()`: rebuilds the capture stream
    /// mid-session after the source died — the `capture.lost` toast's Restart
    /// action. The engine, poll timer, sentence buffer, and translation queue
    /// are untouched: no model reload, and `onSessionBegin` does not re-fire.
    /// Timestamp continuity is free — sentence timestamps derive from the
    /// engine's sample counters, not the capture's. A no-op without a live
    /// engine (the session is already down) or once a stop owns the teardown.
    func performRestartCapture() async throws {
        guard !stopRequested, let engine else { return }
        // Defensive: fence any chunks still arriving from the dead stream.
        capture?.stop()
        try await startCapture(for: engine)
        // A stop that arrived during the rebuilt start owns the teardown: it
        // runs next in the queue and fences this freshly built capture.
        guard !stopRequested else { return }
        engineChannel.markLive()
    }

    /// The queued body of `pause()`: suspends the live session without
    /// ending it — the capture stops at the IOProc (no callbacks while
    /// paused), the in-flight utterance is flushed through the engine so
    /// speech spoken just before pausing still lands as a sentence, and the
    /// live surfaces clear. The poll timer keeps running so any final still
    /// in flight drains. The translation queue is deliberately left alone —
    /// enqueued sentences finish normally.
    func performPause() async {
        guard !stopRequested else { return }
        await capture?.pause()
        // A stop that raced the capture pause owns the teardown: no flush
        // starts here; the queued stop's `finish` performs the final flush.
        guard !stopRequested, let engine else { return }
        disarmNoAudioWatchdog()
        // The flush decode is a multi-second C call whenever speech is in
        // flight — the channel keeps it off the main actor (mirrors
        // `stop`'s drain) and reports the flush superseded when a stop
        // claimed the engine first, so no decode ever overlaps `finish()`.
        let outcome = await engineChannel.pauseFlush(engine: engine)
        guard case let .delivered(flushed) = outcome else { return }
        for event in flushed {
            handleASREvent(event)
        }
        clearLiveSurfaces(resetLatency: true)
    }

    /// The queued body of `resume()`: restarts the IOProc stopped by
    /// `pause()`, arms a fresh no-audio watchdog grace window, and resets the
    /// presence latch so that grace restarts genuinely instead of counting
    /// the pre-pause silence. Throws when the rig is gone or the HAL refuses
    /// the restart — the owner then falls back to the capture-lost rebuild
    /// flow. A stop that arrived while the HAL start was airborne owns the
    /// teardown: no watchdog and no channel reopening run afterwards.
    func performResume() async throws {
        guard !stopRequested, let capture else { return }
        try await capture.resume()
        guard !stopRequested else { return }
        engineChannel.markLive()
        armNoAudioWatchdog()
        clearAudioStaging()
    }

    /// Synchronous engine-channel latch for `stop()`: the queue entry point
    /// runs it before enqueueing, so an airborne transition observes the stop
    /// without waiting for the queued teardown.
    func requestEngineStop() {
        engineChannel.requestStop()
    }

    /// The queued body of `stop()`: one-shot teardown, ordered so pending
    /// translations finish first — capture and ASR are shut down immediately,
    /// the final flushed sentence is enqueued, and only after the translation
    /// queue drains (bounded by a timeout) does the session wind down. That
    /// keeps the tail of the session exportable with translations intact.
    /// The channel hands over any airborne pause flush, so a pause waking
    /// inside its own await skips its delivery and the flush lands once.
    ///
    /// The engine stays warm: the loaded model is reused by the next session.
    func performStop() async {
        guard !hasStopped else { return }
        hasStopped = true
        // Strictly ordered teardown: capture stops first (synchronous fence),
        // then the channel flushes out any airborne pause and runs the ASR
        // finish → drain off-main — a bounded drain wait plus a synchronous
        // flush decode, a multi-second C call whenever speech is in flight
        // at Stop.
        capture?.stop()
        disarmNoAudioWatchdog()
        if let engine {
            let drained = await engineChannel.finish(engine: engine)
            for event in drained {
                handleASREvent(event)
            }
        }
        engine = nil
        capture = nil
        stopTimers()

        // Every final already landed as a sentence above; only the
        // translation worker's tail remains.
        sentenceBuffer = nil
        _ = await translationQueue.drain(timeout: translationDrainTimeout)
        clearLiveSurfaces(resetLatency: false)
    }

    // MARK: - Capture (ASR queue)

    private func handleCaptureChunk(_ chunk: AudioChunk, engine: ASREngine) {
        engine.push(chunk.samples)
        // Stage the per-chunk level for the sidebar AUDIO meter: this runs on
        // the capture IO queue, so `AudioLevelState` (main-actor observable)
        // is fed by the poll tick instead of from here — same RMS metric the
        // debug ingress log samples every ~8 s.
        let rms = AudioLevels.rms(of: chunk.samples)
        meterHandoff.stage(rms)
        audioPresence.observe(rms)
        #if DEBUG
            logIngressEnergy(chunk)
        #endif
    }

    #if DEBUG
        /// Every ~8 s of audio, print ASR-ingress energy so a dead pipeline
        /// (all-zero audio reaching the model) is obvious.
        private func logIngressEnergy(_ chunk: AudioChunk) {
            debugIngressChunks += 1
            guard debugIngressChunks % 50 == 0 else { return }
            let rms = AudioLevels.rms(of: chunk.samples)
            sessionDebugLog(
                "[capture] chunk #\(debugIngressChunks) rms=\(String(format: "%.6f", rms)) " +
                    "t=\(SessionClock.timestamp(SessionClock.seconds(chunk.startSample)))"
            )
        }
    #endif

    // MARK: - Timers

    func startTimers() {
        pollTimer?.invalidate()
        pollTimer = makeCommonModeTimer(interval: 0.06) { [weak self] in
            self?.pollASR()
        }
    }

    /// Timers must fire while a mouse press/drag tracks (`eventTracking`
    /// run-loop mode), or the live UI freezes on hold; `.common` covers
    /// default + tracking + modal modes.
    private func makeCommonModeTimer(
        interval: TimeInterval, onMainActor body: @escaping @MainActor () -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in body() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func stopTimers() {
        pollTimer?.invalidate(); pollTimer = nil
    }

    private func pollASR() {
        guard let engine else { return }
        while let event = engine.poll() {
            handleASREvent(event)
        }
        // Latency and the audio meter ride the existing 60 ms tick (no
        // per-chunk Task hop): the 0.1 s rounding gate in `LatencyState`
        // keeps latency publishes visible-only, and the meter only needs
        // the latest staged RMS.
        latency.update(
            max(0, Double(engine.pushedSamples - engine.processedSamples) / SessionClock.sampleRate)
        )
        if let rms = meterHandoff.take() {
            audioLevel.update(rms: rms)
        }
        if audioPresence.consumeFirstAudible() {
            onAudioDetected?()
        }
    }

    // MARK: - Event handling (main actor)

    private func handleASREvent(_ event: ASREvent) {
        switch event {
        case let .partial(text):
            live.partial = text
        case let .final(text, startSample, endSample):
            live.partial = ""
            // Only Japanese-script finals become transcript sentences —
            // kana counts: the final re-decode often renders kanji words
            // as kana even when the partial showed kanji. Latin- or
            // symbol-only finals are dropped at the door.
            guard KanaClassification.containsJapanese(text) else { return }
            sentenceBuffer?.append(
                finalText: text, startSample: startSample, endSample: endSample
            )
        }
    }
}
