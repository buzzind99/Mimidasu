import Foundation
@testable import Mimidasu
import Testing

/// Tests `AppModel.start()`'s begin-failure surface over scripted engine and
/// capture doubles: a `prepare`/`openStream` failure lands the session on
/// `.failed` with the SESSION-failed card while the controller rolls the
/// half-built rig back (capture stopped, no metadata, no translation
/// activation), a failed begin starts cleanly on retry, and a stop arriving
/// while `begin()` is airborne winds the session down to `.idle` without a
/// failure card — the interruption branch tears down whatever the begin
/// brought up before the phase falls back.
@MainActor
@Suite("AppModel session begin failures")
struct AppModelSessionBeginFailureTests {

    private func makeSUT(
        prepareError: ASREngineError? = nil,
        openStreamError: ASREngineError? = nil,
        startGate: StartGate? = nil,
        engineBuild: (@Sendable (URL?, Bool) -> ASREngineBuild)? = nil,
        dictionaryPreparation: DictionaryPreparation = beginFailureReadyDictionaries
    ) async -> BeginFailureSUT {
        let log = CallLog()
        let engine = BeginFailureScriptedASREngine(
            log: log, prepareError: prepareError, openStreamError: openStreamError
        )
        let capture = BeginFailureScriptedCapture(log: log, startGate: startGate)
        let model = AppModel(
            makeSessionController: { live, latency, _, translationQueue in
                SessionController(
                    live: live, latency: latency, translationQueue: translationQueue,
                    makeEngine: engineBuild ?? { _, allowMock in
                        log.record("factory allowMock=\(allowMock)")
                        return ASREngineBuild(engine: engine)
                    },
                    makeCapture: { capture },
                    warmUpEnabled: { false },
                    // No `.translationTask` host exists in tests, so a landed
                    // sentence never drains; the short bound keeps a teardown
                    // from waiting out the production 5 s window.
                    translationDrainTimeout: 0.05
                )
            },
            translationSettings: isolatedTranslationSettings(
                suite: "test.AppModelSessionBeginFailure"
            ),
            asrModelSettings: isolatedASRModelSettings(
                suite: "test.AppModelSessionBeginFailure"
            ),
            favorites: isolatedFavorites(),
            archive: isolatedArchive(),
            // Hermetic: session start activates the Apple engine, whose probe
            // would otherwise hit the real LanguageAvailability.
            highFidelityProbe: { _ in false },
            // Hermetic: the launch kick reads this seam synchronously during
            // init and launches its preparations from it, so it must be the
            // injected preparation — assigning it only after init would still
            // run the real store's artifact build in the background.
            dictionaryPreparation: dictionaryPreparation,
            initialModelResolve: { _ in nil },
            retireWarmEngine: { log.record("engine.retire") }
        )
        await model.initialModelCheck?.value
        await model.refreshModelAvailability(
            resolve: { _ in URL(fileURLWithPath: "/tmp/model.gguf") }
        )
        return BeginFailureSUT(
            model: model, controller: model.sessionController,
            engine: engine, log: log
        )
    }

    private var prepareFailureMessage: String {
        ASREngineError.createFailed("model load failed").localizedDescription
    }

    // MARK: - Acquisition failures

