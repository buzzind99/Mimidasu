import Foundation

extension FileImportJob {
    /// Over-cap split tuning: 50 ms energy frames, scanned over a
    /// one-second half-width window around the cap point, each side of the
    /// cut kept at least one second long.
    private nonisolated static let frameSamples = 800
    private nonisolated static let searchHalfWidthS = 1.0
    private nonisolated static let minSideS = 1.0

    struct Piece {
        var startS: Double
        var endS: Double
    }

    /// One buffer's piece plan: what to decode, what to hold back for the
    /// next window, and whether the plan came from the forced-piece
    /// degradation.
    struct WindowPlan {
        var pieces: [Piece]
        var carryNext: [Float]
        var vadAbsent: Bool
    }

    // MARK: - Piece arithmetic

    /// One buffer's piece plan: the loud gate, the VAD pass with its
    /// edge hold-back, or the forced-piece degradation when VAD is
    /// unavailable. `heldCarry` is the audio the previous window held
    /// back and opens the buffer: a window that cannot place it (the
    /// silent gate, an empty VAD verdict) settles it on its own rather
    /// than holding it through a discarded window; every other path
    /// decodes it inside the pieces or replaces it with the new tail.
    nonisolated static func windowPieces(
        engine: any FileImportASR, buffer: [Float], isFinal: Bool, heldCarry: [Float]
    ) -> WindowPlan {
        let bufferDurationS = Double(buffer.count) / 16000
        if !Self.hasLoudSlice(buffer) {
            // A buffer whose every second sits at the silence floor cannot
            // carry speech: skip the VAD pass entirely. Audio held from
            // the previous window never survives a discarded window —
            // its origin would drift and splice onto later audio — so
            // settle it now, on its own. vadAbsent stays false so the
            // decode loop's loud pre-gate cannot skip the quiet audio.
            if !heldCarry.isEmpty {
                let heldDurationS = Double(heldCarry.count) / 16000
                let pieces = Self.pieces(
                    fromSpans: [(startS: 0, endS: heldDurationS)],
                    bufferDurationS: bufferDurationS, buffer: buffer
                )
                return WindowPlan(pieces: pieces, carryNext: [], vadAbsent: false)
            }
            return WindowPlan(pieces: [], carryNext: [], vadAbsent: false)
        }
        do {
            var spans = try engine.vadSpans(pcm: buffer)
            if spans.isEmpty, !heldCarry.isEmpty {
                // The VAD heard nothing in a buffer that opens with held
                // speech: trust the earlier verdict over this one, and
                // settle the held audio now rather than holding it
                // through a discarded window.
                let heldDurationS = Double(heldCarry.count) / 16000
                let pieces = Self.pieces(
                    fromSpans: [(startS: 0, endS: heldDurationS)],
                    bufferDurationS: bufferDurationS, buffer: buffer
                )
                return WindowPlan(pieces: pieces, carryNext: [], vadAbsent: false)
            }
            if !heldCarry.isEmpty, !spans.isEmpty {
                // The held prefix is speech the previous VAD pass
                // already judged: re-VAD jitter must not shave it, so
                // coverage grows back over all of it — the first span
                // stretches to the held end (never into the next span)
                // when it overlaps the prefix, or the held span itself
                // stands at the front when this pass starts at or
                // after it.
                let heldS = Double(heldCarry.count) / 16000
                if spans[0].startS < heldS {
                    let boundS = spans.count > 1 ? spans[1].startS : bufferDurationS
                    spans[0] = (startS: 0, endS: max(spans[0].endS, min(heldS, boundS)))
                } else if spans[0].startS >= heldS {
                    spans.insert((startS: 0, endS: heldS), at: 0)
                }
            }
            var readySpans = spans
            var carryNext: [Float] = []
            if !isFinal, let tailSpan = spans.last,
               tailSpan.endS >= bufferDurationS - 0.01
            {
                // The last span runs into the buffer's edge: the window
                // may have cut its sentence in half, so hold the span's
                // audio back whole for the next window. A span longer
                // than the carry cap cannot be held and decodes ready.
                let tailStartSample = min(
                    buffer.count,
                    max(0, Int((tailSpan.startS * 16000).rounded()))
                )
                if buffer.count - tailStartSample <= Self.carryCapSamples {
                    readySpans = Array(spans.dropLast())
                    carryNext = Array(buffer[tailStartSample ..< buffer.count])
                }
            }
            let pieces = Self.pieces(
                fromSpans: readySpans, bufferDurationS: bufferDurationS, buffer: buffer
            )
            return WindowPlan(pieces: pieces, carryNext: carryNext, vadAbsent: false)
        } catch {
            // The forced pieces decode the whole buffer, carry audio
            // included, so nothing is held back.
            let pieces = Self.pieces(
                fromSpans: [(startS: 0, endS: bufferDurationS)],
                bufferDurationS: bufferDurationS, buffer: buffer
            )
            return WindowPlan(pieces: pieces, carryNext: [], vadAbsent: true)
        }
    }

