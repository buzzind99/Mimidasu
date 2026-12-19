@testable import Mimidasu
import Testing

/// Value-shape characterization of `LookupAnswer`: equality round-trips per
/// case, and the accessor semantics carried over from the pinned content —
/// found/not-found expose their display and fallbacks, no-hit and failure
/// expose none. Pure unit tests — no engine, no database.
@Suite("LookupAnswer", Tier2Trait())
struct LookupAnswerTests {

    // MARK: - Fixtures

    private func result(_ matched: String) -> LookupResult {
        LookupResult(matched: matched, entries: [])
    }

    // MARK: - Equality

    @Test("each case round-trips through equality and distinguishes its payloads")
    func equatableRoundTripsAndDistinguishesPayloads() {
        #expect(
            LookupAnswer.found(
                result: result("お"), also: [result("お土産")], origin: .join
            ) == .found(result: result("お"), also: [result("お土産")], origin: .join)
        )
        #expect(
            LookupAnswer.notFound(surface: "雨尾", related: [result("雨")])
                == .notFound(surface: "雨尾", related: [result("雨")])
        )
        #expect(LookupAnswer.noHit(surface: "雨尾") == .noHit(surface: "雨尾"))
        #expect(LookupAnswer.failure(.databaseClosed) == .failure(.databaseClosed))
        #expect(LookupAnswer.noHit(surface: "雨") != .noHit(surface: "尾"))
        #expect(LookupAnswer.failure(.databaseClosed) != .failure(.databaseMissing))
        #expect(
            LookupAnswer.found(result: result("お"), also: [], origin: .join)
                != .found(result: result("お"), also: [result("お土産")], origin: .join)
        )
        #expect(LookupAnswer.noHit(surface: "雨") != .failure(.databaseMissing))
    }

    // MARK: - Accessors

    @Test("accessors expose each case's results per its contract")
    func accessorContracts() {
        let display = result("お")
        let firstFallback = result("お土産")
        let secondFallback = result("土産")
        let found = LookupAnswer.found(
            result: display, also: [firstFallback, secondFallback], origin: .tappedSurface
        )

        #expect(found.displayResult == display)
        #expect(found.fallbackResults == [firstFallback, secondFallback])
        #expect(found.allResults == [display, firstFallback, secondFallback])

        let related = result("雨")
        let notFound = LookupAnswer.notFound(surface: "雨尾", related: [related])

        #expect(notFound.displayResult == nil)
        #expect(notFound.fallbackResults == [related])
        #expect(notFound.allResults == [related])

        let miss = LookupAnswer.noHit(surface: "雨尾")

        #expect(miss.displayResult == nil)
        #expect(miss.fallbackResults.isEmpty)
        #expect(miss.allResults.isEmpty)

        let failure = LookupAnswer.failure(.sqliteError(code: 11, message: "boom"))

        #expect(failure.displayResult == nil)
        #expect(failure.fallbackResults.isEmpty)
        #expect(failure.allResults.isEmpty)
    }
}
