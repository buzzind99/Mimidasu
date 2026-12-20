import AVFoundation
import CoreAudio
import Foundation
import OSLog
import Synchronization

private let captureLog = Logger(subsystem: "mimidasu.app", category: "capture")

/// DEBUG-only diagnostic line for the capture pipeline.
private func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        let message = message()
        captureLog.debug("\(message, privacy: .public)")
    #endif
}

/// Emitted mono 16 kHz chunk (160 ms = 2,560 samples). `samples` is a value
/// type; safe to hand across queues.
struct AudioChunk: Sendable {
    let samples: [Float]
    /// Session-relative sample offset of the first sample.
    let startSample: Int
}

/// Errors surfaced by the capture pipeline.
enum CaptureError: LocalizedError, Equatable {
    /// The system refused tap capture: the system-audio recording permission
    /// (a TCC category separate from Microphone) is missing or denied. Carries
    /// the raw HAL status because both statuses it is built from also arise
    /// without a permission problem (`'!hog'` from a hog-mode conflict,
    /// `'nope'` from any illegal operation); keeping the code in the message
    /// lets support tell the cases apart.
    case audioCaptureDenied(OSStatus)
    /// The capture stream died after it started — output device removed, tap
    /// revoked, aggregate reconfigured. Distinct from `.setupFailed` so
    /// the mid-session card doesn't misreport a loss as a failed start.
    case captureLost(String)
    case setupFailed(String)
    case formatUnavailable

    var errorDescription: String? {
        switch self {
        case let .audioCaptureDenied(status):
            "System audio recording is not permitted. Grant it in System Settings → "
                + "Privacy & Security → Screen & System Audio Recording, then start again. "
                + "(HAL status \(status))"
        case let .captureLost(detail):
            "System audio capture stopped: \(detail)"
        case let .setupFailed(detail):
            "Failed to start system audio capture: \(detail)"
        case .formatUnavailable:
            "Could not process the captured audio format."
        }
    }

    /// Classifies a failed `AudioDeviceStart`. The HAL refuses unpermitted
    /// capture with its generic `'nope'` (kAudioHardwareIllegalOperationError)
    /// or `'!hog'` (kAudioDevicePermissionsError) — there is no TCC-specific
    /// status, so the raw status is carried into the `.audioCaptureDenied`
    /// message. Only `AudioDeviceStart` maps to `.audioCaptureDenied`: it is
    /// the aggregate's first IO that triggers the TCC prompt, so
    /// tap/aggregate creation succeeds while unpermitted and a failure there
    /// is a real setup bug, not a denial.
    static func classifyStartStatus(_ status: OSStatus) -> CaptureError {
        let refused = status == kAudioHardwareIllegalOperationError
            || status == kAudioDevicePermissionsError
        return refused
            ? .audioCaptureDenied(status)
            : .setupFailed("AudioDeviceStart: \(status)")
    }
}

/// The capture surface `SessionController` drives. `SystemAudioCapture`
/// conforms as-is; tests inject a scripted double so `begin()` and the
/// chunk path run without the audio HAL.
protocol AudioCapturing: AnyObject, Sendable {
    /// Chunks arrive on the capture's dedicated IO queue.
    var onChunk: ((AudioChunk) -> Void)? { get set }
    /// Errors arrive on the IO queue (data-path failures) or the listener
    /// queue (device death / tap removal) — not necessarily main.
    var onIOError: ((CaptureError) -> Void)? { get set }
    func start() async throws
    func stop()
    /// Suspends capture without tearing anything down: the IOProc stops at
    /// the HAL (no callbacks fire, the system capture indicator goes dark)
    /// and the rig — tap, aggregate, IOProc, listeners — survives for
    /// `resume()`. A chunk that races the fence is dropped.
    func pause() async
    /// Restarts the IOProc stopped by `pause()`. Throws when the rig is gone
    /// (a stop raced the pause) or the HAL refuses the restart.
    func resume() async throws
}

