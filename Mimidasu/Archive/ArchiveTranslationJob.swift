import Observation

/// The bulk archive-translation job: one engine per run, walking a stored
/// session's sentences in index order — filling a language's missing
/// translations or re-running a complete one as a fresh full pass. The job
/// is a main-actor state machine whose engine resolver and landing sink are
/// injected closures, so it touches neither the store, the coordinators,
/// nor SwiftUI; the app model wires all three.
@Observable
@MainActor
final class ArchiveTranslationJob {
    /// What a run translates.
    enum Scope: Equatable, Sendable {
        /// The indexes without a translation for the run's language — the
        /// fill-missing mode; a re-run resumes for free because landed rows
        /// drop out.
        case missing
        /// Every index, a fresh full pass (Retranslate).
        case all
        /// Exactly the reported failures, in index order (Retry failed).
        case failedOnly(Set<Int>)
    }

    /// One run's inputs, captured at start. `translated` is the snapshot of
    /// existing translations for `lang` — what `.missing` filters by.
    struct Request: Equatable, Sendable {
        let sessionID: Int64
        let lang: String
        let engine: RetranslateEngine
        let sentences: [Sentence]
        let translated: Set<Int>
        let scope: Scope
    }

    /// The run's engine, resolved once per run; `kind` stamps every landed
    /// result so the row's provenance marker follows.
    /// `capturedCredential` is the exact external credential the engine was
    /// built with, captured at resolution: the revocation check compares
    /// the currently stored credential against this value per sentence.
    /// Nil for on-device engines (and for test doubles that build no real
    /// credential — the walk then uses a baseline captured through the
    /// injected closure, before resolution when possible).
    enum EngineResolution: Sendable {
        case ready(
            engine: any TranslationEngine,
            kind: TranslationEngineKind,
            capturedCredential: String?
        )
        case unavailable(reason: String)
        /// The wait was cut short by the run's own cancellation: no job
        /// starts and nothing reports — the surface that would have shown
        /// it is gone.
        case cancelled
    }

    /// What the job reports: the toast surface mirrors these, tests assert
    /// them.
    enum Event: Equatable, Sendable {
        case started(total: Int)
        case progress(processed: Int, total: Int)
        /// `sessionID` and `lang` are the finishing run's own: the
        /// empty-scope path posts this without a begin, so it cannot ride
        /// `lastRun` (which still names the previous run, possibly another
        /// session's or language's).
        case finished(sessionID: Int64, lang: String, translated: Int, failedIndexes: [Int])
        case cancelled(translated: Int)
        case unavailable(reason: String)
        /// The run's external credential changed under it: sending stopped
        /// with the landed translations kept. Exactly one terminal event
        /// posts per run — a revocation is never also a finish or cancel.
        case revoked(provider: TranslationProvider?, translated: Int)
    }

    /// The job's transition state: idle, claimed, or running. Assigned only
    /// on those transitions.
    private(set) var activity: Activity = .idle

    /// The running walk's per-sentence counts. Non-nil exactly while
    /// `activity` is `.running`; cleared with it.
    private(set) var runProgress: RunProgress?

    /// The claimed run's inputs: retained from `claim` until the run ends,
    /// then cleared with the activity. Never observable.
    @ObservationIgnored private var claimedRequest: Request?

    /// The most recently begun run — inputs, resolved kind, and final
    /// counts — the summary toast's and retry-failed's read. Survives the
    /// run's end; untouched by a run that never began (empty scope,
    /// unavailable, cancelled resolution).
    private(set) var lastRun: LastRun?

    /// The run's accounting: live during the walk, final after it.
    private(set) var translatedCount = 0

    /// The run's failed indexes, in index order (the summary's retry set);
    /// in-memory only — a relaunch loses the retry affordance, never the
    /// translations.
    private(set) var failureIndexes: [Int] = []

    /// Readable so the landing sink can tell a teardown-orphaned write
    /// failure (the surface is going away) from a genuine store fault.
    private(set) var isCancelled = false

