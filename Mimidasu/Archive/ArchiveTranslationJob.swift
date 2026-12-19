import Foundation
import Observation
import Synchronization

/// The bulk archive-translation job: one engine per run, translating a
/// stored session's sentences — filling a language's missing
/// translations or re-running a complete one as a fresh full pass. The
/// serial walk lands in index order; a pooled LLM run lands in
/// completion order. The job is a main-actor state machine whose engine
/// resolver and landing sink are injected closures, so it touches
/// neither the store, the coordinators, nor SwiftUI; the app model
/// wires all three.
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

    /// One pool child's result for one sentence. Children produce these
    /// without touching job state; the parent lands, records, and does the
    /// cancellation classification, which needs the job's own cancel flags.
    enum FetchOutcome: Sendable {
        case success(index: Int, text: String)
        case failure(index: Int, error: TranslationEngineError)
        /// The engine threw `CancellationError` (any cause); the parent
        /// decides whether it was the job's own cancel or one sentence's
        /// failure.
        case cancelled(index: Int)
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
    /// like a deletion. The serial walk calls this once per sentence; the
    /// pooled walk evaluates it at each refill gate before a launch and
    /// once per slice while parked in a cooldown wait, so the comparison
    /// costs one secure-store read per launch attempt — accepted until a
    /// measurement says otherwise.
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

    /// The live concurrency bound, re-read at every pool refill gate so a
    /// mid-run decrease applies at once while an increase waits for the
    /// next run. The default keeps an unwired job on the serial walk.
    @ObservationIgnored var concurrencyBound: @MainActor () -> Int = { 1 }

    /// The walk's clock for cooldown deadlines; injected so tests can hold
    /// a rate-limit freeze without real waits.
    @ObservationIgnored var now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }

    /// The cooldown wait's sleep, sliced by the caller; injected alongside
    /// `now` so tests control the freeze.
    @ObservationIgnored var sleep:
        @MainActor (Duration) async -> Void = { duration in try? await Task.sleep(for: duration) }

    /// Pooled-walk state (LLM runs only): the setting snapshot, the AIMD
    /// bound it admits right now, and the success streak that grows it.
    /// Reset by `beginRun`; never observed.
    @ObservationIgnored private var cap = 1
    @ObservationIgnored private var currentBound = 1
    @ObservationIgnored private var consecutiveSuccesses = 0

    /// The open cooldown episode's state: its deadline, whether it is
    /// still open (a probe completion closes it), its identity (probe
    /// stamps name it), and the launches stamped as its probes.
    @ObservationIgnored private var cooldownUntil: ContinuousClock.Instant?
    @ObservationIgnored private var episodeOpen = false
    @ObservationIgnored private var episodeID = 0
    @ObservationIgnored private var probeStamps: [Int: Int] = [:]

    /// Set when a quota outcome or a failed probe stops refills for the
    /// rest of the run; airborne work still drains and lands.
    @ObservationIgnored private var quotaStopped = false
    /// Mirrors the open-episode pause into published progress.
    @ObservationIgnored private var pausedForRateLimit = false
    /// The per-run rate-limit signal box the engine hook writes to.
    @ObservationIgnored private var rateLimitBox: RateLimitBox?

    /// The cooldown used when a rate-limit signal carries no hint.
    static let rateLimitCooldownDefault: TimeInterval = 10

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
        // The rate-limit hook rides this run's own engine copy and feeds
        // this run's box, so a signal pauses this run's launches only.
        // Installed on every begun run; a serial walk never consumes it.
        var engineCopy = engine
        if let box = rateLimitBox {
            engineCopy.onRateLimit = { hint in box.record(hint) }
        }
        await translateAll(indexes, of: request, through: engineCopy, kind: resolvedKind)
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
        cap = max(1, concurrencyBound())
        currentBound = min(cap, 2)
        consecutiveSuccesses = 0
        cooldownUntil = nil
        episodeOpen = false
        episodeID = 0
        probeStamps = [:]
        quotaStopped = false
        pausedForRateLimit = false
        rateLimitBox = RateLimitBox()
        runProvider = kind.provider
        activity = .running(RunStatus(request))
        runProgress = RunProgress(kind: kind, processed: 0, total: total)
        onEvent?(.started(total: total))
    }

    /// Walks the run's indexes, publishing progress per completed
    /// sentence: serially, one engine call at a time, for on-device and
    /// fixed-contract engines and a bound of 1; through the bounded
    /// pooled walk for external LLM kinds above bound 1.
    private func translateAll(
        _ indexes: [Int], of request: Request,
        through engine: any TranslationEngine, kind: TranslationEngineKind
    ) async {
        let sentenceByIndex = Dictionary(
            uniqueKeysWithValues: request.sentences.map { sentence in (sentence.index, sentence) }
        )
        let total = indexes.count
        // The pool is for external LLM kinds only: Apple sessions must
        // never see concurrent calls, and bound 1 stays the serial walk.
        // Missing sentences are pre-filtered so they never consume a slot
        // or publish progress (serial parity).
        if cap > 1, let provider = kind.provider,
           ProviderCatalog.spec(for: provider).isLLM
        {
            let pooled = indexes.compactMap { index in sentenceByIndex[index] }
            await translatePooled(
                sentences: pooled, of: request, through: engine, kind: kind, total: total
            )
            return
        }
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
            publishProgress(kind: kind, total: total)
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
            _ = recordLanding(index: sentence.index, text: text, request: request, kind: kind)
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
}

