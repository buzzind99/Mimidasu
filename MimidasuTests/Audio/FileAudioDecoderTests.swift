import AVFoundation
import Foundation
@testable import Mimidasu
import Testing

/// Direct assertions for `FileAudioDecoder`: chunk shapes, sample
/// totals against the probed duration, and the hand-out counters.
@Suite("FileAudioDecoder")
struct FileAudioDecoderTests {

    @Test("the asset route decodes a tone WAV to finite 16 kHz mono samples")
    func assetRouteDecodesToneWAV() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, route) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }

        let decoder = try await FileAudioDecoder(url: url, probe: probeResult, route: route)
        let collected = try await drainDecoder(decoder, maxSamples: 1600)

        // Half a second at 16 kHz: exact apart from codec priming slack.
        #expect(abs(collected.count - 8000) <= 320)
        #expect(collected.allSatisfy { sample in sample.isFinite })
        #expect(await decoder.totalSamplesDecoded == collected.count)
        let anchor = await decoder.startOffsetSeconds
        #expect(anchor.isFinite && anchor >= 0 && anchor < 1)
    }

    @Test("the audio-file route decodes the same WAV standalone")
    func audioFileRouteDecodesWAV() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, _) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }

        let decoder = try await FileAudioDecoder(
            url: url, probe: probeResult, route: .audioFile
        )
        let collected = try await drainDecoder(decoder, maxSamples: 1600)

        #expect(abs(collected.count - 8000) <= 320)
        #expect(collected.allSatisfy { sample in sample.isFinite })
        #expect(await decoder.totalSamplesDecoded == collected.count)
        #expect(await decoder.startOffsetSeconds == 0)
        // Past the end the decoder keeps answering nil, never empty.
        let pastEnd = try await decoder.nextChunk(maxSamples: 1600)
        #expect(pastEnd == nil)
    }

    @Test("chunks never exceed the requested size and are never empty")
    func chunkShapesHold() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, route) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }
        let decoder = try await FileAudioDecoder(url: url, probe: probeResult, route: route)

        var chunkCount = 0
        while let chunk = try await decoder.nextChunk(maxSamples: 1000) {
            chunkCount += 1
            #expect(!chunk.isEmpty)
            #expect(chunk.count <= 1000)
        }
        #expect(chunkCount >= 7)
    }

    @Test("a generated float32 WAV decodes with the tone intact")
    func float32WAVDecodes() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone-float.wav")
        try writeFloat32ToneWAV(url: url)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, route) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }
        #expect(probeResult.sourceExt == "wav")

        let decoder = try await FileAudioDecoder(url: url, probe: probeResult, route: route)
        let collected = try await drainDecoder(decoder, maxSamples: 1600)

        // Same half-second of tone as the PCM16 fixture: the float
        // source must land the same count with its amplitude intact,
        // which is what the float32 fast path guarantees.
        #expect(abs(collected.count - 8000) <= 320)
        #expect(collected.allSatisfy { sample in sample.isFinite })
        let peak = collected.map { sample in abs(sample) }.max() ?? 0
        #expect(peak > 0.2, "tone peak \(peak) should survive the decode")
        #expect(await decoder.totalSamplesDecoded == collected.count)
    }

    /// Writes a half-second 16 kHz mono float32 tone WAV through the
    /// audio-file writer.
    private func writeFloat32ToneWAV(url: URL) throws {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: 16000, channels: 1
        ) else {
            #expect(Bool(false), "standard format unavailable")
            return
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: 8000
        ), let channel = buffer.floatChannelData?[0] else {
            #expect(Bool(false), "tone buffer unavailable")
            return
        }
        buffer.frameLength = 8000
        for frame in 0 ..< 8000 {
            channel[frame] = Float(
                0.4 * sin(2 * Double.pi * 440 * Double(frame) / 16000)
            )
        }
        try file.write(from: buffer)
        file.close()
    }

    /// Collects every chunk until the decoder reports the end.
    private func drainDecoder(
        _ decoder: FileAudioDecoder, maxSamples: Int
    ) async throws -> [Float] {
        var collected: [Float] = []
        while let chunk = try await decoder.nextChunk(maxSamples: maxSamples) {
            #expect(!chunk.isEmpty)
            #expect(chunk.count <= maxSamples)
            collected.append(contentsOf: chunk)
        }
        return collected
    }
}