/// Teardown-vs-callback state. Sample callbacks run on `ioQueue`, but
/// `stop()` can be called from any thread — the capture's mutex is what
/// fences an in-flight callback against teardown: one that passed the cheap
/// entry check re-checks under the mutex before touching state or calling
/// `onChunk`, so no chunk can land after `stop()` returns.
private struct CaptureState {
    var isRunning = false
    /// True for the whole of `start()`, so two concurrent starts can't both
    /// pass the `isRunning` guard and clobber each other's HAL objects.
    var isStarting = false
    /// The pause fence: set before the IOProc stop is issued, so a callback
    /// that races the stop cannot append or emit after `pause()` returns.
    var isPaused = false
    var accumulated: [Float] = []
    /// Read cursor into `accumulated`: consumed chunks compact once per
    /// callback instead of a `removeFirst` memmove per chunk.
    var accumulatedStart = 0
    var emittedSamples = 0
}

/// Captures the entirety of system audio with a Core Audio process tap and
/// delivers mono 16 kHz chunks.
///
/// A global `CATapDescription` tap (excluding Mimidasu's own process) is attached
/// as the sole input of a private aggregate device; an IO block on that
/// device receives the system mix each IO cycle. The tap keeps playback
/// unmuted — audio still reaches the speakers.
///
/// Threading: IO blocks arrive on the dedicated `ioQueue`; the block extracts
/// and downmixes the PCM, slices 160 ms chunks, and calls `onChunk` on that
/// queue. Silence suppression (VAD + RMS backstop) is the engine's job.
///
/// Sendable by locking contract: `state` (a `Mutex`) guards `isRunning`, the
/// in-flight-start flag, and the chunk accumulator (`accumulated`,
/// `accumulatedStart`, `emittedSamples`) — see the comment there. `halRig`
/// (`AudioCaptureHAL`) owns the tap/aggregate/IOProc IDs, their property
/// listeners, and the live tap format; a single claim wins teardown, so a
/// concurrent `stop()`/`deinit`/`handleDeviceDied` can never double-destroy.
/// The `resampler` cache (converter, rate, formats, PCM buffers) is touched
/// only while holding `state`: the IO path resamples inside the locked append
/// scope, and teardown clears it under the same lock, so an in-flight callback
/// can never use a half-reset converter.
final class SystemAudioCapture: NSObject, AudioCapturing, @unchecked Sendable {
    /// Target rate for the ASR mono chunks. The tap delivers the system mix at
    /// the output device's native rate (nominally 48 kHz); conversion to this
    /// rate happens locally (AVAudioConverter), where its quality is controlled.
    static let outputSampleRate: Double = AudioSpec.sampleRate
    static let chunkSamples = Int(outputSampleRate * 0.16)
    /// Bound on `drain`'s converter passes. A healthy converter needs one or
    /// two; a pathological one reporting `.haveData` with zero frames forever
    /// must not hang the realtime IO thread.
    static let maxDrainPasses = 128

    var onChunk: ((AudioChunk) -> Void)?
    var onIOError: ((CaptureError) -> Void)?

    private let ioQueue = DispatchQueue(
        label: "mimidasu.capture.tap", qos: .userInteractive
    )
    private let listenerQueue = DispatchQueue(
        label: "mimidasu.capture.tap.listener", qos: .userInitiated
    )

    private let state = Mutex(CaptureState())

    /// Owns the tap, aggregate, IO proc, property listeners, and the live tap
    /// format; see `AudioCaptureHAL`.
    private let halRig = AudioCaptureHAL()

    /// The resampler's converter and reusable PCM buffers, replaced as a unit
    /// on reset. Guarded by `state`: the IO path fills them inside the locked
    /// append scope, and teardown clears them under the same lock.
    private struct ResamplerCache {
        /// Set key for non-finite/non-positive rates: `!=` never
        /// deduplicates NaN, so those rates all key to this sentinel.
        private static let invalidRateKey = -1.0

        var converter: AVAudioConverter?
        var converterRate: Double = 0
        var inputFormat: AVAudioFormat?
        var inBuffer: AVAudioPCMBuffer?
        var outBuffer: AVAudioPCMBuffer?
        /// Rates whose converter-creation failure already logged: a
        /// failing rate retries creation on every buffer, so only its
        /// first failure logs until a creation succeeds or the cache
        /// resets. Non-finite/non-positive rates key to `invalidRateKey`
        /// because `!=` never deduplicates NaN.
        var converterFailureLoggedRates: Set<Double> = []
        /// Formatted failure message stashed under the state lock and
        /// emitted by `handleAudioBufferList` after release, so IO never
        /// pays an OSLog write under `state`.
        var pendingFailureLog: String?

