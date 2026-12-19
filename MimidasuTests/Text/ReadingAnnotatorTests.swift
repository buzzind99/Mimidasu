@testable import Mimidasu
import Synchronization
import Testing

// MARK: - Guards and caching

@Suite("ReadingAnnotator input guards", Tier2Trait())
struct ReadingAnnotatorGuardTests {

    @Test("returns nil for empty and whitespace-only input", arguments: ["", "   ", "\n\t "], [true, false])
    func nilForEmpty(text: String, caching: Bool) {
        let annotator = makeAnnotator([])

        let segments = annotator.segments(for: text, caching: caching)

        #expect(segments == nil)
    }

    @Test("re-probes after the tokenizer becomes available instead of pinning the degraded render")
    func unavailableRuntimeIsNotCached() throws {
        let ready = Mutex(false)
        let annotator = ReadingAnnotator(
            tokenize: { text in
                guard ready.withLock({ flag in flag }) else { return nil }
                return tokens([text], readings: [nil])
            },
            readingFallback: { _ in nil },
            headwordGate: { _ in true }
        )

        #expect(annotator.segments(for: "こんにちは")?.isEmpty == true)

        ready.withLock { flag in flag = true }
        let segments = try #require(annotator.segments(for: "こんにちは"))
        #expect(!segments.isEmpty)
    }

    @Test("renders an all-plain run when the runtime returns no tokens")
    func emptyWhenNoTokens() {
        let annotator = makeAnnotator([])

        let segments = annotator.segments(for: "こんにちは")

        #expect(describe(segments) == [["こんにちは", "こんにちは", nil]])
    }

    @Test("caches segments: a repeated call replays the same values")
    func cacheIdentity() throws {
        let calls = Mutex(0)
        let canned = tokens(["桜"], readings: ["さくら"])
        let annotator = ReadingAnnotator(tokenize: { _ in
            calls.withLock { count in count += 1 }
            return canned
        })

        let first = try #require(annotator.segments(for: "桜"))
        let second = try #require(annotator.segments(for: "桜"))

        #expect(describe(first) == [["桜", "sakura", "さくら"]])
        #expect(describe(second) == describe(first))
        #expect(calls.withLock { count in count } == 1)
    }

    @Test("retains more than 2,000 distinct sentences in the segment cache")
    func cacheRetainsLongSession() {
        let calls = Mutex(0)
        let annotator = ReadingAnnotator(
            tokenize: { text in
                calls.withLock { count in count += 1 }
                return tokens([text], readings: [nil])
            },
            readingFallback: { _ in nil },
            headwordGate: { _ in true }
        )
        let sentences = (0 ..< 3000).map { index in "sentence-\(index)" }

        for sentence in sentences {
            _ = annotator.segments(for: sentence)
        }
        #expect(calls.withLock { count in count } == 3000)

        for sentence in sentences {
            _ = annotator.segments(for: sentence)
        }
        #expect(calls.withLock { count in count } == 3000)
    }

    @Test("the segment cache is sized for a long session")
    func cacheConfiguration() {
        #expect(makeAnnotator([]).segmentCacheCountLimit == 20000)
    }

    @Test("invalidating the segment cache forces the next render to re-tokenize")
    func invalidationReTokenizes() {
        let calls = Mutex(0)
        let annotator = ReadingAnnotator(
            tokenize: { text in
                calls.withLock { count in count += 1 }
                return tokens([text], readings: [nil])
            },
            readingFallback: { _ in nil },
            headwordGate: { _ in true }
        )

        _ = annotator.segments(for: "桜")
        _ = annotator.segments(for: "桜")
        #expect(calls.withLock { count in count } == 1)

        annotator.invalidateSegmentCache()
        _ = annotator.segments(for: "桜")
        #expect(calls.withLock { count in count } == 2)
    }

    @Test("the static entry point returns the shared annotator's annotations")
    func staticEntryPointReturnsSharedAnnotations() throws {
        let segments = try #require(ReadingAnnotator.segments(for: "こんにちは"))

        let expected: [[String?]] = LiveDictionaryRuntime.isAvailable
            ? [["こんにちは", "konnichiwa", nil]]
            : []

        #expect(describe(segments) == expected)
    }

