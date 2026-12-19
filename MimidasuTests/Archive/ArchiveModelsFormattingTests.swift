import Foundation
@testable import Mimidasu
import Testing

/// Pins the archive models' display-formatting surface that the list rows
/// and the opened banner read: the badge fallback, the chip's identity, the
/// auto-title fallback, the row meta line, the sentence-count and duration
/// text, the date/time stamps, and the banner's character tally.
@Suite("Archive models formatting", Tier2Trait())
struct ArchiveModelsFormattingTests {

    // MARK: - Helpers

    private let fixedDate = Date(timeIntervalSince1970: 1_000_000)

    private func makeSummary(
        durationS: Int? = 90,
        targetLang: String? = "en",
        startedAt: Date? = nil,
        name: String? = nil,
        firstSentence: String? = nil,
        sentenceCount: Int = 3
    ) -> ArchivedSessionSummary {
        ArchivedSessionSummary(
            id: 1,
            status: .complete,
            saved: false,
            startedAt: startedAt ?? fixedDate,
            durationS: durationS,
            pausedMS: 0,
            sentenceCount: sentenceCount,
            targetLang: targetLang,
            model: "test-model",
            chunkMS: 160,
            name: name,
            firstSentence: firstSentence
        )
    }

    private func makeEntry(index: Int, text: String) -> SessionEntry {
        SessionEntry(
            sentence: Sentence(index: index, startS: 0, endS: 1, lang: "ja", text: text)
        )
    }

    /// The wall-clock time the production stamp is expected to carry, built
    /// independently of the code under test.
    private func expectedTime(of date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    /// The date text the auto-title is expected to carry: the localized
    /// month + day, plus the localized year when outside the current year.
    private func expectedDateText(of date: Date) -> String {
        let style: Date.FormatStyle =
            if Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) {
                .dateTime.month(.abbreviated).day()
            } else {
                .dateTime.month(.abbreviated).day().year()
            }
        return date.formatted(style)
    }

    // MARK: - Micro pins

    @Test("micro formatting pins")
    func microFormattingPins() throws {
        #expect(LanguageBadge.code(for: "") == "")
        let count = ArchiveLanguageCount(lang: "zh-Hans", translated: 3)
        #expect(count.id == "zh-Hans")
        #expect(makeSummary(durationS: nil).durationText == nil)

        var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        components.year = 2024
        components.month = 1
        components.day = 15
        components.hour = 9
        components.minute = 5
        let date = try #require(Calendar.current.date(from: components))
        #expect(ArchivedSessionSummary.timeText(date) == "09:05")

        let session = ArchivedSession(
            summary: makeSummary(sentenceCount: 2),
            entries: [
                makeEntry(index: 0, text: "あい"),
                makeEntry(index: 1, text: "う")
            ]
        )
        #expect(session.characterCount == 3)
    }

    // MARK: - Display title, row title, excerpt, and auto-title

    struct TitleRow: Sendable {
        let name: String?
        let sentence: String?
        let displayTitle: String?
        let rowTitle: String
        let excerpt: String?
        let snippet: String?
    }

