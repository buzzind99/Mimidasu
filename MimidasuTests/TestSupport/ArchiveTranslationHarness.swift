import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Shared fixtures for the archive-translation suites: the
/// `AppModelArchiveTranslation` harness (a finalized three-sentence archive
/// stored target `fr`, open in the pane, plus the scripted engine doubles
/// and toast/run predicates), and the `ArchiveTranslationJob` suite's
/// recorder/gate/engine doubles.
@MainActor
struct ArchiveTranslationSUT {
    let model: AppModel
    let store: ArchiveStore
    let id: Int64
}

/// Session metadata for a seeded archive whose stored target is `target`.
func archiveMetadata(target: String = "fr", startedAt: TimeInterval = 1_000_000) -> SessionMetadata {
    testMetadata(target: target, startedAt: startedAt)
}

/// A stored sentence whose span follows its index.
func archiveSentence(_ index: Int, text: String) -> Sentence {
    testSentence(index, text: text, startS: Double(index), span: 1)
}

/// The open archive's row for `index`. A missing row is a test bug: record
/// the failure instead of crashing the suite, and hand back an empty
/// sentence so the test can finish reporting.
@MainActor
func entrySentence(in model: AppModel, at index: Int) -> Sentence {
    if let entry = model.pane.entries.first(where: { entry in entry.sentence.index == index }) {
        return entry.sentence
    }
    Issue.record("no transcript entry at sentence index \(index)")
    return Sentence(index: index, startS: 0, endS: 0, lang: "ja", text: "")
}

/// The three rows a full `fr` run of the default fixture lands, in sentence
/// order.
let expectedFRLandings: [[SentenceTranslation]] = [
    [SentenceTranslation(lang: "fr", text: "T:こんにちは", engine: .google)],
    [SentenceTranslation(lang: "fr", text: "T:さようなら", engine: .google)],
    [SentenceTranslation(lang: "fr", text: "T:おはよう", engine: .google)]
]

/// Seeds a finalized three-sentence archive (stored target `fr`) open in the
/// pane; `translations` seeds pre-existing rows by sentence index.
@MainActor
func makeSUT(
    suite: String = "test.AppModelArchiveTranslation",
    sentences: [String] = ["こんにちは", "さようなら", "おはよう"],
    target: String = "fr",
    translations: [Int: String] = [:]
) async -> ArchiveTranslationSUT {
    let store = isolatedArchive()
    var id: Int64?
    for (index, text) in sentences.enumerated() {
        id = store.append(
            sentence: archiveSentence(index, text: text), sessionID: id, metadata: archiveMetadata(target: target)
        )
    }
    let finalized = id ?? -1
    for (index, text) in translations {
        store.upsert(
            translation: SentenceTranslation(lang: target, text: text),
            index: index, session: finalized
        )
    }
    store.finalize(session: finalized, durationMS: 60000, saved: false)

    let model = makeIdleModel(suite: suite, archive: store)
    await model.initialModelCheck?.value
    model.openArchiveSession(id: finalized)
    return ArchiveTranslationSUT(model: model, store: store, id: finalized)
}

/// Appends one finalized archive (stored target `fr` unless given) to
/// `store` and returns its id — the second pane the cross-archive tests
/// swap to.
@MainActor
func appendArchive(
    to store: ArchiveStore, sentences: [String] = ["bonjour"], target: String = "fr"
) -> Int64 {
    var id: Int64?
    for (index, text) in sentences.enumerated() {
        id = store.append(
            sentence: archiveSentence(index, text: text), sessionID: id, metadata: archiveMetadata(target: target)
        )
    }
    let finalized = id ?? -1
    store.finalize(session: finalized, durationMS: 60000, saved: false)
    return finalized
}

/// Installs a factory returning `engine` for one provider and nil for
/// the rest, and stores a key for that provider — the test stand-in for a
/// stored key, which the archive plan routes external engines on.
@MainActor
func install(
    _ engine: ScriptedArchiveEngine, for provider: TranslationProvider, on model: AppModel
) {
    try? model.translationSettings.saveKey("sk-test-\(provider.rawValue)", for: provider)
    model.retranslate.retranslateEngineFactory = { requested, _ in requested == provider ? engine : nil }
}

@MainActor
func archiveToast(_ model: AppModel) -> ToastCenter.Toast? {
    model.toasts.toasts.first { toast in toast.key == ToastKey.archiveTranslation }
}

@MainActor
func retranslateToast(_ model: AppModel) -> ToastCenter.Toast? {
    model.toasts.toasts.first { toast in toast.key == ToastKey.retranslate }
}

/// The run's terminal predicate: the expected translate count landed and
/// the job slot released.
@MainActor
func runFinished(_ model: AppModel, translated: Int) -> Bool {
    model.archiveTranslationJob.translatedCount == translated
        && !model.archiveTranslationRunning
}

// MARK: - Fixtures

/// The job suites' seeds: `count` sentences with indexes 0..<count and texts
/// "s0"…"sN", bundled into a request.
@MainActor
enum ArchiveTranslationJobFixtures {
    static func makeSentences(_ count: Int) -> [Sentence] {
        (0 ..< count).map { index in
            Sentence(
                index: index, startS: Double(index), endS: Double(index) + 1,
                lang: "ja", text: "s\(index)"
            )
        }
    }

    static func makeRequest(
        sentenceCount: Int = 3,
        translated: Set<Int> = [],
        scope: ArchiveTranslationJob.Scope = .missing,
        engine: RetranslateEngine = .google,
        lang: String = "en",
        sessionID: Int64 = 42
    ) -> ArchiveTranslationJob.Request {
        ArchiveTranslationJob.Request(
            sessionID: sessionID,
            lang: lang,
            engine: engine,
            sentences: makeSentences(sentenceCount),
            translated: translated,
            scope: scope
        )
    }

    static func makeStatus(
        sessionID: Int64 = 42,
        lang: String = "en",
        engine: RetranslateEngine = .google
    ) -> ArchiveTranslationJob.RunStatus {
        ArchiveTranslationJob.RunStatus(
            sessionID: sessionID,
            lang: lang,
            engine: engine
        )
    }

    static func makeRunProgress(
        kind: TranslationEngineKind = .google,
        processed: Int = 0,
        total: Int = 3
    ) -> ArchiveTranslationJob.RunProgress {
        ArchiveTranslationJob.RunProgress(kind: kind, processed: processed, total: total)
    }
}

/// The job's event and landing sinks, kept together so a test can script a
/// one-shot cancel after the Nth landing.
@MainActor
final class Recorder {
    private(set) var events: [ArchiveTranslationJob.Event] = []
    private(set) var landedSessionIDs: [Int64] = []
    private(set) var landedIndexes: [Int] = []
    private(set) var landed: [SentenceTranslation] = []

    /// The landing ordinal that triggers `cancel` once, then defuses.
    var cancelAfterLandings: Int?
    var cancel: (@MainActor () -> Void)?

    func recordEvent(_ event: ArchiveTranslationJob.Event) {
        events.append(event)
    }

    /// Indexes whose landing reports a lost write (an upsert that failed).
    var unlandedIndexes: Set<Int> = []

    func recordLanding(
        _ sessionID: Int64, _ index: Int, _ translation: SentenceTranslation
    ) -> ArchiveTranslationJob.ArchivedLanding {
        landedSessionIDs.append(sessionID)
        landedIndexes.append(index)
        landed.append(translation)
        if landedIndexes.count == cancelAfterLandings {
            cancelAfterLandings = nil
            cancel?()
        }
        return unlandedIndexes.contains(index) ? .lostWrite : .stored(displayed: true)
    }
}
