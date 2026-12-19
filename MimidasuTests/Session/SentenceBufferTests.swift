@testable import Mimidasu
import Testing

/// Pins the one-final-one-sentence contract: every content-bearing ASR final
/// becomes exactly one sentence with the final's own audio span; finals with
/// no content (empty or symbol-only) emit nothing, and no text shape can split
/// or merge an emitted sentence.
@Suite("SentenceBuffer finalization", Tier2Trait())
struct SentenceBufferTests {

    // MARK: - Fixtures

    private let unpunctuatedFinal = "今日はいい天気ですね"
    private let punctuatedFinal = "今日はいい天気ですね。"
    private let shortFinal = "はい"
    private let symbolOnlyFinal = "..."
    private let oneSecondInSamples = 16000
    private let twoSecondsInSamples = 32000
    private let fourSecondsInSamples = 64000

    // MARK: - Helpers

    private func makeSUT() -> (buffer: SentenceBuffer, sink: SentenceSink) {
        let sink = SentenceSink()
        let buffer = SentenceBuffer()
        buffer.onSentence = { sentence in sink.record(sentence) }
        return (buffer, sink)
    }

    // MARK: - One final, one sentence

    @Test("emits one sentence immediately with the final's audio span")
    func emitsOneSentenceWithFinalSpan() {
        let (buffer, sink) = makeSUT()

        buffer.append(
            finalText: punctuatedFinal, startSample: twoSecondsInSamples,
            endSample: fourSecondsInSamples
        )

        #expect(
            sink.all == [
                Sentence(index: 0, startS: 2.0, endS: 4.0, lang: "ja", text: punctuatedFinal)
            ]
        )
    }

    @Test("emits an unpunctuated final without waiting")
    func unpunctuatedFinalEmittedImmediately() {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: shortFinal, startSample: 0, endSample: oneSecondInSamples)

        #expect(sink.all.map(\.text) == [shortFinal])
    }

    @Test("emits each final as its own sentence with its own span")
    func eachFinalGetsItsOwnSentenceAndSpan() {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: shortFinal, startSample: 0, endSample: oneSecondInSamples)
        buffer.append(
            finalText: unpunctuatedFinal, startSample: oneSecondInSamples,
            endSample: twoSecondsInSamples
        )

        #expect(sink.all.map(\.text) == [shortFinal, unpunctuatedFinal])
        #expect(sink.all.map(\.index) == [0, 1])
        #expect(sink.all.map(\.startS) == [0.0, 1.0])
        #expect(sink.all.map(\.endS) == [1.0, 2.0])
    }

    // MARK: - No text-side splits

    /// The clause-rich final carries a `けど` and a `、` inside (the removed
    /// length cap cut it at the clause boundary); the multi-sentence final
    /// carries two inner sentence ends. Neither may split.
    @Test("never splits a final at an inner boundary", arguments: [
        "今日はとても良い天気なので散歩に行きましたけど、そのあとに買い物に出かけて晩ご飯を食べました",
        "はい。そうですね。また明日。"
    ])
    func finalNotSplitAtInnerBoundary(finalText: String) {
        let (buffer, sink) = makeSUT()

        buffer.append(
            finalText: finalText, startSample: 0, endSample: fourSecondsInSamples
        )

        #expect(sink.all.map(\.text) == [finalText])
    }

    // MARK: - Content gate

    @Test("trims surrounding whitespace from the final text")
    func trimsSurroundingWhitespace() {
        let (buffer, sink) = makeSUT()

        buffer.append(
            finalText: "  \(shortFinal)\n", startSample: 0, endSample: oneSecondInSamples
        )

        #expect(sink.all.map(\.text) == [shortFinal])
    }

    @Test("emits nothing for a contentless final", arguments: ["", " ", " \n\t", "..."])
    func contentlessFinalNotEmitted(finalText: String) {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: finalText, startSample: 0, endSample: oneSecondInSamples)

        #expect(sink.all.isEmpty)
    }

    @Test("Latin and digit finals count as content", arguments: ["abc", "600", "a1"])
    func latinDigitFinalEmitted(finalText: String) {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: finalText, startSample: 0, endSample: oneSecondInSamples)

        #expect(sink.all.map(\.text) == [finalText])
    }

    @Test("emits nothing for a final made only of kana-block marks", arguments: [
        "・・・", // middle dots
        "ーー", // long-vowel marks
        "・ー・" // mixed
    ])
    func kanaMarkOnlyFinalNotEmitted(finalText: String) {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: finalText, startSample: 0, endSample: oneSecondInSamples)

        #expect(sink.all.isEmpty)
    }

    @Test("does not consume an index for an empty final")
    func emptyFinalDoesNotConsumeIndex() {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: "", startSample: 0, endSample: oneSecondInSamples)
        buffer.append(
            finalText: shortFinal, startSample: oneSecondInSamples, endSample: twoSecondsInSamples
        )

        #expect(sink.all.map(\.index) == [0])
    }

    @Test("advances the index only for emitted sentences")
    func indexAdvancesOnlyForEmittedSentences() {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: symbolOnlyFinal, startSample: 0, endSample: oneSecondInSamples)
        buffer.append(
            finalText: shortFinal, startSample: oneSecondInSamples, endSample: twoSecondsInSamples
        )
        buffer.append(
            finalText: symbolOnlyFinal, startSample: twoSecondsInSamples,
            endSample: fourSecondsInSamples
        )
        buffer.append(
            finalText: unpunctuatedFinal, startSample: fourSecondsInSamples,
            endSample: 4 * oneSecondInSamples
        )

        #expect(sink.all.map(\.index) == [0, 1])
    }

    // MARK: - Span

    @Test("clamps an end sample that precedes the start")
    func endBeforeStartClampedToStart() {
        let (buffer, sink) = makeSUT()

        buffer.append(
            finalText: shortFinal, startSample: fourSecondsInSamples,
            endSample: twoSecondsInSamples
        )

        #expect(sink.all.first?.endS == 4.0)
    }

    @Test("japanese-script finals count as content", arguments: [
        "𠀋。", // extension B
        "々々。", // iteration marks
        "髙。", // BMP compat ideograph
        "コーヒー。" // long-vowel mark beside real kana
    ])
    func japaneseScriptFinalsEmitted(finalText: String) {
        let (buffer, sink) = makeSUT()

        buffer.append(finalText: finalText, startSample: 0, endSample: oneSecondInSamples)

        #expect(sink.all.map(\.text) == [finalText])
    }
}