    @Test("a prepare failure fails the start visibly and rolls the rig back")
    func prepareFailureFailsStart() async {
        let message = prepareFailureMessage
        let sut = await makeSUT(prepareError: ASREngineError.createFailed("model load failed"))

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the prepare failure fails the start"
        )
        #expect(
            sut.log.contains(inOrder: [
                "factory allowMock=true", "capture.start", "engine.prepare", "capture.stop"
            ]),
            "the rollback stops the capture and never opens the stream"
        )
        #expect(!sut.log.names.contains("engine.openStream"))
        #expect(sut.controller.sessionMetadata == nil, "a failed start must not keep metadata")
        // `onSessionBegin` marked the coordinators before acquisition began;
        // translation itself never activated.
        #expect(sut.model.translationConfig == nil, "translation never activated")
        let toast = sut.model.toasts.toasts.first { toast in toast.key == ToastKey.sessionFailed }
        #expect(toast?.style == .redPersistent)
        #expect(toast?.body == message)
        #expect(toast?.action == nil)
        #expect(
            sut.model.asrEngineFailure == .createFailed("model load failed"),
            "an engine that failed to prepare reaches the engine row, not just the session card"
        )
        #expect(!sut.model.engineIsMock, "the failed engine is not a mock")
    }

    @Test("an openStream failure fails the start the same way")
    func openStreamFailureFailsStart() async {
        let message = ASREngineError.createFailed("stream open failed").localizedDescription
        let sut = await makeSUT(openStreamError: ASREngineError.createFailed("stream open failed"))

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the stream failure fails the start"
        )
        #expect(
            sut.log.contains(inOrder: [
                "factory allowMock=true", "capture.start", "engine.prepare",
                "engine.openStream", "capture.stop"
            ]),
            "the rollback stops the capture after the stream open threw"
        )
        #expect(!sut.log.names.contains("engine.finish"), "rollback never finishes the engine")
        #expect(sut.controller.sessionMetadata == nil, "a failed start must not keep metadata")
        #expect(sut.model.translationConfig == nil, "translation never activated")
        let toast = sut.model.toasts.toasts.first { toast in toast.key == ToastKey.sessionFailed }
        #expect(toast?.style == .redPersistent)
        #expect(toast?.body == message)
        #expect(toast?.action == nil)
        #expect(
            sut.model.asrEngineFailure == .createFailed("stream open failed"),
            "an engine that failed to open its stream reaches the engine row"
        )
    }

    // MARK: - Refused engine build

    @Test("a refused engine build fails the start naming the runtime problem")
    func refusedEngineBuildFailsStartNamingRuntime() async {
        let failure = ASREngineError.runtimeNotFound(
            "dlopen(libcrispasr.dylib): built for a newer macOS"
        )
        let message = failure.localizedDescription
        let sut = await makeSUT(engineBuild: { _, _ in ASREngineBuild(failure: failure) })

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the refusal fails the start with the captured reason"
        )
        #expect(sut.model.asrEngineFailure == failure, "the reason reaches state")
        let toast = sut.model.toasts.toasts.first { toast in toast.key == ToastKey.sessionFailed }
        #expect(toast?.style == .redPersistent)
        #expect(
            toast?.body.contains("built for a newer macOS") == true,
            "the failure card body carries the captured dlerror"
        )
        #expect(!sut.log.names.contains("capture.start"), "no capture starts behind a refused engine")
        #expect(!sut.model.engineIsMock, "a refusal builds no mock")
        #expect(sut.controller.sessionMetadata == nil)
        #expect(sut.model.translationConfig == nil, "translation never activated")
    }

    // MARK: - Retry after rollback

    @Test("a failed prepare can be retried and the next start runs clean")
    func retryAfterPrepareFailureRunsClean() async {
        let message = prepareFailureMessage
        let sut = await makeSUT(prepareError: ASREngineError.createFailed("model load failed"))
        let wiredBegin = sut.controller.onSessionBegin
        var sessionBegins = 0
        sut.controller.onSessionBegin = {
            wiredBegin?()
            sessionBegins += 1
        }

        sut.model.start()
        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the first attempt fails"
        )
        #expect(sessionBegins == 1)

        sut.engine.clearPrepareError()
        sut.model.start()

        #expect(await pollUntil { sut.model.phase == .running }, "the retry brings the session up")
        #expect(sessionBegins == 2, "the retried begin re-fires the session-begin wiring")
        #expect(
            sut.log.names.filter { name in name == "capture.start" }.count == 2,
            "the rollback did not poison the controller: the retry starts a fresh capture"
        )
        #expect(sut.controller.sessionMetadata != nil, "the retry records its metadata")
        #expect(sut.model.translationConfig != nil, "the successful retry activates translation")
    }

    // MARK: - Stop during begin

    @Test("a stop requested during begin winds down to idle with no failure card")
    func stopDuringBeginWindsDownWithoutFailureCard() async {
        let gate = StartGate()
        let sut = await makeSUT(startGate: gate)
        // An aborted test still opens the gate so the parked start cannot
        // hang the suite.
        defer { gate.open() }

        sut.model.start()
        #expect(
            await pollUntil { sut.log.names.contains("capture.start") },
            "begin is suspended in capture start"
        )
        #expect(sut.model.phase == .starting)

        sut.model.stop()
        #expect(sut.model.phase == .stopping)

        gate.open()
        #expect(
            await pollUntil(timeout: 5) { sut.model.phase == .idle },
            "the stop winds the session down to idle"
        )

        #expect(sut.model.toasts.toasts.isEmpty, "an interrupted begin posts no failure card")
        #expect(sut.controller.sessionMetadata == nil, "the cancelled begin leaves no metadata")
        #expect(sut.model.translationConfig == nil, "translation never activated")
        #expect(
            sut.log.contains(inOrder: ["capture.start", "capture.stop"]),
            "the teardown stopped the capture"
        )
    }

    /// The stop's phase write lands while `begin()` is airborne: the
    /// interruption branch owns the controller teardown, so a begin that
    /// completes against a `.stopping` phase must wind the session down to
    /// `.idle` after tearing down — never to `.failed`, never with
    /// translation activated. (A stop that also latches the controller
    /// cancels `begin()` itself; that interleaving is the test above.)
    @Test("a stop phase landing during begin tears down through the interruption path")
    func stopPhaseDuringBeginTearsDownThroughInterruption() async {
        let gate = StartGate()
        let sut = await makeSUT(startGate: gate)
        defer { gate.open() }

        sut.model.start()
        #expect(
            await pollUntil { sut.log.names.contains("capture.start") },
            "begin is suspended in capture start"
        )
        #expect(sut.model.phase == .starting)

        sut.model.phase = .stopping

        gate.open()
        #expect(
            await pollUntil(timeout: 5) { sut.model.phase == .idle },
            "the interrupted begin winds down to idle"
        )

        #expect(sut.model.toasts.toasts.isEmpty, "an interrupted begin posts no failure card")
        #expect(sut.model.translationConfig == nil, "the interruption returns before translation activates")
        #expect(
            sut.log.contains(inOrder: [
                "factory allowMock=true", "capture.start", "engine.prepare",
                "engine.openStream", "capture.stop"
            ]),
            "begin completed, then the interruption tore the session down"
        )
        #expect(sut.log.names.contains("engine.finish"), "the teardown drained the engine")
    }

    @Test("a stop during a begin whose prepare fails still winds down to idle with no card")
    func stopDuringFailingPrepareWindsDownWithoutFailureCard() async {
        let gate = StartGate()
        let sut = await makeSUT(
            prepareError: ASREngineError.createFailed("model load failed"),
            startGate: gate
        )
        defer { gate.open() }

        sut.model.start()
        #expect(
            await pollUntil { sut.log.names.contains("capture.start") },
            "begin is suspended in capture start"
        )
        #expect(sut.model.phase == .starting)

        sut.model.stop()
        #expect(sut.model.phase == .stopping)

        gate.open()
        #expect(
            await pollUntil(timeout: 5) { sut.model.phase == .idle },
            "the stop winds the failing begin down to idle"
        )

        // Depending on the interleaving the stop latch cancels begin before
        // `prepare` runs, or the prepare error wins; both end the same way.
        #expect(sut.model.toasts.toasts.isEmpty, "an interrupted failed begin posts no failure card")
        #expect(sut.controller.sessionMetadata == nil, "the cancelled begin leaves no metadata")
        #expect(sut.model.translationConfig == nil, "translation never activated")
    }
}