// MARK: - Pooled walk

extension ArchiveTranslationJob {
    /// The pool child's whole job: one engine call, classified. Children
    /// capture only the sentence and the engine, so nothing here can touch
    /// job state. Empty or missing results map onto the serial walk's
    /// bad-response failure; unknown errors normalize to `.network`,
    /// matching the retry ladder.
    nonisolated static func fetch(
        sentence: Sentence, through engine: any TranslationEngine
    ) async -> FetchOutcome {
        do {
            let results = try await engine.translate([sentence.text])
            guard let text = results.first, !text.isEmpty else {
                return .failure(
                    index: sentence.index,
                    error: .badResponse(TranslationUnavailableCopy.emptyTranslationResult)
                )
            }
            return .success(index: sentence.index, text: text)
        } catch is CancellationError {
            return .cancelled(index: sentence.index)
        } catch let error as TranslationEngineError {
            return .failure(index: sentence.index, error: error)
        } catch {
            return .failure(index: sentence.index, error: .network)
        }
    }

    /// Lands one translated sentence and records it in the run's counts:
    /// a stored write counts success; a lost write is a retryable failure.
    /// Shared by the serial walk and the pooled parent so the accounting
    /// exists in exactly one place.
    func recordLanding(
        index: Int, text: String, request: Request, kind: TranslationEngineKind
    ) -> Bool {
        let landing = land(
            request.sessionID, index,
            SentenceTranslation(lang: request.lang, text: text, engine: kind)
        )
        if case .stored = landing {
            translatedCount += 1
            return true
        }
        failureIndexes.append(index)
        return false
    }

    /// The one progress publisher: every publish reads the current counts
    /// and paused flag, and `runProgress` is mutated before the event
    /// fires because the handler reads it synchronously inside the event.
    func publishProgress(kind: TranslationEngineKind, total: Int) {
        let processed = translatedCount + failureIndexes.count
        runProgress = RunProgress(
            kind: kind, processed: processed, total: total,
            isPausedForRateLimit: pausedForRateLimit
        )
        onEvent?(.progress(processed: processed, total: total))
    }

    /// Moves the paused flag and republishes progress on the transition
    /// only, so repeated gates during one episode post nothing extra.
    func setPausedForRateLimit(_ paused: Bool, kind: TranslationEngineKind, total: Int) {
        guard pausedForRateLimit != paused else { return }
        pausedForRateLimit = paused
        publishProgress(kind: kind, total: total)
    }

    /// Consumes any rate-limit signal the engine hook recorded since the
    /// last consumption. The first fire with no episode open opens one:
    /// the bound halves once and launches pause job-wide. Fires during an
    /// open episode only extend the cooldown.
    func consumeRateLimitBox(kind: TranslationEngineKind, total: Int) -> Bool {
        guard let box = rateLimitBox else { return false }
        let taken = box.take()
        guard taken.fired else { return false }
        let hint = taken.hint ?? Self.rateLimitCooldownDefault
        let current = now()
        cooldownUntil = max(cooldownUntil ?? current, current + Duration.seconds(hint))
        guard !episodeOpen else { return true }
        episodeOpen = true
        episodeID += 1
        currentBound = max(1, currentBound / 2)
        consecutiveSuccesses = 0
        setPausedForRateLimit(true, kind: kind, total: total)
        return true
    }

    /// The launch gate's cooldown half: consumes pending signals first,
    /// then reports whether launching may proceed. An expired cooldown
    /// admits probe launches while its episode is still open.
    func cooldownAllowsLaunch(kind: TranslationEngineKind, total: Int) -> Bool {
        _ = consumeRateLimitBox(kind: kind, total: total)
        guard let cooldownUntil else { return true }
        return now() >= cooldownUntil
    }

