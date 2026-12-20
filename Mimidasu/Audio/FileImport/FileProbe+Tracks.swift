import AVFoundation
import CoreMedia
import Foundation

/// Single-flight gate for synchronous sample pulls. Concurrent
/// `copyNextSampleBuffer()` calls can deadlock inside MediaToolbox:
/// every waiting consumer parks on a semaphore while each reader's
/// offline mixer parks waiting for demand that never arrives, because
/// the consumers who would signal it are the ones parked. Running one
/// pull at a time process-wide removes the overlap; waiters suspend
/// here instead of blocking a thread.
actor SamplePullGate {

    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !held {
            held = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        guard !waiters.isEmpty else {
            held = false
            return
        }
        waiters.removeFirst().resume()
    }
}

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
    /// Enabled tracks rank ahead of disabled ones within the applicable
    /// class, preserving file order inside each group. The caller
    /// legibility-pulls each candidate in order and only refuses once
    /// every candidate has failed that pull.
    ///
    /// Tagging is read from the tracks themselves (`languageCode` as
    /// ISO 639-2/T and `extendedLanguageTag` as BCP-47; either one can
    /// mark a track Japanese). At this deployment floor the audible
    /// media selection group exposes no public option-to-track mapping,
    /// so an untagged track set falls through to the first decodable
    /// track below.
    static func chooseAudioTrack(
        asset: AVURLAsset, audioTracks: [AVAssetTrack]
    ) async -> TrackChoice {
        let decodable = audioTracks.map(\.isDecodable)
        let enabled = audioTracks.map(\.isEnabled)
        let japaneseIndices = audioTracks.indices.filter { index in
            isJapanese(track: audioTracks[index])
        }

        if !japaneseIndices.isEmpty {
            let japaneseCandidates = japaneseIndices.filter { index in decodable[index] }
            guard !japaneseCandidates.isEmpty else {
                return .refused(.japaneseTrackUndecodable)
            }
            return .candidates(orderedCandidates(japaneseCandidates, enabled: enabled))
        }
        let decodableIndices = audioTracks.indices.filter { index in decodable[index] }
        guard !decodableIndices.isEmpty else {
            return .refused(.undecodableCodec)
        }
        return .candidates(orderedCandidates(decodableIndices, enabled: enabled))
    }

    /// Stable partition that moves enabled candidates ahead of disabled
    /// ones without reordering either group. Indices with no matching
    /// enabled flag count as disabled so no candidate is dropped.
    static func orderedCandidates(_ indices: [Int], enabled: [Bool]) -> [Int] {
        var enabledIndices: [Int] = []
        var disabledIndices: [Int] = []
        for index in indices {
            if enabled.indices.contains(index), enabled[index] {
                enabledIndices.append(index)
            } else {
                disabledIndices.append(index)
            }
        }
        return enabledIndices + disabledIndices
    }

    /// One-buffer legibility pull: starts a reader on the chosen track,
    /// copies a single sample buffer, and cancels. A file whose header
    /// parses but whose samples never arrive is corrupt-after-header;
    /// a healthy file proves itself with that first buffer.
    static func legibilityPull(asset: AVAsset, track: AVAssetTrack) async -> Bool {
        await (try? withSamplePullPermit {
            legibilityPullBlocking(asset: asset, track: track)
        }) ?? false
    }

    private static func legibilityPullBlocking(asset: AVAsset, track: AVAssetTrack) -> Bool {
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
        let codec: String = subtypes(of: track).first.map { subtype in
            codecName(subtype: subtype)
        } ?? "Unknown"
        return trackReadout(
            languageCode: track.languageCode,
            extendedLanguageTag: track.extendedLanguageTag,
            codec: codec
        )
    }

    /// Readout for one track from its raw language fields and codec
    /// display name. A non-empty extended BCP-47 tag is preferred for
    /// display; the ISO 639-2/T language code is the fallback.
    static func trackReadout(
        languageCode: String?, extendedLanguageTag: String?, codec: String
    ) -> String {
        let tag = displayLanguageTag(
            languageCode: languageCode, extendedLanguageTag: extendedLanguageTag
        )
        return "\(languageName(code: tag)) · \(codec)"
    }

    /// Tag shown for a track: a non-empty extended BCP-47 tag first,
    /// then the ISO 639-2/T language code.
    static func displayLanguageTag(
        languageCode: String?, extendedLanguageTag: String?
    ) -> String? {
        if let tag = extendedLanguageTag, !tag.isEmpty {
            return tag
        }
        if let code = languageCode, !code.isEmpty {
            return code
        }
        return nil
    }

    /// Minimal display map; unmapped languages show their base code.
    /// ISO 639-2/T (`jpn`, `eng`) and BCP-47 (`ja`, `en`, with optional
    /// region or script subtags) name the same languages.
    static func languageName(code: String?) -> String {
        let base = languageBase(code)
        switch base {
        case "ja", "jpn":
            return "Japanese"
        case "en", "eng":
            return "English"
        case "und", "":
            return "Audio"
        default:
            return base
        }
    }

    static func isJapanese(track: AVAssetTrack) -> Bool {
        isJapanese(
            languageCode: track.languageCode,
            extendedLanguageTag: track.extendedLanguageTag
        )
    }

    static func isJapanese(
        languageCode: String?, extendedLanguageTag: String?
    ) -> Bool {
        isJapanese(tag: languageCode) || isJapanese(tag: extendedLanguageTag)
    }

    static func isJapanese(tag: String?) -> Bool {
        let base = languageBase(tag)
        return base == "ja" || base == "jpn"
    }

    /// Lowercased primary language subtag, accepting either `-` or `_`
    /// as the separator.
    private static func languageBase(_ tag: String?) -> String {
        guard let tag else { return "" }
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let base = trimmed
            .split(whereSeparator: { character in
                character == "-" || character == "_"
            })
            .first
            .map { component in String(component).lowercased() }
        return base ?? ""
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