    /// The run's engine-resolution task, cancellable from `cancel()` so a
    /// resolution parked on an awaited session wait exits without polling.
    @ObservationIgnored private var resolutionTask:
        Task<ArchiveTranslationJob.EngineResolution, Never>?

    /// Resolves the run's engine — the coordinator's archive-job route.
    /// Injected by the app model; the default refuses, so an unwired job
    /// can never fly.
    @ObservationIgnored var resolveEngine:
        @MainActor (RetranslateEngine, TargetLanguage) async -> EngineResolution = { _, _ in
            .unavailable(reason: TranslationUnavailableCopy.noEngineAttached)
        }

    /// What the landing sink reports for one sentence: the store write
    /// landed (whether or not the pane still shows that session), or the
    /// write was lost.
    enum ArchivedLanding: Equatable {
        case stored(displayed: Bool)
        case lostWrite
    }

    /// Lands one fresh translation for the run's session: the caller (the app
    /// model) owns the store upsert and the row swap, and reports the
    /// outcome — a `.lostWrite` records the index as a retryable failure
    /// instead of counting success, while a stored write counts success
    /// whether or not the pane still displayed the session.
    @ObservationIgnored var land:
        @MainActor (Int64, Int, SentenceTranslation) -> ArchivedLanding =
        { _, _, _ in .stored(displayed: true) }

    /// Progress/finish notifications; nil stays silent (tests).
    @ObservationIgnored var onEvent: (@MainActor (Event) -> Void)?

    /// Reads the provider's currently stored credential. Wired by the app
    /// model alongside `credentialStillValid`. Nil only drops the fallback
    /// baseline (pre-resolution or lazy); a credential carried by the
    /// resolution still drives revocation when `credentialStillValid` is
    /// wired.
    @ObservationIgnored var captureCredential: (@MainActor (TranslationProvider) -> String?)?

    /// Compares the credential captured at resolution — or, for
    /// resolutions that carry none, the fallback captured before resolution
    /// — against the currently stored one. A rotation stops the run exactly
    /// like a deletion. The walk calls this once per sentence, so the
    /// comparison costs one secure-store read per sentence — accepted
    /// until a measurement says otherwise.
    @ObservationIgnored var credentialStillValid:
        (@MainActor (TranslationProvider, String?) -> Bool)?

    /// The credential the walk compares against: captured at resolution
    /// when the resolution carries one, else the baseline captured before
    /// resolution through the injected closure (or, with no baseline, read
    /// once after the begin). Outer nil means not yet captured; inner nil
    /// means captured while unreadable (nothing to revoke against).
    @ObservationIgnored private var capturedCredential: String??
    /// The external provider this run sends through, when it has one.
    @ObservationIgnored private var runProvider: TranslationProvider?
    /// Set when the credential check trips; dispatched ahead of cancel and
    /// finish in `finishRun` so exactly one terminal event posts.
    @ObservationIgnored private var isRevoked = false

    /// Claims the job slot synchronously for `request` — the run is visible
    /// as claimed from this instant (engine resolution included). Refused
    /// while another run is claimed or executing. Clears a cancel left over
    /// from a previous generation, so the claim is always fresh.
    func claim(_ request: Request) -> Bool {
        guard activity == .idle else { return false }
        claimedRequest = request
        activity = .claimed(RunStatus(request))
        isCancelled = false
        return true
    }