    /// Whether any one-second slice of the buffer rises above the silence
    /// floor. A whole-buffer RMS average would dilute a short quiet
    /// utterance under the floor and skip its decode, so both the window
    /// gate and the forced-piece pre-gate read the peak slice instead —
    /// same total multiply-adds, early exit on the first loud slice.
    nonisolated static func hasLoudSlice(_ buffer: [Float]) -> Bool {
        let sliceSamples = 16000
        var start = 0
        while start < buffer.count {
            let end = min(buffer.count, start + sliceSamples)
            var energy: Float = 0
            for sample in buffer[start ..< end] {
                energy += sample * sample
            }
            let rms = (energy / Float(end - start)).squareRoot()
            if rms > AudioLevels.silenceFloorRMS {
                return true
            }
            start = end
        }
        return false
    }

    /// Clamps spans to the buffer and splits each over the piece cap into
    /// sequential pieces from the span's start. An over-cap remainder
    /// splits at its quietest frame near the cap point (see
    /// `minEnergySplitS`), so a forced cut lands in the nearest pause
    /// rather than mid-word. Invalid spans drop out.
    private nonisolated static func pieces(
        fromSpans spans: [(startS: Double, endS: Double)],
        bufferDurationS: Double, buffer: [Float]
    ) -> [Piece] {
        let capS = Double(pieceCapSamples) / 16000
        var output: [Piece] = []
        for span in spans {
            var start = max(0, span.startS)
            let end = min(bufferDurationS, span.endS)
            guard end > start else { continue }
            while end - start > capS {
                let splitS = minEnergySplitS(
                    startS: start, endS: end, capS: capS, buffer: buffer
                )
                output.append(Piece(startS: start, endS: splitS))
                start = splitS
            }
            output.append(Piece(startS: start, endS: end))
        }
        return output
    }

    /// The split point for one over-cap remainder: the first frame start
    /// of minimum RMS inside a one-second half-width search window around
    /// the cap point, kept at least a second from both ends. A search
    /// range holding no whole frame falls back to the cap point itself.
    private nonisolated static func minEnergySplitS(
        startS: Double, endS: Double, capS: Double, buffer: [Float]
    ) -> Double {
        let capPointS = startS + capS
        let searchLowS = max(capPointS - searchHalfWidthS, startS + minSideS)
        let searchHighS = min(capPointS + searchHalfWidthS, endS - minSideS)
        let lowSample = Int((searchLowS * 16000).rounded())
        let highSample = min(buffer.count, Int((searchHighS * 16000).rounded()))
        var bestSample: Int?
        var bestRMS: Float = 0
        var frameStart = lowSample
        while frameStart + frameSamples <= highSample {
            var energy: Float = 0
            for sample in buffer[frameStart ..< frameStart + frameSamples] {
                energy += sample * sample
            }
            let rms = (energy / Float(frameSamples)).squareRoot()
            if bestSample == nil || rms < bestRMS {
                bestSample = frameStart
                bestRMS = rms
            }
            frameStart += frameSamples
        }
        guard let bestSample else { return capPointS }
        return Double(bestSample) / 16000
    }

    nonisolated static func slice(_ buffer: [Float], _ piece: Piece) -> [Float] {
        let start = min(buffer.count, max(0, Int((piece.startS * 16000).rounded())))
        let end = min(buffer.count, max(start, Int((piece.endS * 16000).rounded())))
        guard end > start else { return [] }
        return Array(buffer[start ..< end])
    }
}
