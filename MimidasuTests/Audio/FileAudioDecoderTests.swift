import AVFoundation
import Foundation
@testable import Mimidasu
import Testing

/// Direct assertions for `FileAudioDecoder`: chunk shapes, sample
/// totals against the probed duration, and the hand-out counters.
@Suite("FileAudioDecoder", Tier2Trait())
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
        guard case .asset = route else {
            #expect(Bool(false), "expected the asset route, got \(route)")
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

    @Test("the forced audio-file route downmixes and resamples stereo 48 kHz audio")
    func stereo48kAudioFileRouteDownmixesAndResamples() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stereo48.wav")
        try writeStereo48kMarkerWAV(url: url)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, _) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }

        let decoder = try await FileAudioDecoder(
            url: url, probe: probeResult, route: .audioFile
        )
        let collected = try await drainDecoder(decoder, maxSamples: 1600)

        // 24000 frames at 48 kHz downmix to a 0.4 mono level and
        // resample to exactly 8000 samples at 16 kHz once the converter
        // flush tail lands; dropping even a few tail frames changes
        // the total.
        #expect(collected.count == 8000)
        #expect(collected.allSatisfy { sample in sample.isFinite })
        // Left 0.6 and right 0.2 average to a 0.4 mono level over the
        // active first 0.4 s.
        let active = collected.prefix(5000)
        let activeMean = active.reduce(Float(0)) { partial, sample in partial + sample }
            / Float(active.count)
        #expect(
            abs(activeMean - 0.4) < 0.02,
            "active mono mean \(activeMean) should sit near 0.4"
        )
        // The last 0.1 s is silence: an end marker that must stay quiet
        // through the resampled flush tail.
        let tail = collected.suffix(800)
        let tailMean = tail.reduce(Float(0)) { partial, sample in partial + sample }
            / Float(tail.count)
        #expect(
            abs(tailMean) < 0.02,
            "tail mean \(tailMean) should sit near 0"
        )
        #expect(await decoder.totalSamplesDecoded == collected.count)
    }

    @Test("the asset route decodes a non-16 kHz stereo WAV")
    func stereo48kAssetRouteDecodes() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stereo48-asset.wav")
        try writeStereo48kMarkerWAV(url: url)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, route) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }
        guard case let .asset(trackIndex) = route else {
            #expect(Bool(false), "expected the asset route for WAV, got \(route)")
            return
        }

        let decoder = try await FileAudioDecoder(
            url: url, probe: probeResult, route: .asset(trackIndex: trackIndex)
        )
        let collected = try await drainDecoder(decoder, maxSamples: 1600)

        // The reader converts the 48 kHz stereo source to 16 kHz mono;
        // the half-second length survives and the end marker stays
        // silent after resampling.
        #expect(abs(collected.count - 8000) <= 320)
        #expect(collected.allSatisfy { sample in sample.isFinite })
        let active = collected.prefix(4000)
        let activeMean = active.reduce(Float(0)) { partial, sample in partial + sample }
            / Float(active.count)
        #expect(
            abs(activeMean) > 0.2,
            "active mean \(activeMean) should carry the stereo mix"
        )
        let tail = collected.suffix(800)
        let tailMean = tail.reduce(Float(0)) { partial, sample in partial + sample }
            / Float(tail.count)
        #expect(
            abs(tailMean) < 0.02,
            "tail mean \(tailMean) should sit near 0"
        )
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

    /// Writes a half-second 48 kHz stereo float32 WAV through the
    /// audio-file writer: the first 0.4 s carries left 0.6 and right
    /// 0.2 (a 0.4 mono average), and the final 0.1 s is silence as an
    /// end marker.
    private func writeStereo48kMarkerWAV(url: URL) throws {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: 48000, channels: 2
        ) else {
            #expect(Bool(false), "stereo format unavailable")
            return
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        guard let buffer = AVAudioPCMBuffer(
                  pcmFormat: format, frameCapacity: 24000
              ), let left = buffer.floatChannelData?[0],
              let right = buffer.floatChannelData?[1] else
        {
            #expect(Bool(false), "stereo buffer unavailable")
            return
        }
        buffer.frameLength = 24000
        for frame in 0 ..< 24000 {
            let active = frame < 19200
            left[frame] = active ? 0.6 : 0.0
            right[frame] = active ? 0.2 : 0.0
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

/// Decoder teardown: an explicit cancel ends the stream immediately on
/// both routes, is idempotent, and hands out no further samples.
@Suite("FileAudioDecoderTeardown", Tier2Trait())
struct FileAudioDecoderTeardownTests {

    @Test("cancelling mid-stream stops further chunks on both routes and is idempotent")
    func cancelStopsFurtherChunks() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)
        guard case let .ready(probeResult, probedRoute) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }
        var routes: [FileRoute] = [.audioFile]
        if case let .asset(trackIndex) = probedRoute {
            routes.insert(.asset(trackIndex: trackIndex), at: 0)
        }

        for route in routes {
            let decoder = try await FileAudioDecoder(
                url: url, probe: probeResult, route: route
            )
            guard let first = try await decoder.nextChunk(maxSamples: 1600) else {
                #expect(Bool(false), "expected a first chunk on \(route)")
                continue
            }
            #expect(!first.isEmpty)
            let handedOut = await decoder.totalSamplesDecoded
            #expect(handedOut == first.count)

            await decoder.cancel()
            await decoder.cancel()

            let afterCancel = try await decoder.nextChunk(maxSamples: 1600)
            #expect(afterCancel == nil)
            #expect(await decoder.totalSamplesDecoded == handedOut)
        }
    }

    @Test("cancelling before any pull leaves the decoder empty and ended")
    func cancelBeforeAnyPull() async throws {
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

        await decoder.cancel()
        await decoder.cancel()

        let afterCancel = try await decoder.nextChunk(maxSamples: 1600)
        #expect(afterCancel == nil)
        #expect(await decoder.totalSamplesDecoded == 0)
    }
}