    @Test("the static uncached entry point skips the store and returns the same annotations")
    func staticCachingEntryPointReturnsSharedAnnotations() throws {
        let segments = try #require(ReadingAnnotator.segments(for: "こんにちは", caching: false))

        let expected: [[String?]] = LiveDictionaryRuntime.isAvailable
            ? [["こんにちは", "konnichiwa", nil]]
            : []

        #expect(describe(segments) == expected)
    }

    @Test("uncached requests re-run the pipeline and skip the store")
    func uncachedPathReexecutes() throws {
        let calls = Mutex(0)
        let canned = tokens(["桜"], readings: ["さくら"])
        let annotator = ReadingAnnotator(tokenize: { _ in
            calls.withLock { count in count += 1 }
            return canned
        })

        let first = try #require(annotator.segments(for: "桜", caching: false))
        let second = try #require(annotator.segments(for: "桜", caching: false))

        #expect(calls.withLock { count in count } == 2)
        #expect(first.first !== second.first)
    }
}

// MARK: - Annotations

@Suite("ReadingAnnotator annotations", Tier2Trait())
struct ReadingAnnotatorAnnotationTests {

    @Test("omits furigana for kana-only surfaces even when a reading exists")
    func furiganaOnlyForKanjiSurfaces() throws {
        let annotator = makeAnnotator([token("です", start: 0, reading: "です")])

        let segments = try #require(annotator.segments(for: "です"))

        #expect(describe(segments) == [["です", "desu", nil]])
    }

    @Test("renders a stranded sokuon interjection as the glottal apostrophe",
          arguments: [("あっ", "a'"), ("えっ", "e'"), ("はっ", "ha'"), ("おっ", "o'")])
    func strandedInterjection(surface: String, expected: String) throws {
        let annotator = makeAnnotator([token(surface, start: 0, reading: surface)])

        let segments = try #require(annotator.segments(for: surface))

        #expect(describe(segments) == [[surface, expected, nil]])
    }

    @Test("keeps a stranded sokuon before punctuation as the glottal apostrophe")
    func strandedInterjectionWithPunctuation() throws {
        let annotator = makeAnnotator(tokens(["あっ", "！"], readings: ["あっ", nil]))

        let segments = try #require(annotator.segments(for: "あっ！"))

        #expect(describe(segments) == [["あっ", "a'", nil], ["！", "！", nil]])
    }

    @Test("reads particles by function, not by dictionary reading",
          arguments: [("は", "wa"), ("へ", "e"), ("を", "o")])
    func particleOverride(particle: String, expected: String) throws {
        let annotator = makeAnnotator([token(particle, start: 0, reading: particle)])

        let segments = try #require(annotator.segments(for: particle))

        #expect(describe(segments) == [[particle, expected, nil]])
    }

    @Test("does not override the katakana lookalike (ハ → ha)")
    func katakanaNotOverridden() throws {
        let annotator = makeAnnotator([token("ハ", start: 0, reading: "ハ")])

        let segments = try #require(annotator.segments(for: "ハ"))

        #expect(describe(segments) == [["ハ", "ha", nil]])
    }

    @Test("uses the established loanword spelling for 抹茶")
    func matchaLexicalOverride() throws {
        let annotator = makeAnnotator([token("抹茶", start: 0, reading: "まっちゃ")])

        let segments = try #require(annotator.segments(for: "抹茶"))

        #expect(describe(segments) == [["抹茶", "matcha", "まっちゃ"]])
    }

    @Test("overrides the standalone 笑 noun reading (えみ) with the laughter reading (わら)")
    func standaloneWaraiOverridesEmi() throws {
        let annotator = makeAnnotator([token("笑", start: 0, reading: "えみ")])

        let segments = try #require(annotator.segments(for: "笑"))

        #expect(describe(segments) == [["笑", "wara", "わら"]])
    }

