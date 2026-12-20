import AVFoundation
import CoreMedia
import Foundation

extension FileAudioDecoder {

    // MARK: - Route setup (called from init)

    /// Everything the asset route needs after opening: the reader stack
    /// plus the anchoring first pull.
    struct AssetSetup {
        let asset: AVURLAsset
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let firstBuffer: CMSampleBuffer?
        let anchorSeconds: Double
        let ended: Bool
    }

    static func openAssetRoute(url: URL, trackIndex: Int) async throws -> AssetSetup {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.load(.tracks)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FileDecodeError.readerSetupFailed(error.localizedDescription)
        }
        let audioTracks = tracks.filter { track in track.mediaType == .audio }
        guard audioTracks.indices.contains(trackIndex) else {
            throw FileDecodeError.trackUnavailable
        }
        let opened = try openReader(asset: asset, track: audioTracks[trackIndex])
        let first: FirstBufferPull
        do {
            first = try await pullFirstBuffer(reader: opened.reader, output: opened.output)
        } catch {
            opened.reader.cancelReading()
            throw error
        }
        return AssetSetup(
            asset: asset,
            reader: opened.reader,
            output: opened.output,
            firstBuffer: first.buffer,
            anchorSeconds: first.anchorSeconds,
            ended: first.ended
        )
    }

    private static func openReader(
        asset: AVAsset, track: AVAssetTrack
    ) throws -> (reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw FileDecodeError.readerSetupFailed(error.localizedDescription)
        }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: FileProbe.readerOutputSettings
        )
        guard reader.canAdd(output) else {
            throw FileDecodeError.readerSetupFailed("track output cannot be added")
        }
        reader.add(output)
        guard reader.startReading() else {
            reader.cancelReading()
            throw FileDecodeError.readerFailed(
                "reader failed to start: "
                    + (reader.error?.localizedDescription ?? "unknown failure")
            )
        }
        return (reader, output)
    }

    /// Pulls the first reader buffer to anchor the timeline. A failed
    /// reader at this point is a setup failure; a completed reader
    /// means an empty stream.
    struct FirstBufferPull {
        let buffer: CMSampleBuffer?
        let anchorSeconds: Double
        let ended: Bool
    }

    private static func pullFirstBuffer(
        reader: AVAssetReader,
        output: AVAssetReaderTrackOutput
    ) async throws -> FirstBufferPull {
        try await FileProbe.withSamplePullPermit {
            try pullFirstBufferBlocking(reader: reader, output: output)
        }
    }

    private static func pullFirstBufferBlocking(
        reader: AVAssetReader,
        output: AVAssetReaderTrackOutput
    ) throws -> FirstBufferPull {
        if let first = output.copyNextSampleBuffer() {
            return FirstBufferPull(
                buffer: first, anchorSeconds: anchorSeconds(firstBuffer: first), ended: false
            )
        }
        if reader.status == .failed {
            reader.cancelReading()
            throw FileDecodeError.readerFailed(
                reader.error?.localizedDescription ?? "unknown reader failure"
            )
        }
        return FirstBufferPull(
            buffer: nil, anchorSeconds: anchorSeconds(firstBuffer: nil), ended: true
        )
    }

    static func openAudioFile(url: URL) throws -> AVAudioFile {
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            throw FileDecodeError.audioFileOpenFailed(error.localizedDescription)
        }
    }

    private static func anchorSeconds(firstBuffer: CMSampleBuffer?) -> Double {
        guard let firstBuffer else { return 0 }
        let presentation = CMSampleBufferGetPresentationTimeStamp(firstBuffer)
        if CMTIME_IS_VALID(presentation), !CMTIME_IS_INDEFINITE(presentation) {
            let seconds = CMTimeGetSeconds(presentation)
            if seconds.isFinite {
                return seconds
            }
        }
        return 0
    }

    // MARK: - Source pulls

    func pullConvertedSamples() async throws -> [Float] {
        switch route {
        case .asset:
            guard let buffer = try await nextReaderBuffer() else { return [] }
            do {
                let extracted = try Self.monoSamples(from: buffer)
                return try resampledMono(extracted.samples, sourceRate: extracted.sourceRate)
            } catch {
                reader?.cancelReading()
                throw error
            }
        case .audioFile:
            do {
                guard let extracted = try nextAudioFileMono() else { return [] }
                return try resampledMono(extracted.samples, sourceRate: extracted.sourceRate)
            } catch {
                audioFile?.close()
                audioFile = nil
                throw error
            }
        }
    }

    private func nextReaderBuffer() async throws -> CMSampleBuffer? {
        if let pending = pendingSampleBuffer {
            pendingSampleBuffer = nil
            return pending
        }
        guard let reader, let output = readerOutput else {
            throw FileDecodeError.readerSetupFailed("reader is not configured")
        }
        await FileProbe.samplePullGate.acquire()
        // The gate wait suspends this actor, so `cancel()` may have run
        // meanwhile: it nils the properties and ends the stream. Re-check
        // the captured reader is still the configured one before pulling,
        // and again after the release wait so a cancelled pull cannot
        // repopulate the pending samples `cancel()` just cleared.
        guard self.reader === reader, !sourceEnded else {
            await FileProbe.samplePullGate.release()
            throw CancellationError()
        }
        let pulled = output.copyNextSampleBuffer()
        await FileProbe.samplePullGate.release()
        guard self.reader === reader, !sourceEnded else {
            throw CancellationError()
        }
        if let pulled {
            return pulled
        }
        let status = reader.status
        if status == .failed || status == .cancelled {
            reader.cancelReading()
            let fallback = status == .cancelled
                ? "reader was cancelled"
                : "unknown reader failure"
            throw FileDecodeError.readerFailed(
                reader.error?.localizedDescription ?? fallback
            )
        }
        sourceEnded = true
        return nil
    }

    private func nextAudioFileMono() throws -> (samples: [Float], sourceRate: Double)? {
        guard let audioFile else {
            throw FileDecodeError.readFailed("audio file is not open")
        }
        // One reusable read buffer per decoder: the file reader fills
        // from frame zero on every read, so reuse across calls is safe
        // within this actor's serial access.
        let buffer: AVAudioPCMBuffer
        if let existing = audioFileReadBuffer {
            buffer = existing
        } else {
            guard let created = AVAudioPCMBuffer(
                pcmFormat: audioFile.processingFormat, frameCapacity: 65536
            ) else {
                throw FileDecodeError.readFailed("buffer allocation failed")
            }
            audioFileReadBuffer = created
            buffer = created
        }
        buffer.frameLength = 0
        guard audioFile.framePosition < audioFile.length else {
            sourceEnded = true
            return nil
        }
        do {
            _ = try audioFile.read(into: buffer)
        } catch {
            if audioFile.framePosition >= audioFile.length {
                sourceEnded = true
                return nil
            }
            throw FileDecodeError.readFailed(error.localizedDescription)
        }
        if buffer.frameLength == 0 {
            sourceEnded = true
            return nil
        }
        return try (Self.monoFloats(from: buffer), buffer.format.sampleRate)
    }

    // MARK: - Conversion

    /// One cached converter per source rate, mirroring the live capture
    /// resampler: rebuild only when the rate changes.
    private func converterForSourceRate(_ rate: Double) throws -> AVAudioConverter {
        if let converter, converterInputFormat?.sampleRate == rate {
            return converter
        }
        guard let inputFormat = AVAudioFormat(
                  standardFormatWithSampleRate: rate, channels: 1
              ),
              let newConverter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else {
            throw FileDecodeError.converterUnavailable
        }
        converter = newConverter
        converterInputFormat = inputFormat
        converterEnded = false
        // Cached scratch buffers are sized and formatted for the old
        // rate's converter; rebuild them with the new one.
        converterInputBuffer = nil
        converterOutputBuffer = nil
        return newConverter
    }

    private func resampledMono(_ samples: [Float], sourceRate: Double) throws -> [Float] {
        guard !samples.isEmpty else { return [] }
        guard sourceRate != AudioSpec.sampleRate else { return samples }
        let converter = try converterForSourceRate(sourceRate)
        guard let inputFormat = converterInputFormat else {
            throw FileDecodeError.converterUnavailable
        }
        let inputBuffer: AVAudioPCMBuffer
        if let existing = converterInputBuffer,
           existing.frameCapacity >= AVAudioFrameCount(samples.count)
        {
            inputBuffer = existing
        } else {
            guard let created = AVAudioPCMBuffer(
                pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)
            ) else {
                throw FileDecodeError.converterUnavailable
            }
            converterInputBuffer = created
            inputBuffer = created
        }
        guard let destination = inputBuffer.floatChannelData?[0] else {
            throw FileDecodeError.converterUnavailable
        }
        inputBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let baseAddress = source.baseAddress {
                destination.update(from: baseAddress, count: samples.count)
            }
        }
        return try drainConverter(
            converter, input: inputBuffer, endOfStream: false
        )
    }

    /// Returns the cached converter output buffer when it fits the
    /// request, allocating and caching a larger one otherwise. The
    /// drain resets `frameLength` before every pass, so reuse across
    /// calls (and across the flush) is safe within this actor.
    private func acquireOutputBuffer(
        capacity: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        if let existing = converterOutputBuffer,
           existing.frameCapacity >= capacity
        {
            return existing
        }
        guard let created = AVAudioPCMBuffer(
            pcmFormat: targetFormat, frameCapacity: capacity
        ) else {
            throw FileDecodeError.converterUnavailable
        }
        converterOutputBuffer = created
        return created
    }

    /// Flushes the converter's priming tail at end of stream. The
    /// end-of-stream input status is terminal, so this runs once.
    func flushedConverterSamples() throws -> [Float] {
        guard let converter, !converterEnded else { return [] }
        converterEnded = true
        return try drainConverter(converter, input: nil, endOfStream: true)
    }

    /// Drains the converter until it reports the input ran dry,
    /// accumulating every output frame — a converter mid-stream still
    /// holds priming backlog (`haveData`), and converting once would
    /// clip it. Bounded passes guard against a converter that reports
    /// `haveData` forever.
    ///
    /// The input block answers `.noDataNow` after its single feed (never
    /// `.endOfStream` mid-stream, which would latch the converter
    /// ended); the flush path answers `.endOfStream` instead.
    private func drainConverter(
        _ converter: AVAudioConverter,
        input: AVAudioPCMBuffer?,
        endOfStream: Bool
    ) throws -> [Float] {
        let inputCapacity: AVAudioFrameCount = {
            guard let input else { return 4096 }
            let ratio = targetFormat.sampleRate / max(input.format.sampleRate, 1)
            return AVAudioFrameCount(Double(input.frameLength) * ratio)
                + AVAudioFrameCount(input.frameLength) + 32
        }()
        let outputBuffer = try acquireOutputBuffer(capacity: max(inputCapacity, 1024))

        var collected: [Float] = []
        var fedInput = false
        var status: AVAudioConverterOutputStatus = .haveData
        var passes = 0
        repeat {
            passes += 1
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
                if endOfStream {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if fedInput {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                fedInput = true
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, conversionError == nil else {
                throw FileDecodeError.converterFailed(
                    conversionError?.localizedDescription ?? "conversion failed"
                )
            }
            if let channelData = outputBuffer.floatChannelData?[0],
               outputBuffer.frameLength > 0
            {
                collected.append(
                    contentsOf: UnsafeBufferPointer(
                        start: channelData, count: Int(outputBuffer.frameLength)
                    )
                )
            }
        } while status == .haveData && passes < 128
        return collected
    }
}
