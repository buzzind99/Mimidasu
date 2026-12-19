import AVFoundation
import CoreMedia
import Foundation

extension FileAudioDecoder {

    // MARK: - Reader buffer extraction

    /// Declared sample layout facts shared by the extraction paths.
    private struct SampleLayout {
        let isFloat: Bool
        let bitsPerSample: Int
        let channels: Int
        let isBigEndian: Bool
        let isSignedInteger: Bool
    }

    /// Byte strides for the byte-assembly path. Interleaved stride is
    /// the declared bytes per frame; planar stride is the declared
    /// bytes per sample within each plane. Packed sizes stand in when
    /// the description declares none.
    private struct SampleStrides {
        let bytesPerSample: Int
        let interleavedFrameStride: Int
        let planarSampleStride: Int
        let channelStride: Int

        init(layout: SampleLayout, declaredFrameBytes: Int) {
            let packed = layout.bitsPerSample / 8
            bytesPerSample = packed
            interleavedFrameStride = declaredFrameBytes > 0
                ? declaredFrameBytes
                : packed * layout.channels
            planarSampleStride = declaredFrameBytes > 0
                ? max(declaredFrameBytes, packed)
                : packed
            channelStride = declaredFrameBytes > 0
                ? max(packed, declaredFrameBytes / layout.channels)
                : packed
        }
    }

    /// Extracts mono float samples from a reader buffer by reading its
    /// actual stream description: linear PCM float32/64 or 8/16/24/32-bit
    /// integer, signed or unsigned and little- or big-endian as declared,
    /// interleaved or planar, averaged across channels. The declared
    /// frame stride is honoured so padded per-sample storage reads
    /// correctly; bytes are assembled explicitly, so alignment never
    /// matters.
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

