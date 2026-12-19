import CoreMedia
import Foundation
@testable import Mimidasu
import Testing

/// Direct assertions for `FileProbe`: the pure duration-cap verdict and
/// type-to-extension map, plus probe behavior against generated WAV
/// fixtures and refusal shapes.
@Suite("FileProbe")
struct FileProbeTests {

    struct DurationRow: Sendable {
        let summary: String
        let estimateMS: Int?
        let preciseMS: Int?
        let providesPrecise: Bool
        let expected: DurationVerdict
    }

    @Test("duration verdict follows the cap and margin band", arguments: [
        DurationRow(
            summary: "well under the cap accepts the estimate",
            estimateMS: 3_600_000, preciseMS: nil, providesPrecise: false,
            expected: .accept(ms: 3_600_000)
        ),
        DurationRow(
            summary: "just below the band accepts the estimate",
            estimateMS: 21_479_999, preciseMS: nil, providesPrecise: false,
            expected: .accept(ms: 21_479_999)
        ),
        DurationRow(
            summary: "in the band, precise over the cap rejects over-cap",
            estimateMS: 21_500_000, preciseMS: 21_700_000, providesPrecise: true,
            expected: .overCap
        ),
        DurationRow(
            summary: "in the band, precise under the cap accepts the precise value",
            estimateMS: 21_500_000, preciseMS: 21_000_000, providesPrecise: true,
            expected: .accept(ms: 21_000_000)
        ),
        DurationRow(
            summary: "in the band without precise timing is unverifiable at or under the cap",
            estimateMS: 21_500_000, preciseMS: nil, providesPrecise: false,
            expected: .unknown
        ),
        DurationRow(
            summary: "in the band and over the cap without precise timing rejects safe-side",
            estimateMS: 21_660_000, preciseMS: nil, providesPrecise: false,
            expected: .overCap
        ),
        DurationRow(
            summary: "past the band rejects over-cap without precise timing",
            estimateMS: 21_800_000, preciseMS: nil, providesPrecise: false,
            expected: .overCap
        ),
        DurationRow(
            summary: "a missing estimate is unknown",
            estimateMS: nil, preciseMS: nil, providesPrecise: false,
            expected: .unknown
        ),
        DurationRow(
            summary: "a negative estimate is unknown",
            estimateMS: -5, preciseMS: nil, providesPrecise: false,
            expected: .unknown
        )
    ])
    func durationVerdictFollowsCapAndBand(row: DurationRow) {
        let actual = FileProbe.durationVerdict(
            estimateMS: row.estimateMS,
            preciseMS: row.preciseMS,
            providesPrecise: row.providesPrecise
        )
        #expect(actual == row.expected, "\(row.summary)")
    }

