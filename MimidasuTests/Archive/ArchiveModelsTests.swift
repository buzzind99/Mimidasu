import Foundation
@testable import Mimidasu
import Testing

/// The pure display-formatting surface of the archive models: duration and
/// sentence-count text, chip labels and badge codes, and the auto-title
/// snippet.
@Suite("Archive models", Tier2Trait())
struct ArchiveModelsTests {

    private func summary(
        firstSentence: String? = nil, name: String? = nil, startedAt: Date? = nil,
        sourceKind: ArchiveSourceKind? = nil, sourceExt: String? = nil,
        fileSizeBytes: Int64? = nil
    ) -> ArchivedSessionSummary {
        ArchivedSessionSummary(
            id: 1,
            status: .complete,
            saved: false,
            startedAt: startedAt ?? Date(timeIntervalSince1970: 1_000_000),
            durationS: 90,
            pausedMS: 0,
            sentenceCount: 3,
            targetLang: "en",
            model: "test-model",
            chunkMS: 160,
            name: name,
            firstSentence: firstSentence,
            sourceKind: sourceKind,
            sourceExt: sourceExt,
            fileSizeBytes: fileSizeBytes
        )
    }

    // MARK: - Duration

    @Test("durationText formats seconds, minutes, and hours")
    func durationTextFormats() {
        #expect(ArchivedSessionSummary.durationText(seconds: 0) == "0:00")
        #expect(ArchivedSessionSummary.durationText(seconds: 59) == "0:59")
        #expect(ArchivedSessionSummary.durationText(seconds: 3599) == "59:59")
        #expect(ArchivedSessionSummary.durationText(seconds: 3600) == "1:00:00")
    }

    @Test("DurationText spells both grammars over a seconds count")
    func durationTextGrammars() {
        #expect(DurationText.text(seconds: 125) == "2:05")
        #expect(DurationText.text(seconds: 3723) == "1:02:03")
        #expect(DurationText.padded(seconds: 0) == "00:00")
        #expect(DurationText.padded(seconds: 125) == "02:05")
        #expect(DurationText.padded(seconds: 3723) == "01:02:03")
    }

    // MARK: - Sentence counts

    @Test("sentenceCountText is plural-aware")
    func sentenceCountTextIsPluralAware() {
        #expect(ArchivedSessionSummary.sentenceCountText(0) == "0 sentences")
        #expect(ArchivedSessionSummary.sentenceCountText(1) == "1 sentence")
        #expect(ArchivedSessionSummary.sentenceCountText(2) == "2 sentences")
    }

    // MARK: - Language chips

    @Test("chip labels carry the badge code and the counts")
    func chipLabels() {
        let english = ArchiveLanguageCount(lang: "en", translated: 40)
        let chinese = ArchiveLanguageCount(lang: "zh-Hans", translated: 0)

        #expect(english.badgeCode == "EN")
        #expect(chinese.badgeCode == "ZH", "the badge is the uppercase primary subtag")
        #expect(english.chipText(of: 183) == "EN 40/183")
        #expect(chinese.chipText(of: 3) == "ZH 0/3")
    }

    // MARK: - Provenance

    @Test("a stored source kind parses its spellings and nothing else")
    func sourceKindParsesStoredSpellings() {
        #expect(ArchiveSourceKind(raw: "file") == .file)
        #expect(ArchiveSourceKind(raw: "live") == .live)
        #expect(ArchiveSourceKind(raw: nil) == nil, "absent provenance has no kind")
        #expect(ArchiveSourceKind(raw: "") == nil)
        #expect(ArchiveSourceKind(raw: "bogus") == nil, "an unknown spelling has no kind")
    }

    @Test("only a file kind marks an import; live kinds and absent provenance do not")
    func fileImportFlagFollowsKind() {
        #expect(summary(sourceKind: .file, sourceExt: "mp3", fileSizeBytes: 10).isFileImport)
        #expect(!summary(sourceKind: .live).isFileImport)
        #expect(!summary().isFileImport, "absent provenance reads as live")
    }

    // MARK: - Auto title

    @Test("the auto-title snippet clips past 30 characters and collapses newlines")
    func autoTitleSnippet() {
        let thirty = String(repeating: "あ", count: 30)
        let thirtyOne = String(repeating: "あ", count: 31)

        #expect(summary(firstSentence: thirty).autoTitle.contains("「\(thirty)」"))
        #expect(
            summary(firstSentence: thirtyOne).autoTitle.contains("「\(thirty)…」"),
            "a 31st character clips to the limit plus an ellipsis"
        )
        #expect(
            summary(firstSentence: "こんにちは\n世界").autoTitle.contains("「こんにちは 世界」"),
            "a newline collapses to a space"
        )
    }
}