    /// Re-reads the bound at a refill gate: a mid-run decrease ratchets
    /// the cap down and clamps the live bound; an increase waits for the
    /// next run, whose snapshot reads the setting afresh.
    func ratchetCapIfNeeded() {
        let live = max(1, concurrencyBound())
        if live < cap {
            cap = live
            currentBound = min(currentBound, cap)
        }
    }

    /// Stamps a launch made after an open episode's cooldown expired as a
    /// probe: its completion alone decides the episode's fate. The first
    /// probe launch also clears the paused flag.
    func registerLaunch(index: Int, kind: TranslationEngineKind, total: Int) {
        if episodeOpen, let until = cooldownUntil, now() >= until {
            probeStamps[index] = episodeID
            if pausedForRateLimit {
                setPausedForRateLimit(false, kind: kind, total: total)
            }
        }
    }

    /// Waits out a cooldown only when nothing is airborne: while children
    /// fly, their outcomes keep landing and the refill gate alone pauses
    /// launches. Sliced so a cancel, a credential rotation, or the bound
    /// lowered to 1 is seen within one slice instead of after the full
    /// cooldown.
    func waitOutCooldownIfNeeded(hasRemaining: Bool) async {
        guard hasRemaining, cap > 1, !quotaStopped else { return }
        while let until = cooldownUntil, now() < until {
            if isCancelled || Task.isCancelled || credentialRevoked() { return }
            ratchetCapIfNeeded()
            if cap <= 1 { return }
            await sleep(min(Duration.milliseconds(100), until - now()))
        }
    }

    /// Records one attempted sentence as failed and breaks the success
    /// streak the bound growth counts.
    func recordFailure(_ index: Int) {
        failureIndexes.append(index)
        consecutiveSuccesses = 0
    }

    /// Folds one pool outcome into the run, in a fixed order: consume any
    /// rate-limit signal first (so this outcome's own fires count), then
    /// apply the episode rule — a current probe's completion closes the
    /// episode and a terminal rate limit from it stops refills; a terminal
    /// rate limit with an unfired box synthesizes an episode — then land
    /// or record exactly as the serial walk recorded it.
    func processOutcome(
        _ outcome: FetchOutcome, request: Request, kind: TranslationEngineKind, total: Int
    ) {
        let fired = consumeRateLimitBox(kind: kind, total: total)
        let index = classifyEpisode(for: outcome, fired: fired, kind: kind, total: total)
        recordOutcome(outcome, index: index, request: request, kind: kind, total: total)
    }

    /// Steps one and two of outcome processing: reads the outcome's index
    /// and whether it ended rate-limited, clears its probe stamp, closes
    /// the episode and its deadline on a current probe's completion
    /// (striking the run on a terminal rate limit), or synthesizes an
    /// episode from a terminal rate limit that arrived with an unfired
    /// box. Returns the index so the recording step never re-reads it.
    func classifyEpisode(for outcome: FetchOutcome, fired: Bool, kind: TranslationEngineKind, total: Int) -> Int {
        let index: Int
        let terminalRateLimited: Bool
        switch outcome {
        case let .success(outcomeIndex, _):
            index = outcomeIndex
            terminalRateLimited = false
        case let .failure(outcomeIndex, error):
            index = outcomeIndex
            terminalRateLimited = error == .rateLimited
        case let .cancelled(outcomeIndex):
            index = outcomeIndex
            terminalRateLimited = false
        }
        let stamp = probeStamps.removeValue(forKey: index)
        if stamp == episodeID, episodeOpen {
            episodeOpen = false
            // A sibling fire may have pushed the deadline ahead during
            // the episode; the closed episode must not keep gating
            // launches on that stale instant.
            cooldownUntil = nil
            if terminalRateLimited { quotaStopped = true }
            if pausedForRateLimit { setPausedForRateLimit(false, kind: kind, total: total) }
        } else if terminalRateLimited, !fired, !episodeOpen {
            let current = now()
            cooldownUntil = max(cooldownUntil ?? current, current + Duration.seconds(Self.rateLimitCooldownDefault))
            episodeOpen = true
            episodeID += 1
            currentBound = max(1, currentBound / 2)
            consecutiveSuccesses = 0
            setPausedForRateLimit(true, kind: kind, total: total)
        }
        return index
    }

