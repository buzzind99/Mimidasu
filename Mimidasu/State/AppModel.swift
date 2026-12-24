import Foundation
import Observation

/// Session lifecycle phases.
enum SessionPhase: Equatable {
    case needsModel
    case idle
    case starting
    case running
    /// Capture suspended while the session stays live: the IOProc is stopped,
    /// the timeline and duration freeze, and `resume()` returns to `.running`.
    case paused
    case sourceLost
    case stopping
    case failed(String)
}

/// Orchestrates capture → ASR → sentence → translation, and owns the
/// published UI state. All public state is @MainActor. The mechanics of a
/// live session (engine, capture, sentence emission, poll timer) live in
/// `SessionController`; the transcript's rows and swaps live in the
/// composed `TranscriptPane`.
@Observable
@MainActor
final class AppModel {
    /// The session-phase owner: **every** production phase write goes through
    /// it. The machine is a pure value type, so it is observed like any other
    /// stored state — a phase change invalidates the views that read it.
    private(set) var phaseMachine = SessionPhaseMachine()

    /// The session phase.
    ///
    /// Production writes go through `reducePhase(_:)`, never through this
    /// setter. The setter exists for tests, and it **never revokes the
    /// quit-time latch**: a phase write may not re-open the start gate
    /// underneath a termination in flight. A test that needs a clean slate
    /// (both latches reset) uses `forcePhaseForTesting(_:)`.
    var phase: SessionPhase {
        get { phaseMachine.phase }
        set { phaseMachine.setPhase(newValue) }
    }

    /// Test seam: force the phase and reset the machine's internal latches
    /// with it, so the latches stay coherent with the phase they describe.
    ///
    /// The explicit way to clear the quit-time latch — production has no
    /// path to it.
    func forcePhaseForTesting(_ newPhase: SessionPhase) {
        phaseMachine.setPhaseForTesting(newPhase)
    }

    /// Observed UI state
    var engineIsMock = false
    /// Why the native ASR engine is unavailable: set when a mock stands in
    /// for a failed native load, and when a Start cannot run an engine (the
    /// build refused the mock, or a chosen engine failed to prepare or open
    /// its stream). The short form labels the sidebar/Settings engine row and
    /// the description backs its tooltip. Rewritten by every engine choice and
    /// never cleared by a stop, so the reason survives until another Start
    /// resolves an engine; selecting a different model does not retire it.
    var asrEngineFailure: ASREngineError?
    /// Why English-meaning (gloss) search is unavailable in the installed
    /// JMDict database, or nil when it works. Written when the dictionary gate
    /// or the launch preparation adopts the store's verdict; the reference
    /// window's search state reads it live, so a window that opened before the
    /// asynchronous preparation landed still gains the note when it does.
    var dictionarySearchDegradedReason: String?
    var modelURL: URL?
    /// Floating subtitle overlay, shown/hidden from the sidebar's overlay
    /// button, the HUD's own close button, or the translation overlay's
    /// subtitle button; not persisted (starts hidden each launch). All
    /// writes go through the show/hide/toggle verbs below: showing applies
    /// `overlaySettings.translationOpenByDefault` to the translation
    /// overlay before its own flip posts, while hiding leaves the
    /// translation overlay's state untouched. Each actual flip posts
    /// `.mimidasuHUDVisibilityDidChange` with this model as the object.
    private(set) var hudVisible = false

    /// Translation-only companion overlay: a scrollable, bottom-pinned list
    /// of every finalized translation. Shown/hidden from the HUD's translate
    /// button, the overlay's own close button, or the sidebar's overlay
    /// master switch (which closes it); not persisted (starts hidden each
    /// launch, then follows `overlaySettings.translationOpenByDefault` at
    /// each HUD appearance — see `showHUD()`). Each actual flip posts
    /// `.mimidasuTranslationOverlayVisibilityDidChange` with this model as
    /// the object.
    private(set) var translationOverlayVisible = false

    /// Shows the subtitle overlay; the appearance also applies the
    /// translation overlay's open-by-default setting.
    func showHUD() {
        setHUDVisible(true)
    }

    /// Hides the subtitle overlay only; the translation overlay stays as-is.
    func hideHUD() {
        setHUDVisible(false)
    }

