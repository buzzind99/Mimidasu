import CoreAudio
import CoreMedia
import Foundation
@testable import Mimidasu
import Testing

/// Direct assertions for `FileAudioDecoder.monoSamples` byte-assembly
/// extraction against handwritten `CMSampleBuffer` layouts: big-endian
/// integer and float, packed 24-bit, unsigned 16-bit, and planar float.
@Suite("FileAudioDecoderLayout", Tier2Trait())
struct FileAudioDecoderLayoutTests {

    @Test("big-endian int16 interleaved stereo downmixes through monoSamples")
    func bigEndianInt16StereoDecodes() {
        let left: [Int16] = [16384, 8192, 0, -16384]
        let right: [Int16] = [0, 8192, -8192, 16384]
        var payload: [UInt8] = []
        for frame in 0 ..< left.count {
            for value in [left[frame], right[frame]] {
                let bits = UInt16(bitPattern: value)
                payload.append(UInt8(bits >> 8))
                payload.append(UInt8(bits & 0xFF))
            }
        }
        let flags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian
            | kAudioFormatFlagIsPacked
        expectMonoSamples(
            payload: payload, frames: left.count,
            asbd: makeASBD(channels: 2, bitsPerChannel: 16, flags: flags, bytesPerFrame: 4),
            expected: [0.25, 0.25, -0.125, 0]
        )
    }

    @Test("packed 24-bit mono decodes through monoSamples")
    func packed24BitMonoDecodes() {
        let values: [Int32] = [4_194_304, -4_194_304, 0, 2_097_152]
        var payload: [UInt8] = []
        for value in values {
            let bits = UInt32(bitPattern: value)
            payload.append(UInt8(bits & 0xFF))
            payload.append(UInt8((bits >> 8) & 0xFF))
            payload.append(UInt8((bits >> 16) & 0xFF))
        }
        let flags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        expectMonoSamples(
            payload: payload, frames: values.count,
            asbd: makeASBD(channels: 1, bitsPerChannel: 24, flags: flags, bytesPerFrame: 3),
            expected: [0.5, -0.5, 0, 0.25]
        )
    }

    @Test("unsigned 16-bit mono decodes through monoSamples")
    func unsigned16MonoDecodes() {
        let values: [UInt16] = [32768, 49152, 16384, 0]
        var payload: [UInt8] = []
        for value in values {
            payload.append(UInt8(value & 0xFF))
            payload.append(UInt8(value >> 8))
        }
        expectMonoSamples(
            payload: payload, frames: values.count,
            asbd: makeASBD(
                channels: 1, bitsPerChannel: 16, flags: kAudioFormatFlagIsPacked,
                bytesPerFrame: 2
            ),
            expected: [0, 0.5, -0.5, -1]
        )
    }

    @Test("planar float32 stereo downmixes through monoSamples")
    func planarFloat32StereoDecodes() {
        let left: [Float] = [0.5, 0.25, -0.5, 0]
        let right: [Float] = [0.25, 0.25, 0.5, 0.5]
        var payload: [UInt8] = []
        for plane in [left, right] {
            for value in plane {
                let bits = value.bitPattern
                payload.append(UInt8(bits & 0xFF))
                payload.append(UInt8((bits >> 8) & 0xFF))
                payload.append(UInt8((bits >> 16) & 0xFF))
                payload.append(UInt8((bits >> 24) & 0xFF))
            }
        }
        let flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            | kAudioFormatFlagIsNonInterleaved
        expectMonoSamples(
            payload: payload, frames: left.count,
            asbd: makeASBD(channels: 2, bitsPerChannel: 32, flags: flags, bytesPerFrame: 4),
            expected: [0.375, 0.25, 0, 0.25]
        )
    }

    @Test("big-endian float32 mono decodes through monoSamples")
    func bigEndianFloat32MonoDecodes() {
        let values: [Float] = [0.5, -0.25, 0.75, 0]
        var payload: [UInt8] = []
        for value in values {
            let bits = value.bitPattern
            payload.append(UInt8((bits >> 24) & 0xFF))
            payload.append(UInt8((bits >> 16) & 0xFF))
            payload.append(UInt8((bits >> 8) & 0xFF))
            payload.append(UInt8(bits & 0xFF))
        }
        let flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian
            | kAudioFormatFlagIsPacked
        expectMonoSamples(
            payload: payload, frames: values.count,
            asbd: makeASBD(channels: 1, bitsPerChannel: 32, flags: flags, bytesPerFrame: 4),
            expected: values
        )
    }

    /// Builds a stream description for a direct extraction fixture.
    private func makeASBD(
        channels: Int, bitsPerChannel: Int, flags: AudioFormatFlags, bytesPerFrame: Int
    ) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: UInt32(bitsPerChannel),
            mReserved: 0
        )
    }

    /// Builds a `CMSampleBuffer` carrying the handwritten payload bytes.
    private func makeSampleBuffer(
        payload: [UInt8], frames: Int, asbd: AudioStreamBasicDescription
    ) -> CMSampleBuffer? {
        var mutableASBD = asbd
        var formatDescription: CMFormatDescription?
        let formatStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &mutableASBD, layoutSize: 0,
            layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else {
            #expect(Bool(false), "format description failed (\(formatStatus))")
            return nil
        }
        // The block buffer takes ownership of this allocation and
        // releases it through the block allocator when it deallocates.
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: payload.count, alignment: 1
        )
        payload.withUnsafeBytes { raw in
            guard let baseAddress = raw.baseAddress else { return }
            storage.copyMemory(from: baseAddress, byteCount: payload.count)
        }
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: storage,
            blockLength: payload.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: payload.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let blockBuffer else {
            storage.deallocate()
            #expect(Bool(false), "block buffer failed (\(blockStatus))")
            return nil
        }
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDescription, sampleCount: frames,
            sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            #expect(Bool(false), "sample buffer failed (\(sampleStatus))")
            return nil
        }
        return sampleBuffer
    }

    /// Decodes one fixture buffer through `monoSamples` and compares
    /// every sample against the expected constant-signal values.
    private func expectMonoSamples(
        payload: [UInt8], frames: Int, asbd: AudioStreamBasicDescription,
        expected: [Float]
    ) {
        guard let buffer = makeSampleBuffer(payload: payload, frames: frames, asbd: asbd)
        else { return }
        do {
            let extracted = try FileAudioDecoder.monoSamples(from: buffer)
            #expect(extracted.sourceRate == 48000)
            #expect(extracted.samples.count == expected.count)
            for pair in zip(extracted.samples, expected) {
                #expect(
                    abs(pair.0 - pair.1) < 0.001,
                    "sample \(pair.0) should sit near \(pair.1)"
                )
            }
        } catch {
            #expect(Bool(false), "monoSamples threw \(error)")
        }
    }
}