    /// Step three of outcome processing: lands or records the outcome
    /// exactly as the serial walk recorded it, streak and quota rules
    /// included, then publishes progress — except a job-cancelled outcome,
    /// which records and publishes nothing.
    func recordOutcome(_ outcome: FetchOutcome, index: Int, request: Request, kind: TranslationEngineKind, total: Int) {
        switch outcome {
        case let .success(_, text):
            let stored = recordLanding(index: index, text: text, request: request, kind: kind)
            if stored {
                consecutiveSuccesses += 1
                if consecutiveSuccesses >= 25 {
                    currentBound = min(cap, currentBound + 1)
                    consecutiveSuccesses = 0
                }
            } else {
                consecutiveSuccesses = 0
            }
            publishProgress(kind: kind, total: total)
        case let .failure(_, error):
            recordFailure(index)
            if error == .quotaExceeded {
                quotaStopped = true
            }
            publishProgress(kind: kind, total: total)
        case .cancelled:
            // A job-cancelled outcome records nothing and publishes
            // nothing — the run is ending, serial parity. Any other
            // cancellation is this sentence's failure.
            if !isCancelled, !Task.isCancelled {
                recordFailure(index)
                publishProgress(kind: kind, total: total)
            }
        }
    }

    /// The pooled walk: a sliding window of single-sentence children whose
    /// outcomes the parent lands in completion order. Refills are written
    /// out inline at all three sites (prime, per-completion, post-wait)
    /// under one guard set; the credential check runs parent-side before
    /// every launch because it mutates captured state. A cooldown gates
    /// launches only: airborne outcomes keep landing and publishing
    /// while the gate is closed.
    func translatePooled(
        sentences: [Sentence], of request: Request,
        through engine: any TranslationEngine, kind: TranslationEngineKind, total: Int
    ) async {
        await withTaskGroup(of: FetchOutcome.self) { group in
            var cursor = 0
            var inFlight = 0
            ratchetCapIfNeeded()
            while !isCancelled, !Task.isCancelled, cursor < sentences.count,
                  !credentialRevoked(), !quotaStopped, cap > 1,
                  cooldownAllowsLaunch(kind: kind, total: total), inFlight < currentBound
            {
                let sentence = sentences[cursor]
                if group.addTaskUnlessCancelled(operation: { await Self.fetch(sentence: sentence, through: engine) }) {
                    cursor += 1
                    inFlight += 1
                    registerLaunch(index: sentence.index, kind: kind, total: total)
                }
            }
            while let outcome = await group.next() {
                inFlight -= 1
                processOutcome(outcome, request: request, kind: kind, total: total)
                if inFlight > 0 {
                    ratchetCapIfNeeded()
                    while !isCancelled, !Task.isCancelled, cursor < sentences.count,
                          !credentialRevoked(), !quotaStopped, cap > 1,
                          cooldownAllowsLaunch(kind: kind, total: total), inFlight < currentBound
                    {
                        let sentence = sentences[cursor]
                        if group.addTaskUnlessCancelled(operation: { await Self.fetch(sentence: sentence, through: engine) }) {
                            cursor += 1
                            inFlight += 1
                            registerLaunch(index: sentence.index, kind: kind, total: total)
                        }
                    }
                } else {
                    await waitOutCooldownIfNeeded(hasRemaining: cursor < sentences.count)
                    ratchetCapIfNeeded()
                    while !isCancelled, !Task.isCancelled, cursor < sentences.count,
                          !credentialRevoked(), !quotaStopped, cap > 1,
                          cooldownAllowsLaunch(kind: kind, total: total), inFlight < currentBound
                    {
                        let sentence = sentences[cursor]
                        if group.addTaskUnlessCancelled(operation: { await Self.fetch(sentence: sentence, through: engine) }) {
                            cursor += 1
                            inFlight += 1
                            registerLaunch(index: sentence.index, kind: kind, total: total)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Run finish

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

/// The per-run rate-limit signal box: the engine hook writes from pool
/// children (any task), the job reads and clears it parent-side. Keeps the
/// largest hint seen since the last consumption, so a hintless fire from
/// one child cannot clobber another child's stated wait.
final class RateLimitBox: @unchecked Sendable {
    private struct State {
        var fired = false
        var maxHint: TimeInterval?
    }

    private let state = Mutex(State())

    func record(_ hint: TimeInterval?) {
        state.withLock { box in
            box.fired = true
            if let hint {
                box.maxHint = max(box.maxHint ?? hint, hint)
            }
        }
    }

    func take() -> (fired: Bool, hint: TimeInterval?) {
        state.withLock { box in
            let taken = (fired: box.fired, hint: box.maxHint)
            box.fired = false
            box.maxHint = nil
            return taken
        }
    }
}
