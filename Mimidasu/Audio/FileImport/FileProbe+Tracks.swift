import AVFoundation
import CoreMedia
import Foundation

extension FileProbe {

    enum TrackChoice {
        case candidates([Int])
        case refused(FileProbeFailure)
    }

    /// Lists the tracks to transcribe, in preference order: every
    /// decodable Japanese-tagged track when Japanese tracks exist; a
    /// refusal when Japanese-tagged tracks exist but none decodes
    /// (transcribing a different dub for hours is worse than refusing),
    /// so a Japanese-tagged file never falls through to another dub;
    /// otherwise every decodable track; a refusal when nothing decodes.
    /// The caller legibility-pulls each candidate in order and only
    /// refuses once every candidate has failed that pull.
    ///
    /// Tagging is read from the tracks themselves (`languageCode` /
    /// `extendedLanguageTag`). At this deployment floor the audible
    /// media selection group exposes no public option-to-track mapping,
    /// so an untagged track set falls through to the first decodable
    /// track below.
    static func chooseAudioTrack(
        asset: AVURLAsset, audioTracks: [AVAssetTrack]
    ) async -> TrackChoice {
        let decodable = audioTracks.map(\.isDecodable)
        let japaneseIndices = audioTracks.indices.filter { index in
            isJapanese(track: audioTracks[index])
        }

        if !japaneseIndices.isEmpty {
            let japaneseCandidates = japaneseIndices.filter { index in decodable[index] }
            guard !japaneseCandidates.isEmpty else {
                return .refused(.japaneseTrackUndecodable)
            }
            return .candidates(japaneseCandidates)
        }
        let decodableIndices = audioTracks.indices.filter { index in decodable[index] }
        guard !decodableIndices.isEmpty else {
            return .refused(.undecodableCodec)
        }
        return .candidates(decodableIndices)
    }

    /// One-buffer legibility pull: starts a reader on the chosen track,
    /// copies a single sample buffer, and cancels. A file whose header
    /// parses but whose samples never arrive is corrupt-after-header;
    /// a healthy file proves itself with that first buffer.
    static func legibilityPull(asset: AVAsset, track: AVAssetTrack) -> Bool {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return false
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: readerOutputSettings)
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }
        guard let buffer = output.copyNextSampleBuffer() else { return false }
        return CMSampleBufferGetNumSamples(buffer) > 0
    }

    // MARK: - Readout helpers

    static func trackReadout(for track: AVAssetTrack) -> String {
        let language = languageName(
            code: languageTag(of: track) ?? track.extendedLanguageTag
        )
        let codec: String = subtypes(of: track).first.map { subtype in
            codecName(subtype: subtype)
        } ?? "Unknown"
        return "\(language) · \(codec)"
    }

    private static func languageTag(of track: AVAssetTrack) -> String? {
        if let code = track.languageCode, !code.isEmpty {
            return code
        }
        if let tag = track.extendedLanguageTag, !tag.isEmpty {
            return tag
        }
        return nil
    }

    /// Minimal display map; unmapped languages show their base code.
    private static func languageName(code: String?) -> String {
        guard let code, !code.isEmpty else { return "Audio" }
        let base = code.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        switch base {
        case "ja":
            return "Japanese"
        case "en":
            return "English"
        case "und", "":
            return "Audio"
        default:
            return base
        }
    }

    private static func isJapanese(track: AVAssetTrack) -> Bool {
        isJapanese(tag: track.languageCode) || isJapanese(tag: track.extendedLanguageTag)
    }

    private static func isJapanese(tag: String?) -> Bool {
        guard let tag, !tag.isEmpty else { return false }
        let base = tag.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        return base == "ja"
    }

    private static func subtypes(of track: AVAssetTrack) -> [UInt32] {
        let array = track.formatDescriptions as CFArray
        var result: [UInt32] = []
        for index in 0 ..< CFArrayGetCount(array) {
            guard let ref = CFArrayGetValueAtIndex(array, index) else { continue }
            let description = Unmanaged<CMFormatDescription>.fromOpaque(ref).takeUnretainedValue()
            result.append(CMFormatDescriptionGetMediaSubType(description))
        }
        return result
    }
}