    @Test("overrides the fallback's standalone 笑 noun reading (えみ) with the laughter reading (わら)")
    func standaloneWaraiOverridesFallbackEmi() throws {
        let annotator = makeAnnotator([token("笑", start: 0)], readingFallback: { _ in "えみ" })

        let segments = try #require(annotator.segments(for: "笑"))

        #expect(describe(segments) == [["笑", "wara", "わら"]])
    }

    @Test("overrides the 辺 homograph reading (あたり) with the bare-surface reading (へん)")
    func standaloneHenOverridesAtari() throws {
        let annotator = makeAnnotator([token("辺", start: 0, reading: "あたり")])

        let segments = try #require(annotator.segments(for: "辺"))

        #expect(describe(segments) == [["辺", "hen", "へん"]])
    }

    @Test("overrides the fallback's 辺 homograph reading (あたり) with the bare-surface reading (へん)")
    func standaloneHenOverridesFallbackAtari() throws {
        let annotator = makeAnnotator([token("辺", start: 0)], readingFallback: { _ in "あたり" })

        let segments = try #require(annotator.segments(for: "辺"))

        #expect(describe(segments) == [["辺", "hen", "へん"]])
    }

    /// Single dictionary entries carrying an etymological particle は still
    /// read it as the particle "wa" (segmented で+は contexts hit the
    /// bare-particle override instead).
    @Test("reads the fused particle in single-token conjunctions as wa",
          arguments: [
              ("それでは", "soredewa"),
              ("では", "dewa"),
              ("または", "matawa")
          ])
    func fusedConjunctionParticles(input: String, expected: String) throws {
        let annotator = makeAnnotator([token(input, start: 0, reading: input)])

        let segments = try #require(annotator.segments(for: input))

        #expect(describe(segments) == [[input, expected, nil]])
    }

    @Test("self-transcribes entry-less non-kana tokens unannotated",
          arguments: [("𠮷", "𠮷"), ("。", "。"), ("H", "H"), ("亜かな", "亜かな")])
    func readingLessSelfTranscribed(surface: String, romaji: String) throws {
        let annotator = makeAnnotator([token(surface, start: 0)])

        let segments = try #require(annotator.segments(for: surface))

        #expect(describe(segments) == [[surface, romaji, nil]])
    }

    @Test("kana-only tokens without a reading read themselves",
          arguments: [("かな", "kana"), ("カタカナ", "katakana"), ("っ", "'")])
    func kanaSelfReading(surface: String, romaji: String) throws {
        let annotator = makeAnnotator([token(surface, start: 0)])

        let segments = try #require(annotator.segments(for: surface))

        #expect(describe(segments) == [[surface, romaji, nil]])
    }

    @Test("furigana walks the surface for conjugated tokens (見た/みた)")
    func conjugatedFurigana() throws {
        let annotator = makeAnnotator([token("見た", start: 0, reading: "みた")])

        let segments = try #require(annotator.segments(for: "見た"))

        #expect(describe(segments) == [["見た", "mita", "みた"]])
    }

    @Test("folds katakana surfaces onto the hiragana reading for furigana")
    func katakanaFuriganaAlignment() throws {
        let annotator = makeAnnotator([token("ゲーム版", start: 0, reading: "げーむばん")])

        let segments = try #require(annotator.segments(for: "ゲーム版"))

        #expect(describe(segments) == [["ゲーム版", "geemuban", "げーむばん"]])
    }

    @Test("quirky readings that don't walk the surface fall back to whole-surface furigana")
    func quirkyReadingFallback() throws {
        let annotator = makeAnnotator([token("買った", start: 0, reading: "かう")])

        let segments = try #require(annotator.segments(for: "買った"))

        #expect(describe(segments) == [["買った", "kau", "かう"]])
    }

    @Test("falls back to the surface romaji when the reading can't convert")
    func unmappableReadingFallsBackToSurface() throws {
        let annotator = makeAnnotator([token("漢", start: 0, reading: "漢字")])

        let segments = try #require(annotator.segments(for: "漢"))

        #expect(describe(segments) == [["漢", "漢", "漢字"]])
    }

    // MARK: - Cross-token sokuon gemination