    /// Flips the subtitle overlay. A flip to shown applies the translation
    /// overlay's open-by-default setting, exactly like `showHUD()`.
    func toggleHUD() {
        setHUDVisible(!hudVisible)
    }

    /// Hides the translation-only companion overlay.
    func hideTranslationOverlay() {
        setTranslationOverlayVisible(false)
    }

    /// Flips the translation-only companion overlay.
    func toggleTranslationOverlay() {
        setTranslationOverlayVisible(!translationOverlayVisible)
    }

    /// Hides both overlays. Unlike a HUD appearance this never applies the
    /// translation overlay's open-by-default setting, so both end hidden.
    func hideOverlays() {
        setHUDVisible(false)
        setTranslationOverlayVisible(false)
    }

    /// The one HUD write path: a no-op when the value is unchanged, and on
    /// a flip to shown the translation default lands before the HUD
    /// notification posts, so observers never see the HUD up with a stale
    /// translation-overlay state.
    private func setHUDVisible(_ newValue: Bool) {
        guard newValue != hudVisible else { return }
        hudVisible = newValue
        if newValue {
            setTranslationOverlayVisible(overlaySettings.translationOpenByDefault)
        }
        NotificationCenter.default.post(name: .mimidasuHUDVisibilityDidChange, object: self)
    }

    /// The one translation-overlay write path: a no-op when unchanged,
    /// otherwise the flip posts its notification with this model as object.
    private func setTranslationOverlayVisible(_ newValue: Bool) {
        guard newValue != translationOverlayVisible else { return }
        translationOverlayVisible = newValue
        NotificationCenter.default.post(name: .mimidasuTranslationOverlayVisibilityDidChange, object: self)
    }

    /// HUD translation history cursor: the pinned sentence index while
    /// browsing older translations, or nil to follow the latest translated
    /// entry. Pinning an older entry means new translations never move the
    /// view; nil tracks the newest.
    var hudPinnedIndex: Int?
    /// True while a session start is blocked on a missing dictionary build
    /// (see `ensureDictionaryReady`). Mutated only by the preparation
    /// surface in the dictionary surface.
    var isPreparingDictionary = false
    /// Bumped when a dictionary artifact (tokenizer or JMDict) finishes
    /// preparing. The transcript reads it so rows mounted during the cold
    /// start re-annotate once the artifact is usable; the accompanying cache
    /// clear lives in `dictionaryArtifactDidBecomeReady`. Bumped once per
    /// artifact per process, on its first readiness.
    /// Internal setter: the dictionary preparation surface owns the bump.
    var dictionaryRevision = 0
    /// The artifacts whose first successful preparation this process has
    /// observed. Readiness lasts the process lifetime: preparing an artifact
    /// that is already ready (every Start adopts the store) must not clear
    /// the segment cache or bump `dictionaryRevision` again. Pure
    /// bookkeeping, never read from a view body.
    @ObservationIgnored var readyDictionaryArtifacts: Set<DictionaryArtifactKind> = []
    /// True while model discovery (resolve + SHA-256 verify) is in flight —
    /// at launch and on a Settings re-check. Start is gated on it: the
    /// verify hashes up to ~1.2 GB and must never run on the main thread.
    /// Internal setter: driven from the model-selection surface (the
    /// availability refresh lives there).
    var isCheckingModel = true

    /// The JMDict lookup engine behind dictionary taps; injectable so tests
    /// drive a fixture database (the default resolves the prepared store).
    let jmDictLookup: JMDictLookup
    /// The one tap-to-pin lifecycle: resolution dispatch, generation drops,
    /// the presentation both dictionary hosts read, fallback promotion, pager
    /// clamping, and dismissal. Its state is session-scoped — session begin
    /// and the archive pane's open/close clear it.
    let tapLookup: TapLookupSession
    /// The full-dictionary search engine behind the reference window's
    /// Dictionary mode; injectable on the same terms as `jmDictLookup`. It
    /// owns its own read-only handle rather than sharing `jmDictLookup`'s, so
    /// a long prefix scan cannot stall a tap lookup: the two only ever meet at
    /// SQLite's own file locking.
    let dictionarySearch: DictionarySearchEngine