    @Test("title surfaces follow the name and first sentence", arguments: [
        TitleRow(
            name: "  Evening study  ", sentence: nil, displayTitle: "Evening study",
            rowTitle: "Evening study", excerpt: nil, snippet: nil
        ),
        TitleRow(
            name: "  Evening study  ", sentence: "こんにちは", displayTitle: "Evening study",
            rowTitle: "Evening study", excerpt: "「こんにちは」", snippet: "「こんにちは」"
        ),
        TitleRow(
            name: nil, sentence: "こんにちは", displayTitle: nil,
            rowTitle: "「こんにちは」", excerpt: nil, snippet: "「こんにちは」"
        ),
        TitleRow(
            name: nil, sentence: nil, displayTitle: nil,
            rowTitle: "Untitled session", excerpt: nil, snippet: nil
        ),
        TitleRow(
            name: nil, sentence: "", displayTitle: nil,
            rowTitle: "Untitled session", excerpt: nil, snippet: nil
        ),
        TitleRow(
            name: nil, sentence: "  \n ", displayTitle: nil,
            rowTitle: "Untitled session", excerpt: nil, snippet: nil
        ),
        TitleRow(
            name: nil, sentence: "こんにちは\r\n世界", displayTitle: nil,
            rowTitle: "「こんにちは 世界」", excerpt: nil, snippet: "「こんにちは 世界」"
        )
    ])
    func titleSurfaces(row: TitleRow) {
        let sut = makeSummary(name: row.name, firstSentence: row.sentence)

        if let displayTitle = row.displayTitle {
            #expect(sut.displayTitle == displayTitle, "the user's name is trimmed")
        } else {
            #expect(sut.displayTitle == sut.autoTitle)
        }
        #expect(sut.hasUserName == (row.displayTitle != nil))
        #expect(sut.rowTitle == row.rowTitle)
        #expect(sut.rowExcerpt == row.excerpt)
        if let snippet = row.snippet {
            #expect(sut.autoTitle.contains(snippet))
            if row.displayTitle == nil {
                #expect(
                    sut.displayTitle.contains(snippet),
                    "the fallback carries the first-sentence snippet"
                )
            }
        } else {
            #expect(sut.autoTitle == expectedDateText(of: fixedDate))
            #expect(!sut.autoTitle.contains("「"), "the fallback carries no first-sentence snippet")
        }
    }

    // MARK: - Row meta line (time first)

    struct MetaRow: Sendable {
        let durationS: Int?
        let durationText: String?
    }

    @Test("the row meta line starts with the time and omits the date", arguments: [
        MetaRow(durationS: 90, durationText: "1:30"),
        MetaRow(durationS: nil, durationText: nil)
    ])
    func rowMetaLine(row: MetaRow) {
        let sut = makeSummary(durationS: row.durationS, startedAt: fixedDate, sentenceCount: 3)

        var expected = "\(expectedTime(of: fixedDate)) · "
        if let durationText = row.durationText {
            expected += "\(durationText) · "
        }
        expected += "3 sentences"

        #expect(sut.rowMetaLine == expected)
        #expect(!sut.rowMetaLine.contains(ArchivedSessionSummary.dateTimeText(fixedDate)))
    }

    // MARK: - Date and time stamps

    enum DateCase: CaseIterable, Sendable {
        case today
        case earlierDay
        case sameYear
        case priorYear
    }

    private func date(for dateCase: DateCase) throws -> Date {
        switch dateCase {
        case .today:
            var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            components.hour = 12
            components.minute = 0
            return try #require(Calendar.current.date(from: components))
        case .earlierDay:
            return try #require(Calendar.current.date(byAdding: .day, value: -3, to: Date()))
        case .sameYear:
            return try #require(sameYearDate())
        case .priorYear:
            return try #require(priorYearDate())
        }
    }

    @Test("date stamps follow the session day", arguments: DateCase.allCases)
    func dateStampsFollowTheSessionDay(dateCase: DateCase) throws {
        let date = try date(for: dateCase)
        let summary = makeSummary(startedAt: date)

        let expectedDay = Calendar.current.isDateInToday(date) ? "Today" : expectedDateText(of: date)
        let stamp = ArchivedSessionSummary.dateTimeText(date)
        #expect(stamp == "\(expectedDay) · \(expectedTime(of: date))")
        if dateCase == .today {
            #expect(stamp == "Today · 12:00")
            #expect(stamp.hasPrefix("Today · "))
        } else {
            #expect(!stamp.contains("Today"))
            #expect(stamp.hasPrefix(expectedDateText(of: date)))
            #expect(stamp.hasSuffix(" · \(expectedTime(of: date))"))
        }
        if dateCase == .sameYear {
            let year = Calendar.current.component(.year, from: date)
            #expect(!stamp.contains(", \(year)"))
        }

        let month = date.formatted(.dateTime.month(.abbreviated)).uppercased()
        let expectedLabel: String
        if dateCase == .today {
            expectedLabel = "TODAY"
        } else if Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) {
            expectedLabel = month
        } else {
            let shortYear = String(format: "’%02d", Calendar.current.component(.year, from: date) % 100)
            expectedLabel = "\(month) \(shortYear)"
        }
        #expect(summary.rowDateLabel == expectedLabel)

        let firstSentence: String? = if dateCase == .priorYear { "こんにちは" } else { nil }
        let titled = makeSummary(startedAt: date, firstSentence: firstSentence)
        if dateCase == .priorYear {
            #expect(titled.autoTitle.hasPrefix(expectedDateText(of: date)))
            #expect(titled.autoTitle.contains("「こんにちは」"))
        } else {
            #expect(titled.autoTitle == expectedDateText(of: date))
        }
        if dateCase == .sameYear {
            #expect(titled.autoTitle == date.formatted(.dateTime.month(.abbreviated).day()))
        }
    }

    /// A mid-year date in the current year that is never today, so the
    /// same-year branch is exercised deterministically.
    private func sameYearDate() -> Date? {
        let currentYear = Calendar.current.component(.year, from: Date())
        let todayMonth = Calendar.current.component(.month, from: Date())
        let todayDay = Calendar.current.component(.day, from: Date())
        var month = 6, day = 15
        if todayMonth == month, todayDay == day {
            month = 7
        }
        var components = DateComponents()
        components.year = currentYear
        components.month = month
        components.day = day
        components.hour = 9
        components.minute = 11
        return Calendar.current.date(from: components)
    }

    /// The same month and day one year earlier — the collision the year
    /// suffix exists to disambiguate.
    private func priorYearDate() -> Date? {
        guard let base = sameYearDate() else { return nil }
        return Calendar.current.date(byAdding: .year, value: -1, to: base)
    }
}