        /// Whether a creation failure at `rate` should log now: true only
        /// for the first failure of each failing rate since the last
        /// success or reset.
        mutating func shouldLogConverterFailure(atRate rate: Double) -> Bool {
            let key = rate.isFinite && rate > 0 ? rate : Self.invalidRateKey
            guard !converterFailureLoggedRates.contains(key) else { return false }
            converterFailureLoggedRates.insert(key)
            return true
        }
    }

    private var resampler = ResamplerCache()

    /// Log-once latch for `extractMono`'s unsupported-format error, which
    /// runs outside the state lock on every IO buffer: the first failing
    /// buffer logs, the rest stay silent until the latch re-arms on the
    /// next start, successful resume, or pipeline reset. An in-place
    /// tap-format change without pause/start does not re-arm it.
    /// Internal (not private) because the PCM extension lives in another
    /// file.
    let unsupportedFormatLogged = Mutex(false)

    var isRunning: Bool {
        state.withLock { current in current.isRunning }
    }

    /// Whether the capture is suspended mid-session (rig alive, IOProc
    /// stopped). Read by the capture tests and the data-path pre-filter;
    /// `resume()` reads paused state under the same lock directly.
    var isPaused: Bool {
        state.withLock { current in current.isPaused }
    }

    // MARK: - Lifecycle

    func start() async throws {
        // The whole of start() runs under the `isStarting` claim so two
        // concurrent calls can't both pass the guard and overwrite each
        // other's HAL objects (which would orphan a tap and aggregate).
        let began = state.withLock { current -> Bool in
            guard !current.isRunning, !current.isStarting else { return false }
            current.isStarting = true
            return true
        }
        guard began else { return }
        defer { state.withLock { current in current.isStarting = false } }

        // Each object is tracked as it is created; the single catch unwinds
        // whatever was built, so no arm has to repeat the teardown.
        do {
            // Whole-system mix minus Mimidasu itself.
            let exclusions = try [NSNumber(value: ProcessTapFactory.currentProcessObject())]
            let tap = try ProcessTapFactory.createTap(excluding: exclusions)
            halRig.track(tap: tap.objectID)

            let asbd = try ProcessTapFactory.tapFormat(of: tap.objectID)
            halRig.storeTapFormat(asbd)

            let aggregate = try ProcessTapFactory.createAggregateDevice(for: tap)
            halRig.track(aggregate: aggregate)

            // The block is Block_copy'd and outlives this call, so it reaches
            // the capture through a weak box — no retain cycle with the stored
            // IOProcID. It captures the rig strongly (the rig never retains the
            // capture). Its audio-buffer param is a non-optional C pointer.
            let box = WeakRef(self)
            var procID: AudioDeviceIOProcID?
            let procStatus = AudioDeviceCreateIOProcIDWithBlock(
                &procID, aggregate, ioQueue
            ) { [halRig = self.halRig] _, inputData, _, _, _ in
                guard let asbd = halRig.currentTapFormat, let capture = box.value else { return }
                capture.handleAudioBufferList(inputData, format: asbd)
            }
            guard procStatus == noErr, let procID else {
                // Defensive: status and procID are linked in practice, but a
                // non-nil procID returned alongside an error would leak — the
                // tracked-ID teardown can't see it.
                if let procID {
                    AudioDeviceDestroyIOProcID(aggregate, procID)
                }
                throw CaptureError.setupFailed("AudioDeviceCreateIOProcIDWithBlock: \(procStatus)")
            }
            halRig.track(ioProc: procID)

            halRig.registerListeners(
                aggregate: aggregate, tap: tap.objectID, queue: listenerQueue
            ) { [weak self] error in
                self?.handleDeviceDied(error)
            }

            let startStatus = AudioDeviceStart(aggregate, procID)
            guard startStatus == noErr else {
                throw CaptureError.classifyStartStatus(startStatus)
            }
        } catch {
            resetPipeline(blocking: true)
            throw error
        }

        unsupportedFormatLogged.withLock { logged in logged = false }
        state.withLock { current in
            current.isRunning = true
            current.isPaused = false
        }
        let rate = halRig.currentTapFormat?.mSampleRate ?? 0
        debugLog("[capture] process-tap system-audio IO started (tap format: \(rate) Hz, target: 16 kHz mono out)")
    }