/// The dictionary-gate cases are kept in a same-file extension so the
/// suite's main body stays inside the type-size budget.
private extension AppModelSessionBeginFailureTests {

    // MARK: - Dictionary gate

    @Test("a host without the gloss index still starts and posts the standing advisory")
    func degradedGlossSearchDoesNotBlockStart() async {
        let sut = await makeSUT(
            dictionaryPreparation: DictionaryPreparation(
                prepare: { beginFailureTokenizerURL },
                prepareJMDict: { beginFailureJMDictURL },
                jmdictSearchDegradation: { beginFailureSearchDegradation }
            )
        )

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .running },
            "the derived index never blocks the capture"
        )
        #expect(sut.log.names.contains("capture.start"), "the capture came up")
        let card = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionarySearchDegraded
        }
        #expect(card?.style == .yellowPersistent)
        #expect(
            card?.body.contains(beginFailureSearchDegradation) == true,
            "the advisory carries the store's reason"
        )

        sut.model.stop()
        #expect(await pollUntil(timeout: 5) { sut.model.phase == .idle }, "the session winds down")
        let surviving = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionarySearchDegraded
        }
        #expect(surviving != nil, "the standing advisory survives session teardown")
        #expect(surviving?.isStanding == true)
    }

    @Test("a failed JMDict database preparation fails start with a dictionary card")
    func failedJMDictPreparationFailsStartWithDictionaryCard() async {
        let failure = DictionaryStore.DictionaryStoreError.smokeTestFailed(
            reason: "no entry for the smoke word"
        )
        let message = failure.localizedDescription
        let sut = await makeSUT(
            dictionaryPreparation: DictionaryPreparation(
                prepare: { beginFailureTokenizerURL },
                prepareJMDict: { throw failure },
                jmdictSearchDegradation: { nil }
            )
        )

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "a genuine database fault still fails the start visibly"
        )
        let card = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionaryFailed
        }
        #expect(card?.style == .redPersistent)
        #expect(card?.title == "Dictionary unavailable")
        #expect(card?.body == message)
        #expect(
            card?.body.contains("Dictionary") == true,
            "the card body names the dictionary instead of reporting a generic session error"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.sessionFailed },
            "a dictionary fault must not read as a session failure"
        )
        #expect(!sut.log.names.contains("capture.start"), "no capture starts behind the failed gate")

        // "Cleared on next Start" applies to the dictionary card too: the
        // healthy retry takes the start gate and the session comes up.
        sut.model.dictionaryPreparation = beginFailureReadyDictionaries
        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .running },
            "the healthy retry brings the session up"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.dictionaryFailed },
            "the failed install's card does not outlive the retry"
        )

        sut.model.stop()
        #expect(await pollUntil(timeout: 5) { sut.model.phase == .idle }, "the session winds down")
    }

    @Test("a failed gloss-index build fails start with the dictionary card")
    func failedIndexBuildFailsStartWithDictionaryCard() async {
        // A genuine index-build fault — an I/O or disk failure, not a host
        // that cannot create the index — keeps the hard gate but is reported
        // as a dictionary problem: the session never began.
        let failure = DictionaryStore.DictionaryStoreError.indexBuildFailed(
            reason: "SQLite error 8: attempt to write a readonly database (macOS 15.5, SQLite 3.43.2)"
        )
        let message = failure.localizedDescription
        let sut = await makeSUT(
            dictionaryPreparation: DictionaryPreparation(
                prepare: { beginFailureTokenizerURL },
                prepareJMDict: { throw failure },
                jmdictSearchDegradation: { nil }
            )
        )

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the index-build fault still fails the start visibly"
        )
        let card = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionaryFailed
        }
        #expect(card?.style == .redPersistent)
        #expect(card?.title == "Dictionary unavailable")
        #expect(card?.body == message)
        #expect(
            card?.body.contains("Dictionary index could not be built") == true,
            "the body keeps the dictionary-naming detail"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.sessionFailed },
            "the generic session card is not posted for a dictionary fault"
        )
        #expect(!sut.log.names.contains("capture.start"))
    }

    @Test("a file-system fault from the gate still reads as a dictionary fault")
    func fileSystemGateFaultPostsDictionaryCard() async {
        // The store rethrows Foundation errors from its staging/promote calls
        // unwrapped: a disk-full or permission failure is a dictionary-install
        // fault even though its type is not one of the store's own. The card
        // is chosen by the gate phase, not by the error's class.
        let failure = NSError(
            domain: NSCocoaErrorDomain, code: 640, // NSFileWriteOutOfSpaceError
            userInfo: nil
        )
        let message = failure.localizedDescription
        let sut = await makeSUT(
            dictionaryPreparation: DictionaryPreparation(
                prepare: { beginFailureTokenizerURL },
                prepareJMDict: { throw failure },
                jmdictSearchDegradation: { nil }
            )
        )

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the file-system fault still fails the start visibly"
        )
        let card = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionaryFailed
        }
        #expect(card?.title == "Dictionary unavailable")
        #expect(card?.body == message)
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.sessionFailed },
            "a file-system fault in the install is not a capture/ASR failure"
        )
        #expect(!sut.log.names.contains("capture.start"))
    }

    @Test("a corpus index fault fails start with the dictionary card and a readable body")
    func corpusIndexFaultPostsReadableDictionaryCard() async {
        // `indexJMDict` deliberately rethrows the rowid-overflow fault as the
        // index's own error, so the card body must be its `LocalizedError`
        // text rather than the opaque "operation couldn't be completed".
        let failure = JMDictFTSIndex.IndexError.senseCountOverflow(maxOrd: 200)
        let message = failure.localizedDescription
        let sut = await makeSUT(
            dictionaryPreparation: DictionaryPreparation(
                prepare: { beginFailureTokenizerURL },
                prepareJMDict: { throw failure },
                jmdictSearchDegradation: { nil }
            )
        )

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the corpus fault still fails the start visibly"
        )
        let card = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionaryFailed
        }
        #expect(card?.title == "Dictionary unavailable")
        #expect(card?.body == message)
        #expect(
            card?.body.contains("operation couldn’t be completed") == false
                && card?.body.contains("operation couldn't be completed") == false,
            "the corpus fault carries a written reason, not the opaque Foundation default"
        )
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.sessionFailed },
            "a corpus fault must not read as a session failure"
        )
    }

    @Test("a superseded start's dictionary fault cannot fail the start that replaced it")
    func supersededDictionaryFaultCannotFailReplacementStart() async {
        // Two attempts on one model. Attempt 1 parks in the dictionary gate and
        // is stopped; attempt 2 replaces it and owns `.starting`, also gated.
        // Only while attempt 2 owns the phase is attempt 1's late fault illegal
        // — that is the generation guard's case; with the phase back at `.idle`
        // the machine would drop the fault by itself.
        let gateA = StartGate()
        let gateB = StartGate()
        let failure = DictionaryStore.DictionaryStoreError.smokeTestFailed(
            reason: "no entry for the smoke word"
        )
        let message = failure.localizedDescription
        let sut = await makeSUT()
        defer {
            gateA.open()
            gateB.open()
        }

        sut.model.dictionaryPreparation = beginFailureGatedDictionaries(
            gate: gateA, failure: failure
        )
        sut.model.start()
        #expect(await pollUntil { gateA.isEntered }, "attempt 1 parks in the dictionary gate")
        #expect(sut.model.phase == .starting)

        sut.model.stop()
        #expect(
            await pollUntil(timeout: 5) { sut.model.phase == .idle },
            "the stop supersedes attempt 1"
        )

        sut.model.dictionaryPreparation = beginFailureGatedDictionaries(
            gate: gateB, failure: failure
        )
        sut.model.start()
        #expect(await pollUntil { gateB.isEntered }, "attempt 2 parks in the dictionary gate")
        #expect(sut.model.phase == .starting, "attempt 2 owns the starting phase")

        // Release attempt 1 only: its fault lands against attempt 2's
        // `.starting` phase and must be dropped before the failure path can
        // fail the attempt that replaced it.
        gateA.open()
        let failedAttempt2 = await pollUntil(timeout: 0.5) {
            sut.model.phase == .failed(message)
                || sut.model.toasts.toasts.contains { toast in
                    toast.key == ToastKey.dictionaryFailed
                        || toast.key == ToastKey.sessionFailed
                }
        }
        #expect(!failedAttempt2, "the superseded fault must not fail the replacement start")
        #expect(sut.model.phase == .starting, "attempt 2 still owns the starting phase")
        #expect(!sut.log.names.contains("capture.start"), "no attempt reached capture")

        // Control: attempt 2's own fault, released at its own gate, does fail
        // the start and post the dictionary card — the gate really delivers it.
        gateB.open()
        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "the replacing start fails on its own gated fault"
        )
        #expect(
            sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.dictionaryFailed },
            "the replacing start posts the dictionary card"
        )
    }
}