    /// The real store operations behind the session-start dictionary gate and
    /// the gloss-search verdict the gate reports after a successful
    /// preparation. Injectable — through the initializer for the launch path,
    /// or by setting it before a Start — so a test can supply a degraded host
    /// or a failed preparation instead of touching the prepared artifacts; the
    /// default drives `DictionaryStore.shared`.
    @ObservationIgnored var dictionaryPreparation = DictionaryPreparation.shared

    /// Launch-time model discovery, spawned async in `init` (the verify is a
    /// multi-hundred-MB hash and must not stall the first frame). Internal so
    /// tests can await it before asserting on phase state.
    private(set) var initialModelCheck: Task<Void, Never>?

    /// Launch-time discard of stale staging files left behind by an
    /// interrupted update. Internal so tests can await it before starting a
    /// transfer.
    private(set) var initialStagingCleanup: Task<Void, Never>?

    /// The model resolver driving every availability refresh (launch check,
    /// selection re-resolve, Settings re-check). Injectable for tests; the
    /// default drives the real locator. Internal: invoked from the
    /// model-selection surface.
    let modelResolve: @Sendable (ASRModelChoice) -> ResolvedASRModel?

    /// Where the app's own model downloads live. Injectable so tests point the
    /// inventory at a temporary directory instead of Application Support.
    let modelFilesDirectory: URL
    /// Where an update's verified download waits before the commit move.
    /// Injectable so tests never stage inside Application Support.
    let modelStagingDirectory: URL
    /// Removes one resolved downloaded model file and forgets its verification
    /// verdict. Injectable so the refusal tests never touch Application Support.
    let modelRemove: @Sendable (ResolvedASRModel) throws -> Void
    /// Pin-aware verification verdicts consulted by the availability pass, the
    /// transfer registry, and removal. Injectable so tests never touch the
    /// shared production cache.
    let modelVerdictStore: ModelVerifier.VerdictStore
    /// The persisted one-way record of retired legacy artifacts. Injectable so
    /// tests never touch the production defaults.
    let legacyRetirement: ModelLegacyRetirement
    /// The AppModel-owned registry for every model download and update: one
    /// record and epoch per choice, its downloader, and the presentation the
    /// model cards read. Views and tests reach it through the model's model
    /// surface.
    let modelTransfers: ModelTransferRegistry

    let live = LivePartialState()
    let latency = LatencyState()
    let audioLevel = AudioLevelState()
    /// Toast stack: every error surface routes through here;
    /// cleared on session stop/teardown.
    let toasts = ToastCenter()
    /// Transient notice pill (e.g. copy confirmation); single message,
    /// auto-dismissed, cleared on session stop/teardown.
    let notices = NoticeCenter()
    let translationQueue = TranslationQueue()
    /// Non-secret translation provider settings (selected provider, hasKey
    /// flags, per-provider model overrides, test results, target language).
    /// Keys stay in `SecureKeyStoring` and are read on demand (engine
    /// construction, connection tests).
    let translationSettings: TranslationSettings
    /// Per-panel saved overlay defaults (each panel's size, anchor, offset,
    /// and locked-by-default, plus the translation panel's
    /// open-by-default) and the shared panel/background opacities. Read
    /// when a panel appears; the opacities also apply live while it is
    /// shown.
    let overlaySettings: OverlaySettings
    /// Runtime-discovered translation-target catalog (`LanguageAvailability`
    /// probe), refreshed by Settings on open; the TARGET LANGUAGE picker
    /// reads it.
    let appleTranslationAvailability = AppleTranslationAvailability()
    /// Non-secret ASR model selection (Balanced default; Lite/Full selectable);
    /// persisted across launches. Switching applies at the next session start.
    let asrModelSettings: ASRModelSettings
    /// The user's starred words, persisted in their own SQLite file and
    /// outliving sessions (unlike the tap-lookup presentation, which
    /// `wireSessionController` clears). Every mutation runs on the main
    /// actor; the transcript render path probes the store's in-memory
    /// match set, never the database.
    let favorites: FavoritesStore

    /// The session archive (SQLite): the live session persists through it
    /// sentence by sentence, and the archive window reads it. The live
    /// session's writes are queued to `liveRecording` and run off the main
    /// actor; archive-mode and bulk-run writes stay synchronous under the
    /// store's mutex. Injectable for tests: the default opens the production
    /// Application Support file.
    let archive: ArchiveStore

