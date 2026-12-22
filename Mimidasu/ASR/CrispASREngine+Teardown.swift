import Foundation
import OSLog

private let asrLog = Logger(subsystem: "mimidasu.app", category: "asr")

/// DEBUG-only diagnostic line for the ASR engine teardown.
private func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        let message = message()
        asrLog.debug("\(message, privacy: .public)")
    #endif
}

// MARK: - Draining & teardown

extension CrispASREngine {
    func poll() -> ASREvent? {
        state.withLock { current -> ASREvent? in
            guard !current.inbox.isEmpty else { return nil }
            return current.inbox.removeFirst()
        }
    }

    /// Waits (bounded) for in-flight decode/VAD jobs and span decodes to
    /// finish. Returns true when the engine was idle (or became idle within
    /// `timeout`); false when work was still in flight at the deadline —
    /// that work may still be running a C call in the runtime (a decode
    /// also holds a snapshot of the session handle past the state mutex),
    /// so callers must then neither decode on the session again nor free it.
    ///
    /// The deadline caps the TOTAL wait: each semaphore wait is at most
    /// the remaining budget, so a hung decode/VAD call (its flag never
    /// clears) delays the caller by at most `timeout` instead of
    /// re-arming a fresh 30 s wait forever. Each pass re-checks the flags
    /// in its own `withLock` scope — release/wait/relock around the
    /// bounded semaphore wait. Concurrent drains (a `finish()` racing a
    /// `close()`) share the one job semaphore, so a waiter that loses the
    /// signal count only observes idleness when its bounded wait expires;
    /// the flag re-check then returns immediately — a one-off budget
    /// burn, never a hang.
    func awaitIdleJobs(timeout: TimeInterval) -> Bool {
        let deadline = ContinuousClock.now + Duration.seconds(timeout)
        while true {
            let inFlight = state.withLock { current in
                current.decodeInFlight > 0 || current.vadInFlight > 0 || current.spanInFlight > 0
            }
            if !inFlight {
                return true
            }
            let remaining = deadline - ContinuousClock.now
            if remaining <= .zero {
                return false
            }
            let components = remaining.components
            let nanoseconds = components.seconds * 1_000_000_000
                + components.attoseconds / 1_000_000_000
            _ = jobFinished.wait(timeout: .now() + .nanoseconds(Int(nanoseconds)))
        }
    }

    func finish() -> [ASREvent] {
        state.withLock { current in current.finishing = true }
        flushOpenUtterance()
        return drainInbox()
    }

    /// Latches `finishing` without draining or flushing: the caller has
    /// already waited out in-flight work (`awaitIdleJobs`) and owns the
    /// session exclusively from here. The latch fences new streaming jobs
    /// (pushes and scheduled work) while span decodes — which guard on the
    /// closed latch, not this one — keep running. The next `openStream`
    /// clears it.
    func latchFinishingForImport() {
        state.withLock { current in current.finishing = true }
    }

    /// Flushes the open utterance without ending the stream (pause). The
    /// engine is NOT latched finishing: pushes resume cleanly, and the
    /// closed-out utterance means post-resume speech starts fresh.
    func flushUtterance() -> [ASREvent] {
        flushOpenUtterance()
        return drainInbox()
    }

    /// The shared flush half of `finish()` / `flushUtterance()`: waits
    /// (bounded) for in-flight jobs, decodes the open utterance into the
    /// inbox as a final, and closes the utterance out. Callers own the
    /// latch and the inbox drain.
    private func flushOpenUtterance() {
        let drainedCleanly = awaitIdleJobs(timeout: drainTimeout)

        // Flush any open utterance synchronously — capture has already
        // stopped, so nothing new can arrive. Skip buffers with no decodable
        // speech (`hasDecodableSpeech`): VAD-confirmed speech always counts,
        // and so does loud audio the VAD has not analyzed yet — a word spoken
        // just before a pause has had no pass to rule on it.
        // Snapshot under the state mutex: `close()` nils the session there.
        let (pcm, start, end, utteranceStart, hadSpeech, sessionHandle) = state.withLock { current in
            (
                current.utterance,
                current.utteranceSpanStart,
                current.vadLastSpeechEndSample ?? (current.utteranceStartSample + current.utterance.count),
                current.utteranceStartSample,
                Self.hasDecodableSpeech(current),
                current.session
            )
        }

        // The flush decode only runs on a drained engine: a job that
        // outlived the drain still owns the session, and two concurrent
        // `transcribe` calls on one session are undefined. The hung job's
        // text is lost; everything already in the inbox still drains below.
        var decodedSnapshot = false
        if drainedCleanly, hadSpeech, let sessionHandle {
            decodedSnapshot = decodeFlushedSnapshot(
                pcm: pcm, start: start, end: end,
                utteranceStart: utteranceStart, sessionHandle: sessionHandle
            )
        }

        // Close out the utterance either way: a pause must resume with a
        // fresh utterance (the flush final covered the old one), and at
        // finish the reset is a no-op on a session that is going away. When
        // the flush decoded, capture is fenced and the whole snapshot was
        // already consumed — close all of it (through the snapshot end, not
        // a re-read of the live buffer), or the unanalyzed tail would come
        // back as the next utterance and be transcribed again. Else the VAD
        // end is the finalized span and the rest re-seeds.
        state.withLock { current in
            finalizeUtterance(
                &current,
                end: decodedSnapshot ? utteranceStart + pcm.count : end
            )
        }
    }

