import Foundation
import UniformTypeIdentifiers

/// Formats session transcripts: plain text, SRT, VTT, and the authoritative
/// JSON session file. Languages come from entry fields and session metadata;
/// with metadata absent the JSON session defaults to ja/en.
enum SessionExporter {
    enum Format: String, CaseIterable, Identifiable {
        case txt = "Plain text"
        case srt = "SubRip (.srt)"
        case vtt = "WebVTT (.vtt)"
        case json = "JSON session"

        var id: String {
            rawValue
        }

        var fileExtension: String {
            switch self {
            case .txt: "txt"
            case .srt: "srt"
            case .vtt: "vtt"
            case .json: "json"
            }
        }

        var contentType: UTType {
            self == .json ? .json : .plainText
        }
    }

    /// A user-set session name as a filesystem-safe filename stem, or nil
    /// when nothing usable remains. Path separators, colons, and control
    /// characters become `-`; leading dots go (a dotfile-name stem would be
    /// hidden files in the save panel), and surrounding whitespace is
    /// trimmed.
    static func sanitizedFilenameStem(_ name: String) -> String? {
        let mapped = name.map { character in
            character.isNewline || character.asciiValue.map { value in value < 0x20 } == true
                || character == "/" || character == ":" || character == "\\"
                ? "-" : character
        }
        let collapsed = String(mapped)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { character in character == "." })
        let stem = String(collapsed).trimmingCharacters(in: .whitespaces)
        return stem.isEmpty ? nil : stem
    }

    // MARK: - Plain text

    static func plainText(entries: [SessionEntry]) -> String {
        var lines: [String] = []
        for entry in entries {
            let stamp = SessionClock.timestamp(entry.sentence.startS)
            lines.append("\(stamp)  \(entry.sentence.text)")
            for translation in entry.translations {
                lines.append("\(stamp)  \(translation.text)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - SRT / VTT

    static func subtitles(entries: [SessionEntry], format: Format) -> String {
        precondition(format == .srt || format == .vtt)
        var out = format == .vtt ? "WEBVTT\n\n" : ""
        var cueIndex = 1
        let formatTime: (Double) -> String = { seconds in
            format == .srt ? Self.srtTime(seconds) : Self.vttTime(seconds)
        }
        for entry in entries {
            // Cue body: one line per translation (append order); the JP
            // transcript never appears in a cue.
            let translations = entry.translations
            guard !translations.isEmpty else { continue }
            let start = formatTime(entry.sentence.startS)
            let end = formatTime(entry.sentence.endS)
            out += "\(cueIndex)\n"
            out += "\(start) --> \(end)\n"
            out += translations.map(\.text).joined(separator: "\n")
            out += "\n\n"
            cueIndex += 1
        }
        return out
    }

    /// SRT: `00:01:23,450` (comma ms delimiter).
    private static func srtTime(_ seconds: Double) -> String {
        timeString(seconds, separator: ",")
    }

    /// VTT: `00:01:23.450` (dot ms delimiter).
    private static func vttTime(_ seconds: Double) -> String {
        timeString(seconds, separator: ".")
    }

    /// The shared cue-time spelling; the formats differ only in the
    /// millisecond separator.
    private static func timeString(_ seconds: Double, separator: Character) -> String {
        let c = components(seconds)
        return String(format: "%02d:%02d:%02d\(separator)%03d", c.h, c.m, c.s, c.ms)
    }

    private struct TimeComponents {
        let h: Int
        let m: Int
        let s: Int
        let ms: Int
    }

    private static func components(_ seconds: Double) -> TimeComponents {
        let total = max(0, seconds)
        let whole = Int(total)
        return TimeComponents(
            h: whole / 3600,
            m: (whole % 3600) / 60,
            s: whole % 60,
            ms: Int((total - Double(whole)) * 1000)
        )
    }

    // MARK: - JSON session (authoritative interchange format, v1)

    static func json(
        entries: [SessionEntry],
        metadata: SessionMetadata?,
        results: [Int: SentenceTranslation]
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var sentences: [JSONSentence] = []
        for entry in entries {
            var translations = entry.translations
            if translations.isEmpty, let pending = results[entry.sentence.index] {
                translations = [pending]
            }
            sentences.append(JSONSentence(
                index: entry.sentence.index,
                startS: entry.sentence.startS,
                endS: entry.sentence.endS,
                lang: entry.sentence.lang,
                transcript: entry.sentence.text,
                translations: translations
            ))
        }
        let session = JSONSession(
            startedAt: metadata?.startedAt ?? Date(),
            sourceLang: metadata?.sourceLang ?? TargetLanguage.japaneseCode,
            targetLang: metadata?.targetLang ?? "en",
            model: metadata?.model,
            chunkMS: metadata?.chunkMS ?? 160
        )
        let doc = JSONSessionDocument(schemaVersion: 1, session: session, sentences: sentences)
        return try encoder.encode(doc)
    }
}

// MARK: - Document shape (forward-compatible; languages read from fields)

struct JSONSessionDocument: Codable {
    let schemaVersion: Int
    let session: JSONSession
    let sentences: [JSONSentence]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case session
        case sentences
    }
}

struct JSONSession: Codable {
    let startedAt: Date
    let sourceLang: String?
    let targetLang: String?
    let model: String?
    let chunkMS: Int

    enum CodingKeys: String, CodingKey {
        case startedAt = "started_at"
        case sourceLang = "source_lang"
        case targetLang = "target_lang"
        case model
        case chunkMS = "chunk_ms"
    }
}

struct JSONSentence: Codable {
    let index: Int
    let startS: Double
    let endS: Double
    let lang: String
    let transcript: String
    let translations: [SentenceTranslation]

    enum CodingKeys: String, CodingKey {
        case index
        case startS = "start_s"
        case endS = "end_s"
        case lang
        case transcript
        case translations
    }
}