    /// The live session's one archive-write module over `archive`: the
    /// ordered, off-main FIFO, and the session-scoped recording row id, write
    /// window, and first-loss latch behind it. Producers hand it appends,
    /// landings, and pause ticks instead of running SQLite on the main actor;
    /// `finalizeLiveSession` finishes it before finalizing the row. Internal
    /// so tests can drive and drain it directly.
    let liveRecording: LiveRecording

    /// The archive's one cached read surface over `archive`: it owns the
    /// listed summaries, the opened session's summary, and the typed
    /// availability. UI reads only this, never the store.
    let archiveProjection: ArchiveProjection

    /// The transcript pane module: the rows the pane shows, their
    /// sentence-to-position map, the character total, the viewed archive
    /// language, the open record, and the live/archive swaps. Views read it
    /// directly; AppModel composes it and keeps the surrounding surfaces —
    /// lookup anchors, overlay visibility, the session clock, and the
    /// re-translate lane's epoch.
    let pane: TranscriptPane

    /// The bulk archive-translation job: one run at a time over the opened
    /// archive's sentences, with its engine resolver and landing sink wired
    /// in the bulk archive-translation surface.
    let archiveTranslationJob = ArchiveTranslationJob()

    /// The staged-import owner: the staged session, its authoritative
    /// control phase and capability answers, the press preflight and the
    /// active run job. `importStaging`, `fileImportJob`, the pending-press
    /// and prompt facades in `AppModel+FileImport` read this owner.
    let stagedImport = StagedImport()

    /// Test seam for the import job's collaborators; nil builds the
    /// production seams (real probe, decoder, and engine checkout).
    @ObservationIgnored var fileImportSeams: FileImportJobSeams?

    /// An availability refresh whose tail deferred behind the import lock.
    /// Availability publishes immediately even under lock; the tail
    /// (`modelURL`, the phase move, and the warm-up) defers and drains
    /// once at lock release as one fresh pass.
    @ObservationIgnored var pendingModelRefresh = false

    /// Serial number of the newest coalesced production availability request.
    @ObservationIgnored var modelAvailabilityRefreshRequest = 0

    /// Serial number of the newest request a completed pass satisfies.
    @ObservationIgnored var modelAvailabilityRefreshCompleted = 0

    /// The single production availability pass in flight. Production entry
    /// points join it; a request arriving during it gets one trailing pass.
    @ObservationIgnored var modelAvailabilityRefreshTask: Task<Void, Never>?

    /// Latest resolve result per choice (bundled → downloaded → dev, SHA-256
    /// verified), with the artifact and source that resolved. The Settings
    /// Model section reads it to enable selection and updates; `modelURL` is
    /// the active choice's entry. Internal setter: written by the availability
    /// refresh in the model-selection surface.
    var modelAvailability: [ASRModelChoice: ResolvedASRModel] = [:]

    /// True once a newest-generation availability pass has published. Before
    /// that the map is not a fact about installed models. Internal setter:
    /// written by the availability refresh.
    var hasSettledModelAvailability = false

    /// Bumped by every availability pass. A pass publishes only while its
    /// generation is still the newest, so overlapping checks publish in start
    /// order instead of letting an older snapshot replace a fresher map.
    /// Internal: managed from the model-selection surface.
    @ObservationIgnored var modelAvailabilityGeneration = 0

    /// Model files the delete command unlinked. A pass that started before the
    /// unlink can still resolve the old path; publishing that entry would
    /// resurrect a model that is gone, so a tombstoned path is dropped from a
    /// pass's result unless the file is back (a re-download). Tombstones are
    /// keyed by URL, so they cannot hide a different copy of the same choice.
    /// Internal: managed from the model-selection surface.
    @ObservationIgnored var deletedModelURLs: Set<URL> = []

    /// Availability passes currently running. A stale pass still clears its
    /// share of the Start gate when it returns, so this counts passes rather
    /// than letting the newest writer write the flag. Internal: managed from
    /// the model-selection surface.
    @ObservationIgnored var modelAvailabilityPassesInFlight = 0