    @Test("merges a stem-final sokuon with the geminating next token",
          arguments: [
              ([("言っ", "いっ"), ("て", "て")],
               [["言って", "itte", "いって"]]),
              ([("なかっ", nil), ("た", nil)],
               [["なかった", "nakatta", nil]]),
              ([("行っ", "いっ"), ("ちゃ", "ちゃ")],
               [["行っちゃ", "iccha", "いっちゃ"]])
          ])
    func sokuonMergesWithNextToken(
        pair: [(String, String?)], expected: [[String?]]
    ) throws {
        let annotator = makeAnnotator(tokens(pair.map(\.0), readings: pair.map(\.1)))

        let segments = try #require(annotator.segments(for: pair.map(\.0).joined()))

        #expect(describe(segments) == expected)
    }

    @Test("a sokuon before a vowel-initial token stays stranded (glottal apostrophe)")
    func sokuonBeforeVowelDoesNotMerge() throws {
        let annotator = makeAnnotator(tokens(["言っ", "あ"], readings: ["いっ", "あ"]))

        let segments = try #require(annotator.segments(for: "言っあ"))

        #expect(describe(segments) == [["言っ", "i'", "いっ"], ["あ", "a", nil]])
    }

    @Test("a sokuon before an overridden particle stays stranded")
    func sokuonBeforeParticleDoesNotMerge() throws {
        let annotator = makeAnnotator(tokens(["言っ", "は"], readings: ["いっ", "は"]))

        let segments = try #require(annotator.segments(for: "言っは"))

        #expect(describe(segments) == [["言っ", "i'", "いっ"], ["は", "wa", nil]])
    }

    @Test("a sokuon before a numeral token stays stranded (no merge into the number)")
    func sokuonBeforeNumeralDoesNotMerge() throws {
        let annotator = makeAnnotator(tokens(["言っ", "六"], readings: ["いっ", "ろく"]))

        let segments = try #require(annotator.segments(for: "言っ六"))

        #expect(describe(segments) == [["言っ", "i'", "いっ"], ["六", "roku", "ろく"]])
    }

    @Test("an overlapping token after a sokuon does not merge")
    func sokuonWithOverlappingNextTokenDoesNotMerge() throws {
        let annotator = makeAnnotator([
            token("言っ", start: 0, reading: "いっ"),
            token("って", start: 1, reading: "って")
        ])

        let segments = try #require(annotator.segments(for: "言って"))

        #expect(describe(segments) == [["言っ", "i'", "いっ"], ["って", "tte", nil]])
    }

    @Test("a sokuon merges across a whitespace gap (ASR word spacing)",
          arguments: [
              ([("言っ", "いっ"), ("て", "て")],
               [["言っ て", "itte", "いって"]]),
              ([("なかっ", nil), ("た", nil)],
               [["なかっ た", "nakatta", nil]])
          ])
    func sokuonMergesAcrossWhitespaceGap(
        pair: [(String, String?)], expected: [[String?]]
    ) throws {
        let annotator = makeAnnotator([
            token(pair[0].0, start: 0, reading: pair[0].1),
            token(pair[1].0, start: pair[0].0.unicodeScalars.count + 1, reading: pair[1].1)
        ])

        let segments = try #require(annotator.segments(for: pair[0].0 + " " + pair[1].0))

        #expect(describe(segments) == expected)
    }

    @Test("a sokuon chain merges across whitespace gaps into one segment (ASR word spacing)")
    func sokuonChainMergesAcrossWhitespaceGaps() throws {
        let annotator = makeAnnotator([
            token("なっ", start: 0, reading: "なっ"),
            token("ちゃっ", start: 3, reading: "ちゃっ"),
            token("てる", start: 7, reading: "てる")
        ])

        let segments = try #require(annotator.segments(for: "なっ ちゃっ てる"))

        #expect(describe(segments) == [["なっ ちゃっ てる", "nacchatteru", nil]])
    }