/// The dictionary gate's fixtures: both artifacts resolve without the real
/// store, and the verdict is shaped like the store's. File-scope and
/// non-isolated so the gate's `@Sendable` closures can read them.
private let beginFailureTokenizerURL = URL(fileURLWithPath: "/tmp/ipadic.dic")
private let beginFailureJMDictURL = URL(fileURLWithPath: "/tmp/jmdict.sqlite")
private let beginFailureSearchDegradation =
    "this Mac's SQLite cannot create the search index "
        + "(macOS 15.5, SQLite 3.34.0)"

/// The gate a default-case SUT runs: both artifacts resolve without the real
/// store, so the engine/capture cases stay runnable on a bare checkout. Tests
/// about the gate itself pass their own `DictionaryPreparation`.
private let beginFailureReadyDictionaries = DictionaryPreparation(
    prepare: { beginFailureTokenizerURL },
    prepareJMDict: { beginFailureJMDictURL },
    jmdictSearchDegradation: { nil }
)

/// A dictionary preparation that parks its JMDict step on `gate` and then
/// throws `failure` — the superseded-start case needs its gate fault to land
/// on cue. File-scope so the gate's `@Sendable` closures capture nothing
/// isolated.
private func beginFailureGatedDictionaries(
    gate: StartGate, failure: DictionaryStore.DictionaryStoreError
) -> DictionaryPreparation {
    DictionaryPreparation(
        prepare: { beginFailureTokenizerURL },
        prepareJMDict: {
            await gate.wait()
            throw failure
        },
        jmdictSearchDegradation: { nil }
    )
}