    /// The live translation session — engine attach, manual retry, the
    /// one-way Apple fallback latch, the high-fidelity probe, and the
    /// provider-selection machinery. Exposed directly: callers (views,
    /// session control, the Apple session panel) use the coordinator, not
    /// a forwarding layer on the model.
    let translationSession: TranslationSessionCoordinator

    /// The re-translate lane — route resolution, dedicated Apple sessions,
    /// marker sets, and the serialized runner. Exposed directly, like the
    /// live session above.
    let retranslate: RetranslateCoordinator

    /// The in-flight teardown task from `stop()`. `shutdownForTermination`
    /// awaits it so quit never runs a second teardown concurrently with a
    /// user-initiated one. Internal: managed from the termination surface.
    var stopTask: Task<Void, Never>?

    /// Bumped per `stop()` request. A teardown clears `stopTask` only while
    /// its own generation is current, so a finishing teardown cannot drop a
    /// newer one that replaced it. Internal: managed with the teardown.
    var stopGeneration = 0

    /// Bumped per `start()` and `stop()` request. A start task carries the
    /// value it was created with and aborts once a newer request replaced it,
    /// so a start superseded while it waited out the previous teardown (or the
    /// dictionary) can never begin under the session a newer request owns.
    /// Internal: managed with session control.
    var startGeneration = 0

    /// Latched by `shutdownForTermination`: once quit-time teardown begins,
    /// `start` is refused — a session begun during the `.terminateLater`
    /// window would race the engine retirement that follows the drain.
    /// The latch lives in the phase machine (`phaseMachine.isTerminating`),
    /// which owns it with the rest of the session phase.
    /// SESSION-card duration anchors: set when a session begins
    /// (`onSessionBegin`), before capture, and when teardown completes
    /// (`performStop`); both nil before the first session and while an
    /// archived session is open (its stats live in the banner). Duration
    /// reads now − startedAt while running, endedAt − startedAt after stop.
    /// Monotonic instants: a wall-clock change mid-session must not distort
    /// the elapsed display. Internal setter: the archive open/close swaps
    /// live in the archive surface.
    var sessionStartedAt: ContinuousClock.Instant?
    /// Internal setter: `performStop` lives in the termination surface.
    var sessionEndedAt: ContinuousClock.Instant?
    /// When the capture source died mid-session (`.sourceLost`). The SESSION
    /// card freezes at it during the outage — the session clock itself
    /// survives a successful restart, so duration resumes counting then.
    /// Internal setter: `restartCapture` lives in the session surface while
    /// the resume fallback lives in the same surface's pause path.
    var captureLostAt: ContinuousClock.Instant?
    /// Completed paused spans of the current session, excluded from the
    /// displayed and stored duration. Mutated only by the pause path; reset
    /// at session begin.
    var sessionPausedTotal: Duration = .zero
    /// When the current pause began; nil outside `.paused`. Mutated only by
    /// the pause path.
    var pauseStartedAt: ContinuousClock.Instant?
    /// A capture error observed while paused — the capture-lost deferral.
    /// Surfaced only when a resume cannot bring the capture back (the
    /// rebuild path reports it). Mutated only by the pause path and the
    /// capture-error wiring below.
    var deferredCaptureError: String?
    /// Injectable so tests can observe (and fake) the quit-time release of
    /// the resident ASR engine, which closes the warm engine off the main
    /// actor; nil retires the session controller's own `ResidentASREngine`
    /// asynchronously. Internal: invoked from the termination surface.
    let retireWarmEngine: (@Sendable () async -> Void)?

    /// Injectable so the terminate-notification wiring can be tested
    /// hermetically — posting on the shared `.default` center from a parallel
    /// test would stop every other live `AppModel`. The default is the
    /// app-wide center. A `Sendable` constant, so `deinit` can read it.
    private let willTerminateNotifications: NotificationCenter

    /// The terminate-notification subscription. Stored so `deinit` can
    /// remove it — otherwise every `AppModel` built in tests leaks one
    /// dead observer on its notification center. Non-isolated with the
    /// center above; written once in `init`, read once in `deinit`.
    @ObservationIgnored private nonisolated(unsafe) var willTerminateObserver: NSObjectProtocol?

    /// Internal (not private) so tests can drive the session callbacks.
    let sessionController: SessionController