    @Test("a sokuon chain stops at a token that cannot geminate")
    func sokuonChainStopsAtNonGeminableToken() throws {
        let annotator = makeAnnotator([
            token("なっ", start: 0, reading: "なっ"),
            token("ちゃっ", start: 3, reading: "ちゃっ"),
            token("あ", start: 7, reading: "あ")
        ])

        let segments = try #require(annotator.segments(for: "なっ ちゃっ あ"))

        #expect(describe(segments) == [
            ["なっ ちゃっ", "naccha'", nil], [" ", " ", nil], ["あ", "a", nil]
        ])
    }

    @Test("a sokuon token separated from the next by a non-whitespace gap stays stranded")
    func sokuonAcrossNonWhitespaceGapDoesNotMerge() throws {
        let annotator = makeAnnotator([
            token("言っ", start: 0, reading: "いっ"),
            token("て", start: 3, reading: "て")
        ])

        let segments = try #require(annotator.segments(for: "言っ、て"))

        #expect(describe(segments) == [["言っ", "i'", "いっ"], ["、", "、", nil], ["て", "te", nil]])
    }

    @Test("a trailing sokuon token has nothing to geminate with")
    func trailingSokuonStaysStranded() throws {
        let annotator = makeAnnotator(tokens(["そう", "言っ"], readings: ["そう", "いっ"]))

        let segments = try #require(annotator.segments(for: "そう言っ"))

        #expect(describe(segments) == [["そう", "sou", nil], ["言っ", "i'", "いっ"]])
    }
}

// MARK: - Lemma carry-through

@Suite("ReadingAnnotator lemma carry-through", Tier2Trait())
struct ReadingAnnotatorLemmaTests {

    @Test("carries the token's base form and part of speech onto the segment")
    func lemmaAndPosCarriedThrough() throws {
        let annotator = makeAnnotator([token("食べた", start: 0, reading: "たべた", base: "食べる", pos: "動詞")])

        let segments = try #require(annotator.segments(for: "食べた"))

        #expect(segments.map(\.lemma) == ["食べる"])
        #expect(segments.map(\.pos) == ["動詞"])
    }

    @Test("the merged sokuon span carries the first token's lemma and part of speech")
    func sokuonMergeCarriesLemma() throws {
        let annotator = makeAnnotator([
            token("言っ", start: 0, reading: "いっ", base: "言う", pos: "動詞"),
            token("て", start: 2, reading: "て", base: "て", pos: "助詞")
        ])

        let segments = try #require(annotator.segments(for: "言って"))

        #expect(segments.map(\.surface) == ["言って"])
        #expect(segments.map(\.lemma) == ["言う"])
        #expect(segments.map(\.pos) == ["動詞"])
    }

    @Test("a sokuon merge across a whitespace gap carries the first token's lemma")
    func sokuonMergeAcrossWhitespaceCarriesLemma() throws {
        let annotator = makeAnnotator([
            token("言っ", start: 0, reading: "いっ", base: "言う", pos: "動詞"),
            token("て", start: 3, reading: "て", base: "て", pos: "助詞")
        ])

        let segments = try #require(annotator.segments(for: "言っ て"))

        #expect(segments.map(\.surface) == ["言っ て"])
        #expect(segments.map(\.lemma) == ["言う"])
    }

    @Test("numeral runs stay lemma-less even with a lexicon base form")
    func numeralRunStaysNil() throws {
        let annotator = makeAnnotator([token("三", start: 0, reading: "さん", base: "三", pos: "名詞")])

        let segments = try #require(annotator.segments(for: "三"))

        #expect(describe(segments) == [["三", "san", "さん"]])
        #expect(segments.map(\.lemma) == [nil])
        #expect(segments.map(\.pos) == [nil])
    }

    @Test("entry-less tokens carry no lemma or part of speech")
    func unknownTokenStaysNil() throws {
        let annotator = makeAnnotator([token("𠮷", start: 0)])

        let segments = try #require(annotator.segments(for: "𠮷"))

        #expect(describe(segments) == [["𠮷", "𠮷", nil]])
        #expect(segments.map(\.lemma) == [nil])
        #expect(segments.map(\.pos) == [nil])
    }

