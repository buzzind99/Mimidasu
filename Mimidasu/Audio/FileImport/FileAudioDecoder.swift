import AVFoundation
import CoreMedia
import Foundation

/// Decode failures surfaced to the import job, which maps them onto its
/// run-level failure states. Cases carry the framework's message where
/// one exists.
public enum FileDecodeError: Error, Equatable, Sendable {
    case trackUnavailable
    case readerSetupFailed(String)
    case readerFailed(String)
    case audioFileOpenFailed(String)
    case converterUnavailable
    case converterFailed(String)
    case unsupportedSampleFormat
    case readFailed(String)
}

/// Sequential decoder handing out 16 kHz mono float32 chunks for one
/// probed file.
///
/// The decoder is an actor: every framework object it owns (asset,
/// reader, audio file, converter) is confined to this isolation domain
/// and never crosses a concurrency boundary. The job drives it from one
/// task, so actor serialization is the whole confinement story.
///
/// Reader output is requested as 16 kHz mono float32 PCM, but the
/// delivered buffer format is always verified: samples are extracted
/// from whatever PCM layout arrives, downmixed to mono, and resampled
/// through a converter when the source rate differs — the same
/// request-then-verify discipline the live capture resampler uses.
/// The timeline anchors at the first buffer's presentation timestamp when
/// valid (exposed as `startOffsetSeconds`; zero when absent or invalid);
/// the audio-file route has no presentation timeline and anchors at zero.
/// Sample extraction lives in `FileAudioDecoder+Samples.swift` and the
/// converter/source plumbing in `FileAudioDecoder+Convert.swift`.
public actor FileAudioDecoder {

    /// Seconds from the media timeline start to the first delivered
    /// sample. Set during initialization from the first reader buffer.
    public private(set) var startOffsetSeconds: Double = 0

    /// Samples handed out so far across all chunks. The job uses this
    /// only as its decoded-samples backstop anchor; progress derives
    /// from the job's own window counters.
    public var totalSamplesDecoded: Int {
        handedOutSamples
    }

    let route: FileRoute
    let targetFormat: AVAudioFormat

    var asset: AVURLAsset?
    var reader: AVAssetReader?
    var readerOutput: AVAssetReaderTrackOutput?
    var pendingSampleBuffer: CMSampleBuffer?
    var audioFile: AVAudioFile?
    var audioFileReadBuffer: AVAudioPCMBuffer?

    var converter: AVAudioConverter?
    var converterInputBuffer: AVAudioPCMBuffer?
    var converterOutputBuffer: AVAudioPCMBuffer?
    var converterInputFormat: AVAudioFormat?
    var converterEnded = false

    var sourceEnded = false
    private var pendingSamples: [Float] = []
    private var handedOutSamples = 0

    /// Opens the decode route the probe selected and pulls the first
    /// reader buffer to anchor the timeline. The audio-file route opens
    /// its sequential reader directly.
    public init(url: URL, probe: FileProbeResult, route: FileRoute) async throws {
        self.route = route
        guard let targetFormat = AVAudioFormat(
            standardFormatWithSampleRate: AudioSpec.sampleRate, channels: 1
        ) else {
            throw FileDecodeError.converterUnavailable
        }
        self.targetFormat = targetFormat

        switch route {
        case let .asset(trackIndex):
            let setup = try await Self.openAssetRoute(url: url, trackIndex: trackIndex)
            asset = setup.asset
            reader = setup.reader
            readerOutput = setup.output
            pendingSampleBuffer = setup.firstBuffer
            sourceEnded = setup.ended
            startOffsetSeconds = setup.anchorSeconds
        case .audioFile:
            audioFile = try Self.openAudioFile(url: url)
            startOffsetSeconds = 0
        }
    }

    /// Stops any in-flight reader read, closes the audio file, releases
    /// every framework object and buffered sample, and reports the
    /// stream as ended. Idempotent: repeated calls are harmless, and
    /// `nextChunk` returns `nil` from then on without handing out more
    /// samples.
    public func cancel() async {
        reader?.cancelReading()
        asset = nil
        reader = nil
        readerOutput = nil
        pendingSampleBuffer = nil
        audioFile?.close()
        audioFile = nil
        audioFileReadBuffer = nil
        converter = nil
        converterInputBuffer = nil
        converterOutputBuffer = nil
        converterInputFormat = nil
        pendingSamples.removeAll()
        sourceEnded = true
        converterEnded = true
    }

    /// Hands out the next chunk of at most `maxSamples` samples, or
    /// `nil` once the stream is exhausted and every converted sample
    /// has been delivered. An empty chunk is never returned. Leftover
    /// samples from an oversized source buffer stay pending for the
    /// next call. Throws when the underlying reader or converter fails
    /// mid-stream.
    public func nextChunk(maxSamples: Int) async throws -> [Float]? {
        precondition(maxSamples > 0, "maxSamples must be positive")
        var collected: [Float] = []
        collected.reserveCapacity(maxSamples)
        while collected.count < maxSamples {
            if !pendingSamples.isEmpty {
                let take = min(maxSamples - collected.count, pendingSamples.count)
                collected.append(contentsOf: pendingSamples.prefix(take))
                pendingSamples.removeFirst(take)
                continue
            }
            if sourceEnded {
                pendingSamples = try flushedConverterSamples()
                if pendingSamples.isEmpty {
                    break
                }
                continue
            }
            let converted = try await pullConvertedSamples()
            // A zero-length source buffer contributes nothing; the next
            // pull either yields audio or reaches the end, where the
            // sourceEnded branch above flushes and terminates.
            if !converted.isEmpty {
                pendingSamples = converted
            }
        }
        guard !collected.isEmpty else { return nil }
        handedOutSamples += collected.count
        return collected
    }
}