    /// Starts the claimed run: engine resolution, then the walk. Refused —
    /// no event — when no run is claimed (or one is already executing). A
    /// cancel landing during engine resolution discards the run silently:
    /// the surface that would have reported it is already gone.
    func run() async {
        guard case .claimed = activity, let request = claimedRequest else { return }
        // A cancel that landed between the claim and this task's start must
        // not arm a session or wait out an arm window.
        guard !isCancelled else {
            endActivity()
            return
        }
        let indexes = Self.indexes(for: request)
        guard !indexes.isEmpty else {
            endActivity()
            onEvent?(.finished(
                sessionID: request.sessionID, lang: request.lang,
                translated: 0, failedIndexes: []
            ))
            return
        }
        // Capture the fallback credential before resolution: a resolution
        // that reports no credential still gets a baseline from before the
        // engine was built, so a rotation landing during resolution or
        // before the first sentence revokes before anything is sent.
        let fallbackCredential = captureFallbackCredential(request)
        let resolutionTask = Task { @MainActor [weak self] in
            guard let self else { return EngineResolution.cancelled }
            return await resolveEngine(request.engine, TargetLanguage(code: request.lang))
        }
        self.resolutionTask = resolutionTask
        let resolution = await resolutionTask.value
        self.resolutionTask = nil
        guard !isCancelled else {
            endActivity()
            return
        }
        let engine: any TranslationEngine
        let resolvedKind: TranslationEngineKind
        let resolutionCredential: String?
        switch resolution {
        case let .ready(resolvedEngine, engineKind, captured):
            engine = resolvedEngine
            resolvedKind = engineKind
            resolutionCredential = captured
        case let .unavailable(reason):
            endActivity()
            onEvent?(.unavailable(reason: reason))
            return
        case .cancelled:
            endActivity()
            return
        }
        beginRun(request, kind: resolvedKind, total: indexes.count)
        installCapturedCredential(
            resolutionCredential: resolutionCredential, fallbackCredential: fallbackCredential
        )
        await translateAll(indexes, of: request, through: engine, kind: resolvedKind)
        finishRun()
    }

    /// Cooperative cancel: no new sentence starts; whatever is airborne
    /// finishes and lands. A resolution still armed or waiting on its
    /// session is cancelled outright — it produced no run to finish.
    func cancel() {
        isCancelled = true
        resolutionTask?.cancel()
    }

    // MARK: - Run internals

    private func beginRun(_ request: Request, kind: TranslationEngineKind, total: Int) {
        lastRun = LastRun(request: request, kind: kind, total: total, processed: 0)
        translatedCount = 0
        failureIndexes = []
        capturedCredential = nil
        isRevoked = false
        runProvider = kind.provider
        activity = .running(RunStatus(request))
        runProgress = RunProgress(kind: kind, processed: 0, total: total)
        onEvent?(.started(total: total))
    }

    /// Walks the run's indexes, one engine call at a time, publishing
    /// progress per completed sentence.
    private func translateAll(
        _ indexes: [Int], of request: Request,
        through engine: any TranslationEngine, kind: TranslationEngineKind
    ) async {
        let sentenceByIndex = Dictionary(
            uniqueKeysWithValues: request.sentences.map { sentence in (sentence.index, sentence) }
        )
        let total = indexes.count
        for index in indexes {
            if isCancelled || Task.isCancelled {
                break
            }
            if credentialRevoked() {
                break
            }
            guard let sentence = sentenceByIndex[index] else { continue }
            if await translateOne(sentence, of: request, through: engine, kind: kind) {
                break
            }
            let processed = translatedCount + failureIndexes.count
            runProgress = RunProgress(kind: kind, processed: processed, total: total)
            onEvent?(.progress(processed: processed, total: total))
        }
    }

    /// One engine call. Returns true when the loop must stop without a
    /// progress publication (a cancellation of this job or its task); a
    /// failed call — including a lost store write — is recorded and the
    /// walk continues.
    private func translateOne(
        _ sentence: Sentence, of request: Request,
        through engine: any TranslationEngine, kind: TranslationEngineKind
    ) async -> Bool {
        do {
            let results = try await engine.translate([sentence.text])
            guard let text = results.first, !text.isEmpty else {
                throw TranslationEngineError.badResponse(
                    TranslationUnavailableCopy.emptyTranslationResult
                )
            }
            // A result that arrived after a cancel still lands: partial
            // results stay stored, and a fill-missing re-run resumes for
            // free. Job accounting counts store writes: a stored landing is
            // a success whether or not the pane still displayed it, and a
            // lost write makes the sentence a retryable failure instead of
            // a phantom success.
            let landing = land(
                request.sessionID, sentence.index,
                SentenceTranslation(lang: request.lang, text: text, engine: kind)
            )
            if case .stored = landing {
                translatedCount += 1
            } else {
                failureIndexes.append(sentence.index)
            }
            return false
        } catch is CancellationError {
            // An engine-reported cancellation without a cancel request is
            // just one sentence's failure — only a real cancel stops the
            // walk.
            guard isCancelled || Task.isCancelled else {
                failureIndexes.append(sentence.index)
                return false
            }
            return true
        } catch {
            failureIndexes.append(sentence.index)
            return false
        }
    }