    /// The flush decode half of `flushOpenUtterance`, run under
    /// `prepareMutex` (the lock `close()` takes before its drain). Returns
    /// true when it ran — even when the decode failed or produced no text —
    /// so the caller closes the whole snapshot out. The handle was
    /// snapshotted before the lock, so the in-lock re-check below is what
    /// skips the flush when a close acquired the lock first and freed the
    /// session; pointer equality only guarantees the nilled-session case,
    /// and production never reopens a closed engine.
    private func decodeFlushedSnapshot(
        pcm: [Float], start: Int, end: Int,
        utteranceStart: Int, sessionHandle: OpaquePointer?
    ) -> Bool {
        prepareMutex.withLock { _ in
            // Any decode, VAD pass, or span decode that entered after
            // `flushOpenUtterance`'s drain owns a share of the session
            // now: skip the flush decode rather than run two transcribes
            // concurrently. The counter increment below (taken only from
            // zero, in this same lock scope) makes a span or streaming
            // decode entering after this point wait or stay undispatched
            // instead; each owner decrements exactly once in its defer,
            // so no completion can clobber this decode's marker.
            let flushAborted = state.withLock { current -> Bool in
                guard current.session == sessionHandle, current.spanInFlight == 0,
                      current.decodeInFlight == 0, current.vadInFlight == 0
                else {
                    return true
                }
                current.decodeInFlight += 1
                return false
            }
            guard !flushAborted else { return false }
            defer {
                state.withLock { current in current.decodeInFlight -= 1 }
                // Signal after the flag reset — as in `runDecode`: drains
                // wait on `jobFinished`, span waiters on `streamingFinished`.
                jobFinished.signal()
                streamingFinished.signal()
            }
            // The flush consumed the whole buffer: advance the processed
            // accounting (as `runDecode` does) or the poll tick would
            // republish the pre-pause backlog as latency while paused.
            state.withLock { current in
                current.processedCount = max(current.processedCount, utteranceStart + pcm.count)
            }
            if let raw = decode(pcm: pcm, session: sessionHandle) {
                let text = Self.sanitizeDecodeText(raw)
                debugLog("[asr] flush decode: \(pcm.count) samples -> \(text.isEmpty ? "no text" : "\(text.count) chars")")
                if !text.isEmpty {
                    state.withLock { current in
                        current.inbox.append(.final(
                            text: text, startSample: start, endSample: end
                        ))
                    }
                }
            }
            return true
        }
    }

    private func drainInbox() -> [ASREvent] {
        state.withLock { current -> [ASREvent] in
            let drained = current.inbox
            current.inbox = []
            return drained
        }
    }

    /// Releases the C session (and the resident model) permanently. Not part
    /// of normal teardown — sessions stay warm so restarts are instant. Used
    /// only when the resident engine owner evicts or retires it (e.g. the
    /// model file was replaced, or the app quit).
    ///
    /// A short bounded drain runs first: an in-flight decode/VAD job may
    /// still be running a C call in the runtime (a decode also holds a
    /// session snapshot past the state mutex), so freeing underneath it
    /// would be a use-after-free. On a drained engine the session is freed
    /// and `true` returned. When a job outlived the grace, the session is
    /// deliberately leaked — never freed under a running C call — and
    /// `false` returned so the caller skips further runtime teardown too
    /// (the resident owner latches its poisoned-runtime flag, so the quit-time
    /// cached-model free is skipped as well; the OS reclaims the leak at
    /// exit). A session-less engine closes vacuously clean — an expired
    /// drain still reports the leak even then, since a job may still be
    /// running in the runtime.
    @discardableResult
    func close() -> Bool {
        prepareMutex.withLock { _ in
            // Latch `finishing` and `closed` before the drain (as `finish()`
            // does for `finishing`) so no new job can be scheduled behind
            // it and no span decode can enter after this scope; the drain
            // then waits out only work already in flight. One lock scope
            // for both latches keeps the span guard's check-and-increment
            // atomic against this entry.
            state.withLock { current in
                current.finishing = true
                current.closed = true
            }
            let drained = awaitIdleJobs(timeout: closeDrainTimeout)
            let sessionHandle = state.withLock { current -> OpaquePointer? in
                let handle = current.session
                current.session = nil
                return handle
            }
            guard drained else {
                debugLog("[asr] close: a job outlived the drain — leaking the session, skipping the runtime free")
                return false
            }
            guard let sessionHandle else { return true }
            lib.closeSession(sessionHandle)
            return true
        }
    }
}