    /// The one fence every capture stop arm raises under the state lock:
    /// a suspended fence (`paused: true`) only marks the capture paused, a
    /// full fence also marks it not running. Both drop the partial-chunk
    /// accumulator. Returns false when the capture was not in the state the
    /// fence requires (not running, or already paused for a pause fence).
    private func fenceCapture(paused: Bool) -> Bool {
        state.withLock { current -> Bool in
            if paused {
                guard current.isRunning, !current.isPaused else { return false }
                current.isPaused = true
            } else {
                guard current.isRunning else { return false }
                current.isRunning = false
                current.isPaused = false
            }
            current.accumulated.removeAll(keepingCapacity: true)
            current.accumulatedStart = 0
            return true
        }
    }

    func stop() {
        let wasRunning = fenceCapture(paused: false)
        guard wasRunning else { return }

        // `AudioDeviceStop` waits for in-flight IO blocks to drain, so the
        // fence above plus the blocks' own locked re-check guarantee no chunk
        // lands after `stop()` returns. The HAL wait hops off the caller
        // thread (it can block for an IO period); the claim happens
        // synchronously so a deinit racing the task can't leak or double-free.
        resetPipeline(blocking: false)
    }

    /// Suspends capture: the fence goes up synchronously (any callback that
    /// races the IOProc stop finds `isPaused` set under the state lock and
    /// drops its chunk), then the tracked IOProc stops at the HAL. The tap,
    /// aggregate, IOProc, listeners, and resampler caches all stay alive for
    /// `resume()` — no HAL rebuild.
    func pause() async {
        let wasLive = fenceCapture(paused: true)
        guard wasLive else { return }
        await halRig.stopIO()
    }

    /// Restarts the IOProc stopped by `pause()`. `isPaused` clears only on a
    /// successful start, so a failed resume leaves the capture paused (the
    /// caller falls back to the capture-lost rebuild path).
    func resume() async throws {
        let isPaused = state.withLock { current -> Bool in
            current.isRunning && current.isPaused
        }
        guard isPaused else {
            throw CaptureError.setupFailed("capture is not paused")
        }
        guard let status = await halRig.startIO() else {
            throw CaptureError.setupFailed("capture rig is gone")
        }
        guard status == noErr else {
            throw CaptureError.classifyStartStatus(status)
        }
        unsupportedFormatLogged.withLock { logged in logged = false }
        state.withLock { current in current.isPaused = false }
    }

    // MARK: - Test seam

    /// Marks the capture as running without a live tap so the data path can
    /// be exercised directly via `handleAudioBufferList`. Production reaches
    /// the same state through `start()`.
    func setRunningForTesting(_ value: Bool) {
        state.withLock { current in current.isRunning = value }
    }

    /// Invoked at the top of `extractMono` — before the downmix — so tests
    /// can park an in-flight callback past every entry guard and fence
    /// teardown against it deterministically. Nil in production.
    var onExtractionEntered: (() -> Void)?

    // MARK: - Dead-device recovery

    /// Forwards to the internal seam — tests drive `handleDeviceDied`
    /// directly instead of constructing HAL objects.
    func handleDeviceDied(_ error: Error) {
        let wasRunning = fenceCapture(paused: false)
        guard wasRunning else { return }
        // Already off the main actor (listener queue / test thread), so the
        // HAL drain can run inline.
        resetPipeline(blocking: true)
        onIOError?(.captureLost(error.localizedDescription))
    }

    /// Drops the live HAL objects and the resampler caches. `blocking` picks
    /// the synchronous HAL drain (`start()`'s failure path and the dead-device
    /// path, both already off their critical thread) over the detached one
    /// (`stop()`, which must not wait an IO period). The cache reset runs
    /// under the state lock so it is mutually exclusive with an in-flight
    /// callback resampling (the IO path holds the same lock around `append`).
    private func resetPipeline(blocking: Bool) {
        if blocking {
            halRig.teardownBlocking(on: listenerQueue)
        } else {
            halRig.teardownDetached(on: listenerQueue)
        }
        state.withLock { _ in resampler = ResamplerCache() }
        unsupportedFormatLogged.withLock { logged in logged = false }
    }

