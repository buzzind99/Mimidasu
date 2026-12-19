import Foundation
@testable import Mimidasu
import Testing

/// Tests the import segment mapper: stable timeline ordering, rebased
/// centisecond timing, the raw-count rule behind the no-speech
/// classification, and the Japanese/content gates.
@Suite("FileImportMapper", Tier2Trait())
struct FileImportMapperTests {

    private func segment(_ text: String, _ t0: Int32, _ t1: Int32) -> DecodedSegment {
        DecodedSegment(text: text, t0cs: t0, t1cs: t1)
    }

    @Test("segments stable-sort by start and rebase onto the piece timeline")
    func sortsAndRebases() {
        var mapper = FileImportMapper()

        let sentences = mapper.map(
            segments: [
                segment("二番目", 200, 300),
                segment("一番目", 50, 150),
                segment("同刻", 50, 120)
            ],
            pieceStartS: 10,
            anchorS: 0.25
        )

        #expect(mapper.rawCount == 3)
        #expect(sentences.map(\.text) == ["一番目", "同刻", "二番目"])
        #expect(sentences.map(\.index) == [0, 1, 2])
        #expect(sentences[0].startS == 10.75)
        #expect(sentences[0].endS == 11.75)
        #expect(sentences[0].lang == "ja")
    }

    @Test("raw count includes gated and invalid-timing segments, excludes empty text")
    func rawCountRule() {
        var mapper = FileImportMapper()

        let sentences = mapper.map(
            segments: [
                segment("hello", 0, 100),
                segment("壊れた時刻", 300, 300),
                segment("   ", 400, 500),
                segment("・・・", 600, 700),
                segment("-5から", -5, 100)
            ],
            pieceStartS: 0,
            anchorS: 0
        )

        #expect(mapper.rawCount == 4)
        #expect(sentences.isEmpty)
    }

    @Test("indexes continue across pieces within one run")
    func indexesContinueAcrossPieces() {
        var mapper = FileImportMapper()

        _ = mapper.map(segments: [segment("一つ目", 0, 100)], pieceStartS: 0, anchorS: 0)
        let second = mapper.map(
            segments: [segment("二つ目", 0, 100)], pieceStartS: 5, anchorS: 0
        )

        #expect(second.first?.index == 1)
        #expect(second.first?.startS == 5)
    }
}
