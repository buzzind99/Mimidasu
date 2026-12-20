import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

/// Why a file was refused at probe time. Each case is shown to the user as
/// its own actionable reason, so the taxonomy stays distinct even where
/// the underlying framework error would be the same.
public enum FileProbeFailure: Equatable, Sendable {
    case unsupportedContainer(ext: String?)
    case undecodableCodec
    case corruptAfterHeader
    case noAudioTrack
    case protectedContent
    case overDurationCap
    case durationUnknown
    case emptyFile
    case unreadable
    case directory
    case japaneseTrackUndecodable
    case cancelled
}

/// Probe output for an accepted file: everything the staging surface and
/// the import run need, captured before any decode happens.
public struct FileProbeResult: Equatable, Sendable {
    public let url: URL
    public let durationMS: Int
    /// Container extension as probed (the single owned type-to-extension
    /// map below), with the filename extension only as fallback.
    public let sourceExt: String
    public let fileSizeBytes: Int64
    /// Chosen-track readout, e.g. "Japanese · AAC".
    public let trackReadout: String
    /// Container/format display string, e.g. "M4A".
    public let formatReadout: String

    public init(
        url: URL,
        durationMS: Int,
        sourceExt: String,
        fileSizeBytes: Int64,
        trackReadout: String,
        formatReadout: String
    ) {
        self.url = url
        self.durationMS = durationMS
        self.sourceExt = sourceExt
        self.fileSizeBytes = fileSizeBytes
        self.trackReadout = trackReadout
        self.formatReadout = formatReadout
    }
}

public enum FileRoute: Equatable, Sendable {
    /// Decode through an asset reader; the index addresses the loaded
    /// audio tracks in order.
    case asset(trackIndex: Int)
    /// Decode through sequential audio-file reads.
    case audioFile
}

public enum FileProbeOutcome: Equatable, Sendable {
    case ready(FileProbeResult, route: FileRoute)
    case failed(FileProbeFailure)
}

/// Admission verdict for a duration estimate against the six-hour cap.
/// Estimates inside a margin band around the cap are decided by the
/// precise duration when one is available; an unverifiable estimate
/// inside the band is rejected as unknown, while an estimate already
/// past the cap rejects as over-cap even without precise timing.
enum DurationVerdict: Equatable, Sendable {
    case accept(ms: Int)
    case overCap
    case unknown
}

/// Stateless file admission probe and decode-route selection.
///
/// The cascade is asset-first: an asset that opens decides duration,
/// tracks, and protection, and a one-buffer legibility pull proves the
/// chosen track actually reads. Only when the asset layer cannot open the
/// file — or opens it trackless and unplayable — does the probe fall back
/// to a sequential audio-file header read. Nothing here
/// decodes beyond that single pull. Track selection lives in
/// `FileProbe+Tracks.swift`, the pure policy helpers in
/// `FileProbe+Policy.swift`, and the audio-file fallback in
/// `FileProbe+AudioFile.swift`.
public enum FileProbe {

    /// Six hours in milliseconds: the admission cap.
    static let durationCapMS = 21_600_000
    /// Half-width of the margin band around the cap, in milliseconds:
    /// two minutes of estimate error either way must not decide alone.
    static let durationBandMS = 120_000

    /// PCM settings requested from asset track outputs: 16 kHz mono
    /// float32. Readers honor these on current systems, but decode still
    /// verifies the delivered format and resamples when needed, so the
    /// request is a preference, never a promise.
    static var readerOutputSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioSpec.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    /// Process-wide single-flight gate for sample pulls; see
    /// `SamplePullGate`.
    static let samplePullGate = SamplePullGate()

    /// Runs one synchronous pull body under the single-flight gate, so
    /// no two threads ever wait in `copyNextSampleBuffer()` at once.
    static func withSamplePullPermit<T>(_ body: () throws -> T) async throws -> T {
        await samplePullGate.acquire()
        let result = Result { try body() }
        await samplePullGate.release()
        return try result.get()
    }

    /// Containers the platform audio stack cannot demux at all, named so
    /// the refusal can say so instead of blaming the codec.
    static let knownUnsupportedExtensions: Set<String> = [
        "mkv", "webm", "ogg", "oga", "ogv", "ogx", "opus", "avi", "wmv",
        "flv", "f4v", "3gp", "3g2", "m2ts", "mts", "ts", "vob", "asf",
        "rm", "rmvb", "divx", "swf"
    ]

