import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Window-edge carry and minimum-energy split cases of the import
/// producer: a span held at a window edge decodes whole, and over-cap
/// pieces split at the quietest frame near the cap point. Fixtures live
/// in `FileImportJobFixtures`.
@MainActor
@Suite("FileImportJob window carry", Tier2Trait())
struct FileImportJobWindowCarryTests {

    @Test("a span reaching the window edge is carried whole into the next window")
    func windowEdgeSpanCarriesWhole() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spans = [(startS: 0, endS: 10)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 120
            state.samplesPerChunk = 16000
            state.sampleValuesByServe = Dictionary(
                uniqueKeysWithValues: (61 ... 120).map { serve in (serve, Float(0.2)) }
            )
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 1, "the held span decoded once, whole, in the second window")
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 1)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.first?.sentence.endS == 56.5)
    }

    @Test("a span held at the last full window still decodes from the carry alone at end of stream")
    func heldSpanFlushesAtEOF() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spans = [(startS: 0, endS: 5)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 60
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 1, "the carry alone decoded once at end of stream")
        #expect(asr.vadCalls == 2)
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 1)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.first?.sentence.endS == 56.5)
    }

    @Test("over-cap pieces split at the quietest frame near the cap point")
    func overCapPiecesSplitAtMinimumEnergy() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 30)]
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()])
            ]
        }
        let decoder = FileImportFakeDecoder()
        // Serve 12 is the silent second at 11...12 s: the first split
        // lands on its first frame instead of the bare cap point, and the
        // evenly loud remainder splits at its search window's first frame.
        decoder.configure { state in
            state.chunkCount = 30
            state.customChunksByServe = [12: Array(repeating: Float(0), count: 16000)]
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case .completed = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodedCounts == [11 * 16000, 11 * 16000, 8 * 16000])
    }

    @Test("a held span below the silence floor still settles at the final window")
    func quietCarrySettlesAtFinalWindow() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 5, endS: 10), (startS: 55, endS: 60)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        // Only serves 1...10 sit above the silence floor; the held span
        // (serves 56...60) and the whole tail window ride at half the
        // floor, so the final buffer never passes the loud gate and the
        // VAD is never consulted again.
        decoder.configure { state in
            state.chunkCount = 70
            state.sampleValue = AudioLevels.silenceFloorRMS / 2
            state.sampleValuesByServe = Dictionary(
                uniqueKeysWithValues: (1 ... 10).map { serve in (serve, Float(0.1)) }
            )
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 2, "the loud span and the settled quiet carry each decoded")
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 2)
        #expect(entries.first?.sentence.startS == 5.5)
        #expect(entries.last?.sentence.startS == 55.5)
        #expect(entries.last?.sentence.endS == 56.5)
    }

    @Test("an empty VAD verdict over held audio settles the carry at once")
    func emptyVADSettlesHeldCarry() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spans = []
                    }
                } else if asr.vadCalls == 3 {
                    asr.configure { current in
                        current.spans = [(startS: 0, endS: 8)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 180
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 2, "the settled carry and the plain third window each decoded")
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 2)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.first?.sentence.endS == 56.5)
        #expect(entries.last?.sentence.startS == 120.5)
        #expect(entries.last?.sentence.endS == 121.5)
    }

    @Test("a silent window settles held audio at once instead of holding it on")
    func silentWindowSettlesHeldCarryImmediately() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 5, endS: 10), (startS: 55, endS: 60)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        // Only serves 1...10 sit above the silence floor: window one is
        // loud and holds its quiet tail span, window two is wholly below
        // the floor and must settle that span on the spot — the silent
        // gate means the VAD is never consulted again.
        decoder.configure { state in
            state.chunkCount = 130
            state.sampleValue = AudioLevels.silenceFloorRMS / 2
            state.sampleValuesByServe = Dictionary(
                uniqueKeysWithValues: (1 ... 10).map { serve in (serve, Float(0.1)) }
            )
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 2, "the loud span and the immediately settled carry each decoded")
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 2)
        #expect(entries.first?.sentence.startS == 5.5)
        #expect(entries.last?.sentence.startS == 55.5)
        #expect(entries.last?.sentence.endS == 56.5)
    }

    @Test("re-VAD starting inside the held prefix grows back over it")
    func carryHeadCoveredWhenReVADStartsInsideCarry() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spans = [(startS: 3, endS: 10)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 120
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 1)
        #expect(asr.decodedCounts == [10 * 16000], "the span grew back over the held prefix")
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 1)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.first?.sentence.endS == 56.5)
    }

    @Test("an over-cap quiet settle splits at the cap search window")
    func quietCarrySettleSplitsOverCap() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 5, endS: 10), (startS: 47, endS: 60)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        // Only serves 1...10 sit above the silence floor; the 13 s held
        // span is quiet and settles at the final window through the
        // piece cap: search [11, 12] over evenly quiet frames splits at
        // the first frame, 11.0 s.
        decoder.configure { state in
            state.chunkCount = 70
            state.sampleValue = AudioLevels.silenceFloorRMS / 2
            state.sampleValuesByServe = Dictionary(
                uniqueKeysWithValues: (1 ... 10).map { serve in (serve, Float(0.1)) }
            )
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(
            asr.decodedCounts == [5 * 16000, 11 * 16000, 2 * 16000],
            "the 13 s settle split at the 11 s frame"
        )
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 3)
        #expect(entries.first?.sentence.startS == 5.5)
        #expect(entries.dropFirst().first?.sentence.startS == 47.5)
        #expect(entries.last?.sentence.startS == 58.5)
        #expect(entries.last?.sentence.endS == 59.5)
    }
}

