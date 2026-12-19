import CoreMedia
import Foundation
import UniformTypeIdentifiers

extension FileProbe {

    // MARK: - Duration policy

    /// The pure cap rule, split out so every branch is unit-testable
    /// without multi-hour fixtures. An estimate more than a band past
    /// the cap rejects outright. Inside the band, precise timing decides
    /// when available; without it, an estimate already over the cap
    /// rejects safe-side as over-cap, and one at or under the cap is
    /// unverifiable, hence unknown. Well under the band, the estimate
    /// stands.
    static func durationVerdict(
        estimateMS: Int?, preciseMS: Int?, providesPrecise: Bool
    ) -> DurationVerdict {
        guard let estimateMS, estimateMS >= 0 else { return .unknown }
        if estimateMS > durationCapMS + durationBandMS {
            return .overCap
        }
        if estimateMS >= durationCapMS - durationBandMS {
            if providesPrecise, let preciseMS, preciseMS >= 0 {
                return preciseMS > durationCapMS ? .overCap : .accept(ms: preciseMS)
            }
            return estimateMS > durationCapMS ? .overCap : .unknown
        }
        return .accept(ms: estimateMS)
    }

    static func isNearCap(_ ms: Int) -> Bool {
        ms >= durationCapMS - durationBandMS && ms <= durationCapMS + durationBandMS
    }

    static func milliseconds(from time: CMTime?) -> Int? {
        guard let time, CMTIME_IS_VALID(time), !CMTIME_IS_INDEFINITE(time) else {
            return nil
        }
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return clampedDurationMS(fromSeconds: seconds)
    }

    /// Milliseconds for a duration in seconds, clamped to just past the
    /// cap-plus-band sentinel so an absurd finite value cannot overflow
    /// the Int conversion and still reads as over-cap downstream.
    static func clampedDurationMS(fromSeconds seconds: Double) -> Int? {
        guard seconds >= 0, !seconds.isNaN else { return nil }
        let sentinelMS = durationCapMS + durationBandMS
        guard seconds.isFinite else { return sentinelMS + 1 }
        if seconds * 1000 > Double(sentinelMS) {
            return sentinelMS + 1
        }
        return Int((seconds * 1000).rounded())
    }

    // MARK: - Type-to-extension map

    /// The single map from a probed type token to the stored/displayed
    /// container extension. Accepts a uniform type identifier
    /// (`com.apple.m4a-audio`), a bare extension (`mp4`), or an audio
    /// format four-character code (`.mp3`, `caff`). Known tokens map
    /// canonically; other identifiers resolve through their preferred
    /// filename extension; the filename extension is the fallback, and
    /// `bin` the last resort. The asset layer exposes no per-asset
    /// container-type property at this deployment floor, so on the
    /// asset route the token is name-derived and a payload that
    /// disagrees with its filename — an MP3 payload in a `.wav`-named
    /// file — records the filename's extension, not the payload's.
    static func extMap(avType raw: String, fileExtension fallback: String?) -> String {
        let token = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let fallbackExt = fallback?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))

        if !token.isEmpty {
            if let mapped = Self.knownExtension(for: token) {
                return mapped
            }
            if let ext = Self.tokenExtension(token) {
                return ext
            }
        }
        if let fallbackExt, !fallbackExt.isEmpty {
            return fallbackExt
        }
        return "bin"
    }

    /// Canonical mapping for tokens in the owned lookup tables: known
    /// uniform type identifiers first, then known format codes.
    private static func knownExtension(for token: String) -> String? {
        if let mapped = utiExtensions[token] {
            return mapped
        }
        return fourCCExtensions[token]
    }

    /// Resolution for tokens outside the tables: a dotted identifier
    /// resolves through its preferred filename extension; a bare
    /// alphanumeric token stands as the extension unless it names a
    /// generic encoding rather than a container.
    private static func tokenExtension(_ token: String) -> String? {
        if token.contains(".") {
            if let ext = UTType(token)?.preferredFilenameExtension, !ext.isEmpty {
                return ext.lowercased()
            }
            return nil
        }
        let alphanumeric = token.allSatisfy { character in
            character.isLetter || character.isNumber
        }
        guard alphanumeric, !genericPCCTokens.contains(token) else { return nil }
        return token
    }

    // MARK: - Codec display names

    /// Display name for a codec subtype. Common audio codecs map to
    /// their familiar names; anything else shows the four-character
    /// code itself.
    static func codecName(subtype: UInt32) -> String {
        let raw = fourCCString(subtype)
        let token = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if let mapped = codecDisplayNames[token] {
            return mapped
        }
        let cleaned = raw.trimmingCharacters(in: .whitespaces)
        let meaningful = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return meaningful.isEmpty ? "Unknown" : cleaned
    }

    static func fourCCString(_ value: UInt32) -> String {
        var result = ""
        for shift in [24, 16, 8, 0] {
            let byte = UInt8((value >> UInt32(shift)) & 0xFF)
            if byte >= 32, byte < 127 {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append(".")
            }
        }
        return result
    }
}