        let layout = SampleLayout(
            isFloat: format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            bitsPerSample: Int(format.mBitsPerChannel),
            channels: max(1, Int(format.mChannelsPerFrame)),
            isBigEndian: format.mFormatFlags & kAudioFormatFlagIsBigEndian != 0,
            isSignedInteger: format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        )
        guard isSupportedLayout(
            isFloat: layout.isFloat, bitsPerSample: layout.bitsPerSample
        ) else {
            throw FileDecodeError.unsupportedSampleFormat
        }
        if let fastSamples = float32MonoSamples(
            from: sample, frames: frames, layout: layout
        ) {
            return (fastSamples, sourceRate)
        }
        let bytes = try copySampleBytes(from: sample)
        let strides = SampleStrides(
            layout: layout, declaredFrameBytes: Int(format.mBytesPerFrame)
        )
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let samples = byteAssembledMonoSamples(
            bytes: bytes, frames: frames, layout: layout, strides: strides,
            isPlanar: planar
        )
        return (samples, sourceRate)
    }

    /// Byte-assembly extraction: reads each frame's channels at the
    /// declared strides and averages them to mono.
    private static func byteAssembledMonoSamples(
        bytes: [UInt8], frames: Int, layout: SampleLayout,
        strides: SampleStrides, isPlanar: Bool
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: frames)
        for frame in 0 ..< frames {
            var sum: Float = 0
            for channel in 0 ..< layout.channels {
                let offset = isPlanar
                    ? (channel * frames + frame) * strides.planarSampleStride
                    : frame * strides.interleavedFrameStride
                    + channel * strides.channelStride
                guard offset + strides.bytesPerSample <= bytes.count else { continue }
                sum += rawSample(
                    in: bytes, at: offset, layout: layout
                )
            }
            let averaged = layout.channels > 1
                ? sum / Float(layout.channels)
                : sum
            samples[frame] = averaged.isFinite ? averaged : 0
        }
        return samples
    }

    /// Fast path for float32 mono buffers: the block buffer's bytes are
    /// already native float samples (a single channel plane, interleaved
    /// or planar alike), so they copy straight into a `[Float]`. Only
    /// when the payload is exactly one float per frame; anything else
    /// falls back to the byte-assembly path.
    private static func float32MonoSamples(
        from sample: CMSampleBuffer,
        frames: Int,
        layout: SampleLayout
    ) -> [Float]? {
        guard layout.isFloat, layout.bitsPerSample == 32, layout.channels == 1,
              !layout.isBigEndian,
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
        for index in samples.indices where !samples[index].isFinite {
            samples[index] = 0
        }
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
        return bitsPerSample == 8 || bitsPerSample == 16 || bitsPerSample == 24
            || bitsPerSample == 32
    }

    private static func rawSample(
        in bytes: [UInt8], at offset: Int, layout: SampleLayout
    ) -> Float {
        let value: Float
        if layout.isFloat {
            if layout.bitsPerSample == 64 {
                let bits = assembledBits(
                    in: bytes, at: offset, byteCount: 8, isBigEndian: layout.isBigEndian
                )
                value = Float(Double(bitPattern: bits))
            } else {
                let bits = UInt32(assembledBits(
                    in: bytes, at: offset, byteCount: 4, isBigEndian: layout.isBigEndian
                ))
                value = Float(bitPattern: bits)
            }
        } else {
            value = integerSample(
                in: bytes, at: offset, bitsPerSample: layout.bitsPerSample,
                isBigEndian: layout.isBigEndian, isSignedInteger: layout.isSignedInteger
            )
        }
        return value.isFinite ? value : 0
    }

    private static func integerSample(
        in bytes: [UInt8], at offset: Int, bitsPerSample: Int,
        isBigEndian: Bool, isSignedInteger: Bool
    ) -> Float {
        switch bitsPerSample {
        case 8:
            let raw = bytes[offset]
            if isSignedInteger {
                return Float(Int8(bitPattern: raw)) / 128
            }
            return (Float(raw) - 128) / 128
        case 16:
            let raw = UInt16(assembledBits(
                in: bytes, at: offset, byteCount: 2, isBigEndian: isBigEndian
            ))
            if isSignedInteger {
                return Float(Int16(bitPattern: raw)) / 32768
            }
            return (Float(raw) - 32768) / 32768
        case 24:
            let raw = UInt32(assembledBits(
                in: bytes, at: offset, byteCount: 3, isBigEndian: isBigEndian
            ))
            if isSignedInteger {
                var signedValue = Int32(raw)
                if raw & 0x0080_0000 != 0 {
                    signedValue -= 0x0100_0000
                }
                return Float(signedValue) / 8_388_608
            }
            return (Float(raw) - 8_388_608) / 8_388_608
        default:
            let raw = UInt32(assembledBits(
                in: bytes, at: offset, byteCount: 4, isBigEndian: isBigEndian
            ))
            if isSignedInteger {
                return Float(Int32(bitPattern: raw)) / 2_147_483_648
            }
            return (Float(Double(raw)) - 2_147_483_648) / 2_147_483_648
        }
    }

    /// Assembles `byteCount` stream bytes into the low bits of a value in
    /// the declared byte order.
    private static func assembledBits(
        in bytes: [UInt8], at offset: Int, byteCount: Int, isBigEndian: Bool
    ) -> UInt64 {
        var bits: UInt64 = 0
        for index in 0 ..< byteCount {
            let byteOffset = isBigEndian
                ? offset + byteCount - 1 - index
                : offset + index
            bits |= UInt64(bytes[byteOffset]) << UInt64(index * 8)
        }
        return bits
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
    /// float. Throws for formats outside the supported layouts. The
    /// integer branches are defensive: buffers handed in by the audio
    /// file reader are float32 today, but an integer buffer passed
    /// directly still reads correctly instead of throwing.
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
                let value = valueAt(channel, frame)
                sum += value.isFinite ? value : 0
            }
            let averaged = channels > 1 ? sum / Float(channels) : sum
            samples[frame] = averaged.isFinite ? averaged : 0
        }
        return samples
    }
}