/// Scripted session fixtures for the begin-failure suite: an engine whose
/// acquisition steps can fail on demand, a capture that can park inside
/// `start()`, and the model they are wired into.
private final class BeginFailureScriptedASREngine: ASREngine, @unchecked Sendable {
    let isMock = true
    var onEngineError: ((String) -> Void)?
    var processedSamples = 0
    var pushedSamples = 0

    private let log: CallLog
    private let lock = NSLock()
    private var prepareError: ASREngineError?
    private let openStreamError: ASREngineError?

    init(
        log: CallLog, prepareError: ASREngineError? = nil,
        openStreamError: ASREngineError? = nil
    ) {
        self.log = log
        self.prepareError = prepareError
        self.openStreamError = openStreamError
    }

    func clearPrepareError() {
        lock.withLock { prepareError = nil }
    }

    func prepare() throws(ASREngineError) {
        log.record("engine.prepare")
        let error = lock.withLock { prepareError }
        if let error {
            throw error
        }
    }

    func openStream() throws(ASREngineError) {
        log.record("engine.openStream")
        if let openStreamError {
            throw openStreamError
        }
    }

    func push(_ samples: [Float]) {}

    func poll() -> ASREvent? {
        nil
    }

    func finish() -> [ASREvent] {
        log.record("engine.finish")
        return []
    }

    func flushUtterance() -> [ASREvent] {
        []
    }
}

private final class BeginFailureScriptedCapture: AudioCapturing, @unchecked Sendable {
    var onChunk: ((AudioChunk) -> Void)?
    var onIOError: ((CaptureError) -> Void)?

    private let log: CallLog
    private let startGate: StartGate?

    init(log: CallLog, startGate: StartGate? = nil) {
        self.log = log
        self.startGate = startGate
    }

    func start() async throws {
        log.record("capture.start")
        // Suspend (never block the main actor thread) until the test
        // opens the gate.
        if let startGate {
            await startGate.wait()
        }
    }

    func stop() {
        log.record("capture.stop")
    }

    func pause() async {
        log.record("capture.pause")
    }

    func resume() async throws {
        log.record("capture.resume")
    }
}

private struct BeginFailureSUT {
    let model: AppModel
    let controller: SessionController
    let engine: BeginFailureScriptedASREngine
    let log: CallLog
}