    @Test("an absurd finite duration clamps past the cap instead of trapping")
    func hugeDurationClampsOverCap() {
        let time = CMTime(value: Int64.max, timescale: 1)
        let milliseconds = FileProbe.milliseconds(from: time)
        #expect(milliseconds == FileProbe.durationCapMS + FileProbe.durationBandMS + 1)
        #expect(
            FileProbe.clampedDurationMS(fromSeconds: 1e30)
                == FileProbe.durationCapMS + FileProbe.durationBandMS + 1
        )
        #expect(
            FileProbe.durationVerdict(
                estimateMS: milliseconds, preciseMS: nil, providesPrecise: false
            ) == .overCap
        )
    }

    struct ExtRow: Sendable {
        let summary: String
        let raw: String
        let fallback: String?
        let expected: String
    }

    @Test("extension map resolves probed types before the filename", arguments: [
        ExtRow(summary: "mp3 identifier", raw: "public.mp3", fallback: "bin", expected: "mp3"),
        ExtRow(summary: "m4a identifier", raw: "com.apple.m4a-audio", fallback: nil, expected: "m4a"),
        ExtRow(summary: "mpeg-4 audio identifier", raw: "public.mpeg-4-audio", fallback: nil, expected: "m4a"),
        ExtRow(summary: "waveform identifier", raw: "com.microsoft.waveform-audio", fallback: nil, expected: "wav"),
        ExtRow(summary: "aiff identifier", raw: "public.aiff-audio", fallback: nil, expected: "aiff"),
        ExtRow(summary: "coreaudio identifier", raw: "com.apple.coreaudio-format", fallback: nil, expected: "caf"),
        ExtRow(summary: "flac identifier", raw: "org.xiph.flac", fallback: nil, expected: "flac"),
        ExtRow(summary: "mp4 identifier", raw: "public.mpeg-4", fallback: nil, expected: "mp4"),
        ExtRow(summary: "quicktime identifier", raw: "com.apple.quicktime-movie", fallback: nil, expected: "mov"),
        ExtRow(summary: "dotted mp3 fourcc", raw: ".mp3", fallback: nil, expected: "mp3"),
        ExtRow(summary: "wave fourcc", raw: "WAVE", fallback: nil, expected: "wav"),
        ExtRow(summary: "caff fourcc", raw: "caff", fallback: "bin", expected: "caf"),
        ExtRow(summary: "flac fourcc", raw: "fLaC", fallback: nil, expected: "flac"),
        ExtRow(summary: "bare extension token", raw: "MP4", fallback: nil, expected: "mp4"),
        ExtRow(summary: "generic PCM code falls back to the filename", raw: "lpcm", fallback: "WAV", expected: "wav"),
        ExtRow(summary: "unknown identifier falls back to the filename", raw: "unknown.uti.thing", fallback: "mov", expected: "mov"),
        ExtRow(summary: "empty token falls back to the filename", raw: "", fallback: "MP4", expected: "mp4"),
        ExtRow(summary: "nothing known anywhere is bin", raw: "", fallback: nil, expected: "bin")
    ])
    func extMapResolvesProbedTypes(row: ExtRow) {
        let actual = FileProbe.extMap(avType: row.raw, fileExtension: row.fallback)
        #expect(actual == row.expected, "\(row.summary)")
    }

    @Test("a generated tone WAV probes ready with probed meta")
    func toneWAVProbesReady() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)

        guard case let .ready(result, route) = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }
        #expect((400 ... 600).contains(result.durationMS))
        #expect(result.sourceExt == "wav")
        #expect(result.formatReadout == "WAV")
        #expect(result.fileSizeBytes > 44)
        #expect(result.trackReadout.contains("Linear PCM"))
        guard case .asset = route else {
            #expect(Bool(false), "expected the asset route for WAV, got \(route)")
            return
        }
    }

    @Test("a generated silent WAV probes ready")
    func silentWAVProbesReady() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("silence.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: false)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)

        guard case .ready = outcome else {
            #expect(Bool(false), "expected ready, got \(outcome)")
            return
        }
    }

    @Test("an empty file is refused as empty")
    func emptyFileIsRefused() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("empty.wav")
        try Data().write(to: url)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)

        #expect(outcome == .failed(.emptyFile))
    }

    @Test("a directory is refused as a directory")
    func directoryIsRefused() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outcome = await FileProbe.probe(url: directory, securityScoped: false)

        #expect(outcome == .failed(.directory))
    }

    @Test("a missing file is refused as unreadable")
    func missingFileIsRefused() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("gone.wav")

        let outcome = await FileProbe.probe(url: url, securityScoped: false)

        #expect(outcome == .failed(.unreadable))
    }

    @Test("text in an mkv name is refused as an unsupported container")
    func textMKVIsRefusedUnsupported() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clip.mkv")
        try Data("definitely not media".utf8).write(to: url)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)

        #expect(outcome == .failed(.unsupportedContainer(ext: "mkv")))
    }

    @Test("a header-only WAV is refused as corrupt after its header")
    func truncatedWAVIsRefused() async throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("truncated.wav")
        try writeFileImportWAV(url: url, seconds: 0.5, tone: true)
        let full = try Data(contentsOf: url)
        // The 44-byte canonical header alone: the data chunk promises
        // samples that are not there.
        try Data(full.prefix(44)).write(to: url)

        let outcome = await FileProbe.probe(url: url, securityScoped: false)

        #expect(outcome == .failed(.corruptAfterHeader))
    }
}

/// `ScopedFileAccess` pairing rules: non-scoped grants never activate,
/// and stopping twice is harmless.
@Suite("ScopedFileAccess")
struct ScopedFileAccessTests {

    @Test("a non-scoped grant never activates and stops idempotently")
    func nonScopedGrantStaysInactive() throws {
        let directory = try fileImportTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("plain.wav")
        try Data("x".utf8).write(to: url)

        let access = ScopedFileAccess(url: url, securityScoped: false)
        #expect(!access.isActive)
        access.stop()
        access.stop()
        #expect(!access.isActive)
    }
}

// MARK: - Fixture helpers

func fileImportTempDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("file-import-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true
    )
    return directory
}

/// Writes a canonical 16 kHz mono PCM16 WAV: a sine tone, or silence.
func writeFileImportWAV(url: URL, seconds: Double, tone: Bool) throws {
    let sampleRate = 16000
    let frameCount = Int(seconds * Double(sampleRate))
    var pcm = Data(capacity: frameCount * 2)
    for frame in 0 ..< frameCount {
        let value = tone
            ? 0.4 * sin(2 * Double.pi * 440 * Double(frame) / Double(sampleRate))
            : 0.0
        let clamped = max(-1.0, min(1.0, value))
        var sample = Int16(clamped * 32767).littleEndian
        pcm.append(Data(bytes: &sample, count: 2))
    }

    var header = Data()
    header.append(Data("RIFF".utf8))
    header.append(fileImportLE32(UInt32(36 + pcm.count)))
    header.append(Data("WAVE".utf8))
    header.append(Data("fmt ".utf8))
    header.append(fileImportLE32(16))
    header.append(fileImportLE16(1))
    header.append(fileImportLE16(1))
    header.append(fileImportLE32(UInt32(sampleRate)))
    header.append(fileImportLE32(UInt32(sampleRate * 2)))
    header.append(fileImportLE16(2))
    header.append(fileImportLE16(16))
    header.append(Data("data".utf8))
    header.append(fileImportLE32(UInt32(pcm.count)))

    try (header + pcm).write(to: url)
}

private func fileImportLE32(_ value: UInt32) -> Data {
    var little = value.littleEndian
    return Data(bytes: &little, count: MemoryLayout<UInt32>.size)
}

private func fileImportLE16(_ value: UInt16) -> Data {
    var little = value.littleEndian
    return Data(bytes: &little, count: MemoryLayout<UInt16>.size)
}