    /// The per-sentence credential recheck (external runs only): compares
    /// the currently stored credential against the one captured at
    /// resolution (see `EngineResolution`) — or the baseline captured before
    /// resolution, lazily through the injected closure only when nothing was
    /// captured yet. A captured-but-unreadable credential never revokes —
    /// there is nothing to compare against.
    private func credentialRevoked() -> Bool {
        guard let provider = runProvider, let credentialStillValid else { return false }
        if capturedCredential == nil, let captureCredential {
            capturedCredential = .some(captureCredential(provider))
        }
        guard let captured = capturedCredential ?? nil,
              !credentialStillValid(provider, captured)
        else { return false }
        isRevoked = true
        return true
    }

    /// The baseline credential captured before resolution for an external
    /// request when the capture closure is wired. Outer nil means no
    /// baseline was taken; inner nil means the read came back empty
    /// (unreadable), which never revokes.
    private func captureFallbackCredential(_ request: Request) -> String?? {
        guard let provider = request.engine.provider, let captureCredential else { return nil }
        return .some(captureCredential(provider))
    }

    /// Installs the credential the walk compares against, before its first
    /// check: a rotation landing between resolution and the first sentence
    /// then revokes before anything is sent on the replaced credential. The
    /// resolution's own capture wins; a resolution carrying none uses the
    /// pre-resolution baseline, and only an unwired capture falls back to
    /// reading once after the begin.
    private func installCapturedCredential(
        resolutionCredential: String?, fallbackCredential: String??
    ) {
        if let resolutionCredential {
            capturedCredential = .some(resolutionCredential)
        } else if let fallbackCredential {
            capturedCredential = .some(fallbackCredential)
        } else if let runProvider, let captureCredential {
            capturedCredential = .some(captureCredential(runProvider))
        }
    }

    private func finishRun() {
        if let progress = runProgress {
            lastRun?.processed = progress.processed
        }
        // The finishing run's session and language, captured before the
        // activity winds down: the claim and `lastRun` (set by `beginRun`)
        // agree here.
        let sessionID = claimedRequest?.sessionID ?? lastRun?.request.sessionID
        let lang = claimedRequest?.lang ?? lastRun?.request.lang ?? ""
        endActivity()
        // Revocation dispatches first: exactly one terminal event posts,
        // and a credential trip is never reported as a finish or a cancel.
        if isRevoked {
            onEvent?(.revoked(provider: runProvider, translated: translatedCount))
        } else if isCancelled || Task.isCancelled {
            onEvent?(.cancelled(translated: translatedCount))
        } else if let sessionID {
            onEvent?(.finished(
                sessionID: sessionID, lang: lang, translated: translatedCount,
                failedIndexes: failureIndexes
            ))
        }
    }

    /// The one return to idle: clears the transition, its per-tick progress,
    /// and the claim's retained inputs together.
    private func endActivity() {
        activity = .idle
        runProgress = nil
        claimedRequest = nil
    }

    /// A run's indexes in sentence order — the scope computation, pure and
    /// pinned by tests.
    static func indexes(for request: Request) -> [Int] {
        let all = request.sentences.map(\.index)
        switch request.scope {
        case .missing:
            return all.filter { index in !request.translated.contains(index) }
        case .all:
            return all
        case let .failedOnly(failed):
            return all.filter { index in failed.contains(index) }
        }
    }
}
