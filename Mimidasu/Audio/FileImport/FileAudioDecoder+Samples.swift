import AVFoundation
import CoreMedia
import Foundation

extension FileAudioDecoder {

    // MARK: - Reader buffer extraction

    /// Extracts mono float samples from a reader buffer by reading its
    /// actual stream description: linear PCM only, any bit depth,
    /// interleaved or planar, averaged across channels. The bytes are
    /// assembled little-endian explicitly, so alignment and host order
    /// never matter.
    static func monoSamples(
        from sample: CMSampleBuffer
    ) throws -> (samples: [Float], sourceRate: Double) {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(
                  description
              )
        else {
            throw FileDecodeError.unsupportedSampleFormat
        }
        let format = streamDescription.pointee
        guard format.mFormatID == kAudioFormatLinearPCM else {
            throw FileDecodeError.unsupportedSampleFormat
        }
        let frames = CMSampleBufferGetNumSamples(sample)
        let sourceRate = format.mSampleRate
        guard frames > 0 else { return ([], sourceRate) }

        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bitsPerSample = Int(format.mBitsPerChannel)
        guard isSupportedLayout(isFloat: isFloat, bitsPerSample: bitsPerSample) else {
            throw FileDecodeError.unsupportedSampleFormat
        }
        let channels = max(1, Int(format.mChannelsPerFrame))
        if let fastSamples = float32MonoSamples(
            from: sample, frames: frames, isFloat: isFloat,
            bitsPerSample: bitsPerSample, channels: channels
        ) {
            return (fastSamples, sourceRate)
        }
        let bytes = try copySampleBytes(from: sample)
        let bytesPerSample = bitsPerSample / 8
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var samples = [Float](repeating: 0, count: frames)
        for frame in 0 ..< frames {
            var sum: Float = 0
            for channel in 0 ..< channels {
                let sampleIndex = planar ? channel * frames + frame : frame * channels + channel
                let offset = sampleIndex * bytesPerSample
                guard offset + bytesPerSample <= bytes.count else { continue }
                sum += rawSample(
                    in: bytes, at: offset, isFloat: isFloat, bitsPerSample: bitsPerSample
                )
            }
            samples[frame] = channels > 1 ? sum / Float(channels) : sum
        }
        return (samples, sourceRate)
    }

    /// Fast path for float32 mono buffers: the block buffer's bytes are
    /// already native float samples (a single channel plane, interleaved
    /// or planar alike), so they copy straight into a `[Float]`. Only
    /// when the payload is exactly one float per frame; anything else
    /// falls back to the byte-assembly path.
    private static func float32MonoSamples(
        from sample: CMSampleBuffer,
        frames: Int,
        isFloat: Bool,
        bitsPerSample: Int,
        channels: Int
    ) -> [Float]? {
        guard isFloat, bitsPerSample == 32, channels == 1,
              let dataBuffer = CMSampleBufferGetDataBuffer(sample),
              CMBlockBufferGetDataLength(dataBuffer) == frames * MemoryLayout<Float>.size
        else { return nil }
        var samples = [Float](repeating: 0, count: frames)
        let copyStatus = samples.withUnsafeMutableBufferPointer { destination -> OSStatus in
            guard let baseAddress = destination.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(
                dataBuffer, atOffset: 0,
                dataLength: frames * MemoryLayout<Float>.size,
                destination: baseAddress
            )
        }
        guard copyStatus == noErr else { return nil }
        return samples
    }

    /// Copies a sample buffer's payload bytes out of its block buffer.
    private static func copySampleBytes(from sample: CMSampleBuffer) throws -> [UInt8] {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sample) else {
            throw FileDecodeError.unsupportedSampleFormat
        }
        let byteCount = CMBlockBufferGetDataLength(dataBuffer)
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let copyStatus = bytes.withUnsafeMutableBufferPointer { destination -> OSStatus in
            guard let baseAddress = destination.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(
                dataBuffer, atOffset: 0, dataLength: byteCount, destination: baseAddress
            )
        }
        guard copyStatus == noErr else {
            throw FileDecodeError.unsupportedSampleFormat
        }
        return bytes
    }

    private static func isSupportedLayout(isFloat: Bool, bitsPerSample: Int) -> Bool {
        if isFloat {
            return bitsPerSample == 32 || bitsPerSample == 64
        }
        return bitsPerSample == 8 || bitsPerSample == 16 || bitsPerSample == 32
    }

    private static func rawSample(
        in bytes: [UInt8], at offset: Int, isFloat: Bool, bitsPerSample: Int
    ) -> Float {
        if isFloat {
            if bitsPerSample == 64 {
                var bits: UInt64 = 0
                for index in 0 ..< 8 {
                    bits |= UInt64(bytes[offset + index]) << UInt64(index * 8)
                }
                return Float(Double(bitPattern: bits))
            }
            return Float(bitPattern: littleEndian32(in: bytes, at: offset))
        }
        switch bitsPerSample {
        case 8:
            return Float(Int8(bitPattern: bytes[offset])) / 128
        case 16:
            let bits = UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
            return Float(Int16(bitPattern: bits)) / 32768
        default:
            return Float(Int32(bitPattern: littleEndian32(in: bytes, at: offset)))
                / 2_147_483_648
        }
    }

    private static func littleEndian32(in bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    // MARK: - Audio-file buffer extraction

    /// Averages an audio-file buffer to mono floats across the integer
    /// and float layouts the file reader can hand back.
    static func monoFloats(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return [] }
        let valueAt = try channelValueReader(buffer)
        return averageDownmix(frames: frames, channels: channels, valueAt: valueAt)
    }

    /// Per-channel sample access for one buffer format, scaled to
    /// float. Throws for formats outside the supported layouts.
    private static func channelValueReader(
        _ buffer: AVAudioPCMBuffer
    ) throws -> (Int, Int) -> Float {
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channelData = buffer.floatChannelData else {
                throw FileDecodeError.unsupportedSampleFormat
            }
            return { channel, frame in channelData[channel][frame] }
        case .pcmFormatInt16:
            guard let channelData = buffer.int16ChannelData else {
                throw FileDecodeError.unsupportedSampleFormat
            }
            return { channel, frame in Float(channelData[channel][frame]) / 32768 }
        case .pcmFormatInt32:
            guard let channelData = buffer.int32ChannelData else {
                throw FileDecodeError.unsupportedSampleFormat
            }
            return { channel, frame in
                Float(channelData[channel][frame]) / 2_147_483_648
            }
        default:
            throw FileDecodeError.unsupportedSampleFormat
        }
    }

    /// Averages every channel of a frame into one mono sample.
    private static func averageDownmix(
        frames: Int,
        channels: Int,
        valueAt: (Int, Int) -> Float
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: frames)
        for frame in 0 ..< frames {
            var sum: Float = 0
            for channel in 0 ..< channels {
                sum += valueAt(channel, frame)
            }
            samples[frame] = channels > 1 ? sum / Float(channels) : sum
        }
        return samples
    }
}