    deinit {
        // Never block the caller: `SessionController` nils the capture on the
        // main actor, and the HAL drain can wait an IO period.
        halRig.teardownDetached(on: listenerQueue)
    }

    // MARK: - IO-block data path

    /// The IO block callback data path (guards, downmix, resample, chunking).
    /// Synchronous, so tests get a deterministic stop fence.
    func handleAudioBufferList(
        _ abl: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription
    ) {
        guard isRunning, !isPaused, format.mFormatID == kAudioFormatLinearPCM else { return }

        guard let mono = extractMono(from: abl, format: format) else {
            onIOError?(.formatUnavailable)
            return
        }
        guard !mono.isEmpty else { return }

        // The entry `isRunning`/`isPaused` check is only a pre-filter;
        // `stop()` or `pause()` may have fenced teardown while this callback
        // was extracting. The locked re-check makes teardown/pause vs. an
        // in-flight callback mutually exclusive.
        var formatUnavailable = false
        var pendingFailureLog: String?
        state.withLock { current in
            guard current.isRunning, !current.isPaused else { return }
            if append(mono, format: format, to: &current) {
                emitFixedChunks(&current)
            } else {
                formatUnavailable = true
            }
            pendingFailureLog = resampler.pendingFailureLog
            resampler.pendingFailureLog = nil
        }
        if let pendingFailureLog {
            captureLog.error("\(pendingFailureLog, privacy: .public)")
        }
        if formatUnavailable {
            onIOError?(.formatUnavailable)
        }
    }

    /// Caller holds the state mutex. Appends `mono` to the accumulator,
    /// resampling when the source rate differs from 16 kHz; false when the
    /// format can't be converted.
    private func append(
        _ mono: [Float], format: AudioStreamBasicDescription, to state: inout CaptureState
    ) -> Bool {
        if format.mSampleRate == Self.outputSampleRate {
            state.accumulated.append(contentsOf: mono)
            return true
        }
        guard let converted = resample(mono, from: format.mSampleRate) else {
            return false
        }
        state.accumulated.append(contentsOf: converted)
        return true
    }

    // MARK: - Resample (primary path: taps deliver the native 48 kHz mix)

    private lazy var outputFormat: AVAudioFormat? = .init(
        standardFormatWithSampleRate: Self.outputSampleRate, channels: 1
    )

    /// Stashes a converter-creation failure message at most once per
    /// failing rate (the IO path retries creation on every buffer).
    /// Caller holds the state lock, like every other resampler access;
    /// the message is emitted after release so IO never pays an OSLog
    /// write under `state`.
    private func noteConverterFailure(rate: Double, outputFormat: AVAudioFormat?) {
        guard resampler.shouldLogConverterFailure(atRate: rate) else { return }
        let formatText = outputFormat.map { format in "\(format)" } ?? "nil"
        resampler.pendingFailureLog = "AVAudioConverter creation failed: \(rate) → \(formatText)"
    }

    private func resample(_ mono: [Float], from rate: Double) -> [Float]? {
        if resampler.converterRate != rate {
            guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let outputFormat,
                  let newConverter = AVAudioConverter(from: inFormat, to: outputFormat)
            else {
                noteConverterFailure(rate: rate, outputFormat: outputFormat)
                return nil
            }
            resampler.converter = newConverter
            resampler.inputFormat = inFormat
            resampler.converterRate = rate
            resampler.converterFailureLoggedRates.removeAll()
            resampler.inBuffer = nil
            resampler.outBuffer = nil
        }
        guard let converter = resampler.converter,
              let inFormat = resampler.inputFormat
        else { return nil }

        if resampler.inBuffer == nil
            || (resampler.inBuffer?.frameCapacity ?? 0) < AVAudioFrameCount(mono.count)
        {
            resampler.inBuffer = AVAudioPCMBuffer(
                pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(mono.count)
            )
        }
        guard let inBuffer = resampler.inBuffer, inBuffer.floatChannelData != nil
        else { return nil }
        inBuffer.frameLength = AVAudioFrameCount(mono.count)
        if let dst = inBuffer.floatChannelData?[0] {
            mono.withUnsafeBufferPointer { src in
                if let baseAddress = src.baseAddress {
                    dst.update(from: baseAddress, count: mono.count)
                }
            }
        }

        // The converter carries a priming backlog, so a single `convert` can
        // fill the output buffer and still report `.haveData`; size it with
        // headroom and keep draining until it reports `.inputRanDry` (below),
        // or the tail of each callback's samples would be clipped.
        let ratio = Self.outputSampleRate / rate
        let outCapacity = AVAudioFrameCount(Double(mono.count) * ratio) + AVAudioFrameCount(mono.count) + 32
        guard let outputFormat else { return nil }
        if resampler.outBuffer == nil
            || (resampler.outBuffer?.frameCapacity ?? 0) < outCapacity
        {
            resampler.outBuffer = AVAudioPCMBuffer(
                pcmFormat: outputFormat, frameCapacity: outCapacity
            )
        }
        guard let outBuffer = resampler.outBuffer else { return nil }

        return drain(inBuffer, through: converter, into: outBuffer)
    }