    @Test("plain gap runs stay lemma-less while token segments keep theirs")
    func whitespaceGapFoldingPreserved() throws {
        let annotator = makeAnnotator([
            token("そう", start: 0, reading: "そう", base: "そう", pos: "名詞"),
            token("言っ", start: 3, reading: "いっ", base: "言う", pos: "動詞")
        ])

        let segments = try #require(annotator.segments(for: "そう 言っ"))

        #expect(segments.map(\.surface) == ["そう", " ", "言っ"])
        #expect(segments.map(\.lemma) == ["そう", nil, "言う"])
        #expect(segments.map(\.pos) == ["名詞", nil, "動詞"])
    }
}

// MARK: - JMDict reading fallback

/// Kanji surfaces the tokenizer lexicon can't read (IPADIC has no standalone
/// entry for 圧, 灼, …) consult the injected fallback.
@Suite("ReadingAnnotator JMDict reading fallback", Tier2Trait())
struct ReadingAnnotatorFallbackTests {

    @Test("annotates an entry-less kanji token with the fallback reading")
    func fallbackReadingAnnotated() throws {
        let annotator = makeAnnotator(
            [token("圧", start: 0)],
            readingFallback: { _ in "あつ" }
        )

        let segments = try #require(annotator.segments(for: "圧"))

        #expect(describe(segments) == [["圧", "atsu", "あつ"]])
    }

    @Test("the fallback reading aligns across a multi-kanji surface")
    func fallbackReadingAlignsMultiKanji() throws {
        let annotator = makeAnnotator(
            [token("灼熱", start: 0)],
            readingFallback: { _ in "しゃくねつ" }
        )

        let segments = try #require(annotator.segments(for: "灼熱"))

        #expect(describe(segments) == [["灼熱", "shakunetsu", "しゃくねつ"]])
    }

    @Test("a fallback miss stays self-transcribed and unannotated")
    func fallbackMissStaysUnannotated() throws {
        let annotator = makeAnnotator(
            [token("圧", start: 0)],
            readingFallback: { _ in nil }
        )

        let segments = try #require(annotator.segments(for: "圧"))

        #expect(describe(segments) == [["圧", "圧", nil]])
    }

    @Test("tokens with a dictionary reading never consult the fallback")
    func fallbackNotConsultedWhenRead() throws {
        let consulted = Mutex(false)
        let annotator = makeAnnotator(
            [token("桜", start: 0, reading: "さくら")],
            readingFallback: { _ in
                consulted.withLock { flag in flag = true }
                return nil
            }
        )

        let segments = try #require(annotator.segments(for: "桜"))

        #expect(describe(segments) == [["桜", "sakura", "さくら"]])
        #expect(!consulted.withLock { flag in flag })
    }

    @Test("kana-only tokens without a reading read themselves, never the fallback")
    func fallbackNotConsultedForKana() throws {
        let consulted = Mutex(false)
        let annotator = makeAnnotator(
            [token("かな", start: 0)],
            readingFallback: { _ in
                consulted.withLock { flag in flag = true }
                return "ゆき"
            }
        )

        let segments = try #require(annotator.segments(for: "かな"))

        #expect(describe(segments) == [["かな", "kana", nil]])
        #expect(!consulted.withLock { flag in flag })
    }
}

// MARK: - Fallback reading cache

@Suite("ReadingAnnotator fallback cache", Tier2Trait())
struct ReadingAnnotatorFallbackCacheTests {

    @Test("reports an untouched surface as not cached")
    func untouchedSurfaceIsNotCached() {
        let cache = ReadingAnnotator.ReadingFallbackCache()

        #expect(cache.cachedReading(for: "圧") == .notCached)
    }

    @Test("replays a stored reading as a hit")
    func storedReadingIsAHit() {
        let cache = ReadingAnnotator.ReadingFallbackCache()

        cache.store("あつ", for: "圧")

        #expect(cache.cachedReading(for: "圧") == .hit("あつ"))
    }

    @Test("replays a stored miss as its own outcome")
    func storedMissIsAMiss() {
        let cache = ReadingAnnotator.ReadingFallbackCache()

        cache.store(nil, for: "㐂")

        #expect(cache.cachedReading(for: "㐂") == .miss)
    }
}