    /// Containers and payloads the platform stack reads when the file is
    /// intact, including common extension equivalents. A failure to open
    /// one of these names a corrupt file — or an undecodable codec when
    /// the asset layer opened it — not an unsupported format.
    static let knownSupportedExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m4a", "m4b", "mp3", "wav", "wave",
        "aiff", "aif", "aifc", "caf", "caff", "flac", "aac"
    ]

    // MARK: - Lookup tables (consumed by the policy extension)

    static let utiExtensions: [String: String] = [
        "public.mp3": "mp3",
        "com.apple.m4a-audio": "m4a",
        "public.mpeg-4-audio": "m4a",
        "com.microsoft.waveform-audio": "wav",
        "public.aiff-audio": "aiff",
        "com.apple.coreaudio-format": "caf",
        "org.xiph.flac": "flac",
        "public.aac-audio": "aac",
        "public.mpeg-4": "mp4",
        "com.apple.quicktime-movie": "mov",
        "com.apple.m4v-video": "m4v",
        "org.webmproject.webm": "webm",
        "org.matroska.mkv": "mkv"
    ]

    static let fourCCExtensions: [String: String] = [
        ".mp3": "mp3",
        "mp3": "mp3",
        "wave": "wav",
        "aiff": "aiff",
        "aifc": "aifc",
        "caff": "caf",
        "flac": "flac",
        "aac": "aac"
    ]

    /// Raw PCM format codes name an encoding, not a container, so they
    /// must not become extensions; the filename extension decides.
    static let genericPCCTokens: Set<String> = ["lpcm", "sowt", "twos"]

    /// Display names for common codec subtypes, keyed by the normalized
    /// (lowercased, trimmed) four-character code.
    static let codecDisplayNames: [String: String] = [
        "aac": "AAC",
        "mp3": "MP3",
        ".mp3": "MP3",
        "lpcm": "Linear PCM",
        "sowt": "Linear PCM",
        "twos": "Linear PCM",
        "in16": "Linear PCM",
        "in24": "Linear PCM",
        "in32": "Linear PCM",
        "fl32": "Linear PCM",
        "fl64": "Linear PCM",
        "alac": "ALAC",
        "opus": "Opus",
        "flac": "FLAC",
        "ac-3": "AC-3",
        "ec-3": "E-AC-3",
        "ima4": "IMA ADPCM",
        "ulaw": "µ-law",
        "alaw": "A-law"
    ]

    // MARK: - Entry point

    /// Probes one file. Pure and stateless: re-running it re-reads the
    /// file as it currently exists, so callers can re-probe at run start
    /// and trust the result over any earlier staging snapshot. When the
    /// URL is security-scoped, access is held for the probe's duration
    /// only; a caller running a longer job holds its own grant.
    public static func probe(url: URL, securityScoped: Bool) async -> FileProbeOutcome {
        let scopedAccess = ScopedFileAccess(url: url, securityScoped: securityScoped)
        defer { scopedAccess.stop() }

        let values: URLResourceValues
        do {
            values = try url.resourceValues(
                forKeys: [.isDirectoryKey, .isReadableKey, .fileSizeKey, .contentTypeKey]
            )
        } catch {
            return .failed(.unreadable)
        }
        if values.isDirectory == true {
            return .failed(.directory)
        }
        if values.isReadable == false {
            return .failed(.unreadable)
        }
        guard let rawFileSize = values.fileSize, rawFileSize >= 0 else {
            return .failed(.unreadable)
        }
        let fileSize = Int64(rawFileSize)
        if fileSize == 0 {
            return .failed(.emptyFile)
        }

        let assetProbe: AssetProbe
        do {
            assetProbe = try await probeAsset(
                url: url, fileSize: fileSize, contentType: values.contentType
            )
        } catch is CancellationError {
            // The probe seam is non-throwing upstream, so cancellation is
            // reported as its own refusal rather than driving fallback work.
            return .failed(.cancelled)
        } catch {
            return .failed(.unreadable)
        }
        switch assetProbe {
        case let .decided(outcome):
            return outcome
        case let .fallBack(assetOpened):
            return probeAudioFile(url: url, fileSize: fileSize, assetOpened: assetOpened)
        }
    }

    // MARK: - Asset route

    private enum AssetProbe {
        case decided(FileProbeOutcome)
        case fallBack(assetOpened: Bool)
    }

    private struct AssetBasics {
        let asset: AVURLAsset
        let isPlayable: Bool
        let tracks: [AVAssetTrack]
        let opened: Bool
    }

    /// Loads playability and the track list. Nil when the asset layer
    /// cannot open the file at all, which is the fallback trigger.
    /// Cancellation propagates instead of reading as an unopened asset.
    private static func loadAssetBasics(url: URL) async throws -> AssetBasics? {
        let asset = AVURLAsset(url: url)
        do {
            let isPlayable = try await asset.load(.isPlayable)
            let tracks = try await asset.load(.tracks)
            return AssetBasics(
                asset: asset,
                isPlayable: isPlayable,
                tracks: tracks,
                opened: isPlayable || !tracks.isEmpty
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// Duration verdict for an opened asset. Estimates near the cap go
    /// through a precise-timing reload before deciding; anything else
    /// is decided by the pure policy on the estimate alone. Cancellation
    /// propagates instead of reading as an unknown duration.
    private static func assetDurationVerdict(
        url: URL, asset: AVURLAsset
    ) async throws(CancellationError) -> DurationVerdict {
        let estimateTime: CMTime?
        do {
            estimateTime = try await asset.load(.duration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            estimateTime = nil
        }
        let estimateMS = milliseconds(from: estimateTime)
        guard let estimateMS, isNearCap(estimateMS) else {
            return durationVerdict(
                estimateMS: estimateMS, preciseMS: nil, providesPrecise: false
            )
        }
        let preciseAsset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let preciseTime: CMTime?
        do {
            preciseTime = try await preciseAsset.load(.duration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            preciseTime = nil
        }
        let providesPrecise = preciseAsset.providesPreciseDurationAndTiming
        return durationVerdict(
            estimateMS: estimateMS,
            preciseMS: providesPrecise ? milliseconds(from: preciseTime) : nil,
            providesPrecise: providesPrecise
        )
    }

    private static func probeAsset(
        url: URL, fileSize: Int64, contentType: UTType?
    ) async throws -> AssetProbe {
        guard let basics = try await loadAssetBasics(url: url) else {
            return .fallBack(assetOpened: false)
        }
        let asset = basics.asset
        if asset.hasProtectedContent {
            return .decided(.failed(.protectedContent))
        }
        let audioTracks = basics.tracks.filter { track in track.mediaType == .audio }
        if audioTracks.isEmpty {
            // The asset opened and carries media, just none of it audio:
            // a definitive refusal, not a fallback candidate. Only a
            // trackless asset that is not playable falls through to the
            // audio-file header route.
            if basics.isPlayable || !basics.tracks.isEmpty {
                return .decided(.failed(.noAudioTrack))
            }
            return .fallBack(assetOpened: basics.opened)
        }

        let durationMS: Int
        switch try await assetDurationVerdict(url: url, asset: asset) {
        case let .accept(ms):
            durationMS = ms
        case .overCap:
            return .decided(.failed(.overDurationCap))
        case .unknown:
            return .decided(.failed(.durationUnknown))
        }

        switch await chooseAudioTrack(asset: asset, audioTracks: audioTracks) {
        case let .candidates(candidates):
            guard let audioIndex = await legibleTrackIndex(
                asset: asset, audioTracks: audioTracks, candidateIndices: candidates
            ) else {
                return .decided(.failed(.corruptAfterHeader))
            }
            let track = audioTracks[audioIndex]
            let rawType = contentType?.identifier
                ?? UTType(filenameExtension: url.pathExtension)?.identifier
                ?? ""
            let sourceExt = extMap(avType: rawType, fileExtension: url.pathExtension)
            let result = FileProbeResult(
                url: url,
                durationMS: durationMS,
                sourceExt: sourceExt,
                fileSizeBytes: fileSize,
                trackReadout: trackReadout(for: track),
                formatReadout: sourceExt.uppercased()
            )
            return .decided(.ready(result, route: .asset(trackIndex: audioIndex)))
        case let .refused(failure):
            return .decided(.failed(failure))
        }
    }

    /// First candidate whose legibility pull returns samples, in order.
    private static func legibleTrackIndex(
        asset: AVURLAsset, audioTracks: [AVAssetTrack], candidateIndices: [Int]
    ) async -> Int? {
        for index in candidateIndices {
            let isLegible = await legibilityPull(asset: asset, track: audioTracks[index])
            if isLegible {
                return index
            }
        }
        return nil
    }
}