/// Carry edge cases split from the window-carry suite at the
/// type-body-length gate: carry coverage boundaries and the
/// VAD-absent degradation over held audio.
@MainActor
@Suite("FileImportJob carry edges", Tier2Trait())
struct FileImportJobCarryEdgeTests {
    @Test("re-VAD ending inside the held prefix stretches back over the held tail")
    func carryTailCoveredWhenReVADEndsInsideCarry() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spans = [(startS: 2, endS: 4), (startS: 30, endS: 40)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 120
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 2)
        #expect(asr.decodedCounts == [5 * 16000, 10 * 16000])
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 2)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.first?.sentence.endS == 56.5)
        #expect(entries.last?.sentence.startS == 85.5)
        #expect(entries.last?.sentence.endS == 86.5)
    }

    @Test("re-VAD starting after the held prefix prepends the held span")
    func carryPrependedWhenReVADStartsAfterCarry() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)]),
                .success([FileImportJobFixtures.segment("…について話しています", 50, 150)])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spans = [(startS: 8, endS: 20)]
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 120
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 2)
        #expect(asr.decodedCounts == [5 * 16000, 12 * 16000])
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 2)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.first?.sentence.endS == 56.5)
        #expect(entries.last?.sentence.startS == 63.5)
        #expect(entries.last?.sentence.endS == 64.5)
    }

    @Test("VAD absence decodes held carry once inside the forced pieces")
    func vadAbsentDecodesHeldCarryOnce() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.decodeResults = [
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()]),
                .success([FileImportJobFixtures.jaSegment()])
            ]
            state.onVAD = {
                if asr.vadCalls == 1 {
                    asr.configure { current in
                        current.spans = [(startS: 55, endS: 60)]
                    }
                } else if asr.vadCalls == 2 {
                    asr.configure { current in
                        current.spansError = .vadUnavailable("no vad")
                    }
                }
            }
        }
        let decoder = FileImportFakeDecoder()
        decoder.configure { state in
            state.chunkCount = 120
        }
        let harness = FileImportJobFixtures.makeHarness(asr: asr, decoder: decoder)

        await FileImportJobFixtures.pressAndProceed(harness)

        #expect(await pollUntil(timeout: resultTimeout) { harness.recorder.terminals.count == 1 })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected completed, got \(harness.recorder.terminals)")
            return
        }
        #expect(asr.decodeCalls == 6, "the held carry decoded once, inside the forced pieces")
        #expect(asr.decodedCounts == [11 * 16000, 11 * 16000, 11 * 16000, 11 * 16000, 11 * 16000, 10 * 16000])
        let entries = FileImportJobFixtures.storedEntries(harness, id: sessionID)
        #expect(entries.count == 6)
        #expect(entries.first?.sentence.startS == 55.5)
        #expect(entries.last?.sentence.startS == 110.5)
        #expect(entries.last?.sentence.endS == 111.5)
    }
}