    /// Drains `input` through `converter`, accumulating every output frame.
    /// Loops while the converter reports `.haveData` (output buffer full,
    /// more pending) instead of converting once, so its priming backlog is
    /// never clipped. Returns `nil` on conversion failure, and is bounded by
    /// `maxDrainPasses` — a converter stuck on `.haveData` with zero frames
    /// would otherwise spin the realtime IO thread forever.
    ///
    /// The SDK annotates the input-block parameter `NS_NOESCAPE` and
    /// non-`@Sendable`, so the block cannot escape `convert` and is
    /// invoked serially on this IO thread; its single feed is gated by
    /// a plain captured flag — no synchronization needed. The input
    /// status is `.noDataNow`, never `.endOfStream`: the latter is terminal,
    /// latching the converter into an ended state so every later callback
    /// converts to zero frames. `.noDataNow` just says this callback has no
    /// more input, keeping a persistent converter usable across the stream.
    private func drain(
        _ input: AVAudioPCMBuffer,
        through converter: AVAudioConverter,
        into output: AVAudioPCMBuffer
    ) -> [Float]? {
        let inputBuffer = input
        var fed = false
        var samples: [Float] = []
        var status: AVAudioConverterOutputStatus = .haveData
        var passes = 0
        repeat {
            passes += 1
            output.frameLength = 0
            var conversionError: NSError?
            status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                inputStatus.pointee = .haveData
                fed = true
                return inputBuffer
            }
            guard status != .error, conversionError == nil,
                  let src = output.floatChannelData?[0]
            else { return nil }

            let n = Int(output.frameLength)
            samples.append(contentsOf: UnsafeBufferPointer(start: src, count: n))
        } while status == .haveData && passes < Self.maxDrainPasses
        if status == .haveData {
            debugLog("[capture] converter drain hit the \(Self.maxDrainPasses)-pass cap; truncating this callback")
        }
        return samples
    }

    // MARK: - Chunking

    /// Slice the accumulator into 160 ms chunks and deliver. Caller holds
    /// the state mutex (`withLock` scope); `onChunk` fires under it (handlers
    /// never re-enter capture state, so this cannot deadlock).
    private func emitFixedChunks(_ current: inout CaptureState) {
        let chunkSize = Self.chunkSamples
        while current.accumulated.count - current.accumulatedStart >= chunkSize {
            let chunk = Array(
                current.accumulated[current.accumulatedStart ..< current.accumulatedStart + chunkSize]
            )
            current.accumulatedStart += chunkSize

            let chunkObj = AudioChunk(
                samples: chunk, startSample: current.emittedSamples
            )
            current.emittedSamples += chunkSize
            onChunk?(chunkObj)
        }
        // One compaction per callback (not per chunk): amortizes the
        // memmove when several chunks arrive together.
        if current.accumulatedStart > 0 {
            current.accumulated.removeFirst(current.accumulatedStart)
            current.accumulatedStart = 0
        }
    }
}

/// Weak, sendable hop for the block-captured IO closure: the capture must be
/// releasable while the HAL still holds the block.
private final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?

    init(_ value: T?) {
        self.value = value
    }
}
