import Foundation

/// Maps one import run's decoded segments onto archive sentences: the
/// producer-side counterpart of the live sentence buffer, owning the run's
/// sentence indexes and the raw segment count the no-speech classification
/// reads. Segment times are centiseconds relative to the piece buffer the
/// engine decoded; the mapper rebases them onto the media timeline by the
/// piece's start and the decoder's first-buffer anchor.
///
/// Counting rule: the raw count includes every post-sanitize non-empty
/// segment received, before the Japanese and content gates. A segment with
/// invalid timing (end at or before start, or a negative start) is counted
/// and then dropped — it proves speech was heard, it just cannot be
/// placed on the timeline.
struct FileImportMapper {
    /// Next sentence index; advances only for emitted sentences.
    private(set) var nextIndex = 0
    /// Post-sanitize non-empty segments received, before any gate.
    private(set) var rawCount = 0

    /// Maps one piece's segments to the sentences they pass the gates as,
    /// in timeline order. Segments arrive in engine order and are
    /// stable-sorted by start time first, so equal starts keep the
    /// engine's order.
    mutating func map(
        segments: [DecodedSegment], pieceStartS: Double, anchorS: Double
    ) -> [Sentence] {
        let ordered = segments.sorted { left, right in left.t0cs < right.t0cs }
        var sentences: [Sentence] = []
        for segment in ordered {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            rawCount += 1
            guard segment.t0cs >= 0, segment.t1cs > segment.t0cs else { continue }
            guard KanaClassification.containsJapanese(text), Self.hasContent(text) else {
                continue
            }
            sentences.append(Sentence(
                index: nextIndex,
                startS: anchorS + pieceStartS + Double(segment.t0cs) / 100,
                endS: anchorS + pieceStartS + Double(segment.t1cs) / 100,
                lang: TargetLanguage.japaneseCode,
                text: text
            ))
            nextIndex += 1
        }
        return sentences
    }

    /// Scalars inside the kana blocks that carry no word content on their
    /// own: the voicing marks, the middle dot, and the long-vowel mark. A
    /// segment made only of these is a symbol row, not speech — the same
    /// rule the live final gate applies.
    private static let standaloneMarks: Set<UInt32> = [0x3099, 0x309A, 0x30FB, 0x30FC]

    /// True when the text carries at least one content character:
    /// Japanese script, a Latin letter, or a digit.
    private static func hasContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            if standaloneMarks.contains(scalar.value) {
                return false
            }
            if KanaClassification.isKana(scalar) || KanaClassification.isKanji(scalar) {
                return true
            }
            switch scalar.value {
            case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A:
                return true
            default:
                return false
            }
        }
    }
}