    /// Injectable test seams: tests drive start/stop over a scripted
    /// `SessionController` and quiesce the launch check — the real locator
    /// SHA-256-verifies up to ~1.2 GB and feeds the engine warm-up. The
    /// defaults build the real controller and locator.
    init(
        makeSessionController: (
            (LivePartialState, LatencyState, AudioLevelState, TranslationQueue) -> SessionController
        )? = nil,
        translationSettings: TranslationSettings? = nil,
        overlaySettings: OverlaySettings? = nil,
        asrModelSettings: ASRModelSettings? = nil,
        favorites: FavoritesStore? = nil,
        archive: ArchiveStore? = nil,
        translationTransport: HTTPTranslationTransport? = nil,
        highFidelityProbe: @escaping @Sendable (String) async -> Bool =
            AppleTierAvailability.check(targetCode:),
        jmDictLookup: JMDictLookup? = nil,
        tapLookupResolver: (any TapLookupResolving)? = nil,
        dictionarySearch: DictionarySearchEngine? = nil,
        dictionaryPreparation: DictionaryPreparation = .shared,
        initialModelResolve: @escaping @Sendable (ASRModelChoice) -> ResolvedASRModel? = { choice in
            ModelLocator.resolve(for: choice)
        },
        modelFilesDirectory: URL = ModelLocator.modelsDirectory,
        modelRemove: @escaping @Sendable (ResolvedASRModel) throws -> Void = { resolved in
            try ModelRemoval.remove(resolved)
        },
        modelVerdictStore: ModelVerifier.VerdictStore = .shared,
        legacyRetirement: ModelLegacyRetirement = .shared,
        modelStagingDirectory: URL = AppSupport.mimidasuDirectory
            .appendingPathComponent("model-staging", isDirectory: true),
        retireWarmEngine: (@Sendable () async -> Void)? = nil,
        willTerminateNotifications: NotificationCenter = .default
    ) {
        self.translationSettings = translationSettings ?? TranslationSettings()
        self.overlaySettings = overlaySettings ?? OverlaySettings()
        self.asrModelSettings = asrModelSettings ?? ASRModelSettings()
        self.favorites = favorites ?? FavoritesStore()
        self.archive = archive ?? ArchiveStore()
        liveRecording = LiveRecording(store: self.archive)
        archiveProjection = ArchiveProjection(store: self.archive)
        pane = TranscriptPane(projection: archiveProjection)
        let jmDict = jmDictLookup ?? JMDictLookup()
        self.jmDictLookup = jmDict
        tapLookup = TapLookupSession(resolver: tapLookupResolver ?? LookupDisplay(lookup: jmDict))
        self.dictionarySearch = dictionarySearch ?? DictionarySearchEngine()
        // Assigned before the launch kick below: `prepareDictionaries()` drives
        // this seam, so the injected preparation is what the launch path runs.
        self.dictionaryPreparation = dictionaryPreparation
        modelResolve = initialModelResolve
        (self.modelFilesDirectory, self.modelRemove) = (modelFilesDirectory, modelRemove)
        self.modelStagingDirectory = modelStagingDirectory
        self.modelVerdictStore = modelVerdictStore
        self.legacyRetirement = legacyRetirement
        modelTransfers = ModelTransferRegistry(
            verdictStore: modelVerdictStore, stagingDirectory: modelStagingDirectory
        )
        self.retireWarmEngine = retireWarmEngine
        self.willTerminateNotifications = willTerminateNotifications
        let tierAvailability = AppleTierAvailability(check: highFidelityProbe)
        let translationSession = TranslationSessionCoordinator(
            queue: translationQueue,
            settings: self.translationSettings,
            transport: translationTransport,
            tierAvailability: tierAvailability
        )
        let retranslate = RetranslateCoordinator(
            live: translationSession,
            queue: translationQueue,
            settings: self.translationSettings,
            tierAvailability: tierAvailability
        )
        translationSession.retranslate = retranslate
        self.translationSession = translationSession
        self.retranslate = retranslate
        if let makeSessionController {
            sessionController = makeSessionController(live, latency, audioLevel, translationQueue)
        } else {
            sessionController = SessionController(
                live: live, latency: latency, audioLevel: audioLevel,
                translationQueue: translationQueue
            )
        }
        wireSessionController()
        wireModelTransfers()
        wireFileImport()
        bindLiveRecording()
        willTerminateObserver = willTerminateNotifications.addObserver(
            forName: .mimidasuAppWillTerminate, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.shutdownForTermination() }
        }
        completeLaunchWiring()
    }

    /// Runs after every stored property exists: host ports, the launch
    /// availability pass, staging cleanup, dictionary prep, and archive sweep.
    private func completeLaunchWiring() {
        translationSession.host = self
        retranslate.host = self
        tapLookup.feedback = self
        initialModelCheck = Task { await refreshModelAvailability() }
        initialStagingCleanup = ModelTransferHousekeeping.discardStaleStagingFiles(
            in: modelStagingDirectory
        )
        prepareDictionaries()
        sweepArchivesOnLaunch()
        wireArchiveTranslationJob()
    }

    deinit {
        if let willTerminateObserver {
            willTerminateNotifications.removeObserver(willTerminateObserver)
        }
    }

    // MARK: - Session phase

    /// Applies a phase action to the machine and returns what the host must
    /// do about it.
    ///
    /// The machine **decides**; the host **executes**. A refused transition
    /// changed nothing, so the host must do nothing either — that is the
    /// whole point of moving the decision into the machine.
    @discardableResult
    func reducePhase(_ action: SessionAction) -> SessionTransition {
        phaseMachine.reduce(action)
    }

    private func wireSessionController() {
        sessionController.onSessionBegin = { [weak self] in
            guard let self else { return }
            pane.beginLiveSession()
            // Sentence indexes restart at 0 in every session, so a backlog
            // left by the last one has no row to land on — drop it, and with
            // it any re-translation marker still waiting on its result and
            // any lane task still in flight from the previous session.
            translationQueue.resetForNewSession()
            // Begin order is lane-then-live; stop order in `performStop` is
            // live-then-lane. The halves are independent (marker/epoch clear
            // vs latch reset), so the swap is harmless — kept as moved.
            retranslate.sessionWillBegin()
            // The Apple-fallback latch is per session: a fresh session
            // re-attempts the configured provider from scratch.
            translationSession.sessionWillBegin()
            hudPinnedIndex = nil
            sessionStartedAt = .now
            sessionEndedAt = nil
            captureLostAt = nil
            // Pause state is per session: a fresh session starts unpaused
            // with no accumulated paused time and no deferred capture error.
            sessionPausedTotal = .zero
            pauseStartedAt = nil
            deferredCaptureError = nil
            // Archive persistence is per session too: a previous session's
            // write latch must not disable this one, and the writer must
            // forget the previous row before this session's first append.
            liveRecording.status.begin()
            // Dictionary state is per session too; a new session starts clean.
            tapLookup.clear()
        }
        sessionController.onEngineChosen = { [weak self] isMock, url, failure in
            self?.engineIsMock = isMock
            self?.modelURL = url
            self?.asrEngineFailure = failure
            if isMock, failure != nil {
                self?.postMockFallbackNotice()
            }
        }
        wireCheckoutDiagnostics()
        sessionController.onSentence = { [weak self] sentence in
            self?.handleSentence(sentence)
        }
        sessionController.onEngineError = { [weak self] message in
            // Throttled ASR warnings (first + every 32nd): transient toast.
            self?.toasts.post(
                key: ToastKey.asrWarning, style: .yellowAuto,
                title: "Transcription warning", body: message
            )
        }
        sessionController.onCaptureError = { [weak self] message in
            // A capture failure is fatal in any active phase: mid-session it
            // means the source is gone; during `.starting` it means the
            // session can never come up, so surface it instead of swallowing.
            // While paused it is DEFERRED: the resume path rebuilds the
            // capture, and only a failed resume reports capture lost.
            guard let self else { return }
            let transition = reducePhase(.captureLost(message))
            if let message = transition.deferredCaptureError {
                deferredCaptureError = message
                return
            }
            guard transition.isLegal else { return }
            captureLostAt = .now
            toasts.dismiss(key: ToastKey.noAudio)
            postCaptureLost(body: message)
        }
        sessionController.onNoAudioDetected = { [weak self] in
            self?.postNoAudioWarning()
        }
        sessionController.onAudioDetected = { [weak self] in
            // Capture is finally carrying signal: retire the warning.
            self?.toasts.dismiss(key: ToastKey.noAudio)
        }
    }

    /// Wires the two checkout callbacks that keep live-engine health
    /// (`engineIsMock`/`asrEngineFailure`) scoped: a failure under the import
    /// lock belongs to the import surface unless it checked out the
    /// Settings-selected model outside a begin, and a resolved checkout
    /// clears the state only when it resolved the active model's path.
    private func wireCheckoutDiagnostics() {
        sessionController.onEngineUnavailable = { [weak self] failure in
            guard let self else { return }
            if importLockActive {
                guard importStaging?.picks.modelChoice == asrModelSettings.selected,
                      !sessionController.resident.beginInProgress
                else { return }
            }
            engineIsMock = false
            asrEngineFailure = failure
        }
        sessionController.onCheckoutResolved = { [weak self] isMock, resolvedURL in
            guard let self, let resolvedURL, let activeURL = modelURL,
                  resolvedURL.standardizedFileURL == activeURL.standardizedFileURL
            else { return }
            engineIsMock = isMock
            asrEngineFailure = nil
        }
    }

    /// Wires the live recording's one callback. Extracted from `init` because
    /// it needs the fully initialized model: a lost write lands on the
    /// existing per-session latch and its one warning card.
    private func bindLiveRecording() {
        liveRecording.bind(writeFailed: { [weak self] in
            self?.latchArchiveWriteFailure(body: Self.liveArchiveWriteFailureWarning)
        })
    }

    /// A mock substituted for an unloadable native runtime is a development
    /// build's fallback, never the real engine: warn without blocking the
    /// session. A mock that only stands in for a missing model is a normal
    /// no-model choice and posts nothing.
    private func postMockFallbackNotice() {
        notices.post(
            message: "Native ASR unavailable — using the mock transcriber (development build)",
            tone: .warning
        )
    }

    /// Restarts the capture stream mid-session — the `capture.lost` toast's
    /// fix action. Guarded on `.sourceLost`: a
    /// double-tap is a no-op and a `stop()` during the restart wins the race
    /// (the phase check after the await refuses to resurrect a stopped
    /// session). Entries, the session clock, and the fallback latch survive;
    /// `onSessionBegin` does not re-fire.
    func restartCapture() {
        guard phase == .sourceLost else { return }
        performCaptureRestart()
    }

    /// The shared capture-rebuild flow: the `.sourceLost` fix action above,
    /// and the resume of a pause that found the capture dead (its caller
    /// hands the machine the restart request). A `stop()` during the rebuild
    /// wins the race — the machine refuses to resurrect a stopped session.
    /// Internal: driven from the pause path.
    func performCaptureRestart() {
        guard reducePhase(.captureRestartRequested).isLegal else { return }
        // The phase parks in `.starting` while the device reopens and the
        // lane treats that as not-live. A per-row retry parked in an Apple
        // probe or engine wait would otherwise sit out its whole bound with
        // the row dimmed; cancel the waits so their tasks retire the markers
        // now and report nothing.
        retranslate.cancelLaneWaits()
        Task { @MainActor in
            do {
                try await sessionController.restartCapture()
                // A stop() interleaved while the restart was in flight: the
                // session is gone (engine nil, restartCapture no-oped) and
                // must not come back up.
                guard reducePhase(.captureRestartSucceeded).isLegal else { return }
                captureLostAt = nil
                // A fresh capture is up: any error observed while the old one
                // was down must not force another rebuild later.
                deferredCaptureError = nil
                toasts.dismiss(key: ToastKey.captureLost)
                sessionController.armNoAudioWatchdog()
            } catch {
                let message = "Restart failed: \(error.localizedDescription)"
                guard reducePhase(.captureRestartFailed(message)).isLegal else { return }
                postCaptureLost(body: message)
            }
        }
    }

    // MARK: - Event handling (main actor)

    private func handleSentence(_ sentence: Sentence) {
        pane.append(sentence)
        // The archive row follows the transcript, queued behind the writer's
        // FIFO and governed by the per-session latch.
        persistSentence(sentence)
        // Synchronous main-actor enqueue: by the time `stop` drains, every
        // emitted sentence is observably in the queue.
        translationQueue.enqueue(sentence)
    }
}
