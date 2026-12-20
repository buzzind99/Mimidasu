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
@Suite("AppModel session begin failures", Tier2Trait())
struct AppModelSessionBeginFailureTests {

    private func makeSUT(
        prepareError: ASREngineError? = nil,
        openStreamError: ASREngineError? = nil,
        startGate: AsyncGate? = nil,
        engineBuild: (@Sendable (URL?, Bool) -> ASREngineBuild)? = nil,
        dictionaryPreparation: DictionaryPreparation = beginFailureReadyDictionaries
    ) async -> BeginFailureSUT {
        let log = CallLog()
        let engine = ScriptedASREngine(
            log: log, prepareError: prepareError, openStreamError: openStreamError,
            logFlush: false
        )
        let capture = ScriptedCapture(log: log, startGate: startGate)
        let model = makeIdleModel(
            suite: "test.AppModelSessionBeginFailure",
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
            dictionaryPreparation: dictionaryPreparation,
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
        #expect(sut.model.translationSession.translationConfig == nil, "translation never activated")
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
        #expect(sut.model.translationSession.translationConfig == nil, "translation never activated")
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
        #expect(sut.model.translationSession.translationConfig == nil, "translation never activated")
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
        #expect(sut.model.translationSession.translationConfig != nil, "the successful retry activates translation")
    }

    // MARK: - Stop during begin

    @Test("a stop requested during begin winds down to idle with no failure card")
    func stopDuringBeginWindsDownWithoutFailureCard() async {
        let gate = AsyncGate()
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
            await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle },
            "the stop winds the session down to idle"
        )

        #expect(sut.model.toasts.toasts.isEmpty, "an interrupted begin posts no failure card")
        #expect(sut.controller.sessionMetadata == nil, "the cancelled begin leaves no metadata")
        #expect(sut.model.translationSession.translationConfig == nil, "translation never activated")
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
        let gate = AsyncGate()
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
            await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle },
            "the interrupted begin winds down to idle"
        )

        #expect(sut.model.toasts.toasts.isEmpty, "an interrupted begin posts no failure card")
        #expect(sut.model.translationSession.translationConfig == nil, "the interruption returns before translation activates")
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
        let gate = AsyncGate()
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
            await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle },
            "the stop winds the failing begin down to idle"
        )

        // Depending on the interleaving the stop latch cancels begin before
        // `prepare` runs, or the prepare error wins; both end the same way.
        #expect(sut.model.toasts.toasts.isEmpty, "an interrupted failed begin posts no failure card")
        #expect(sut.controller.sessionMetadata == nil, "the cancelled begin leaves no metadata")
        #expect(sut.model.translationSession.translationConfig == nil, "translation never activated")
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
        #expect(await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle }, "the session winds down")
        let surviving = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionarySearchDegraded
        }
        #expect(surviving != nil, "the standing advisory survives session teardown")
        #expect(surviving?.isStanding == true)
    }

    @Test(
        "a dictionary gate fault fails start with the dictionary card",
        arguments: [
            // The smoke-test fault: the healthy retry clears the card too.
            DictionaryGateFaultCase(
                kind: .smokeTest,
                phaseMessage: "a genuine database fault still fails the start visibly",
                bodyDetail: "Dictionary",
                detailMessage: "the card body names the dictionary instead of reporting a generic session error",
                sessionFailedMessage: "a dictionary fault must not read as a session failure",
                captureMessage: "no capture starts behind the failed gate",
                includesHealthyRetry: true
            ),
            // A genuine index-build fault — an I/O or disk failure, not a host
            // that cannot create the index — keeps the hard gate but is
            // reported as a dictionary problem: the session never began.
            DictionaryGateFaultCase(
                kind: .indexBuild,
                phaseMessage: "the index-build fault still fails the start visibly",
                bodyDetail: "Dictionary index could not be built",
                detailMessage: "the body keeps the dictionary-naming detail",
                sessionFailedMessage: "the generic session card is not posted for a dictionary fault"
            ),
            // The store rethrows Foundation errors from its staging/promote
            // calls unwrapped: a disk-full or permission failure is a
            // dictionary-install fault even though its type is not one of
            // the store's own. The card is chosen by the gate phase, not by
            // the error's class.
            DictionaryGateFaultCase(
                kind: .fileSystem,
                phaseMessage: "the file-system fault still fails the start visibly",
                sessionFailedMessage: "a file-system fault in the install is not a capture/ASR failure",
                assertsRedPersistent: false
            ),
            // `indexJMDict` deliberately rethrows the rowid-overflow fault as
            // the index's own error, so the card body must be its
            // `LocalizedError` text rather than the opaque "operation
            // couldn't be completed".
            DictionaryGateFaultCase(
                kind: .corpus,
                phaseMessage: "the corpus fault still fails the start visibly",
                detailMessage: "the corpus fault carries a written reason, not the opaque Foundation default",
                sessionFailedMessage: "a corpus fault must not read as a session failure",
                forbidsOpaqueBody: true,
                assertsRedPersistent: false,
                assertsNoCapture: false
            ),
        ]
    )
    func dictionaryGateFaultFailsStartWithDictionaryCard(faultCase: DictionaryGateFaultCase) async {
        let message = faultCase.makeFailure().localizedDescription
        let sut = await makeSUT(
            dictionaryPreparation: DictionaryPreparation(
                prepare: { beginFailureTokenizerURL },
                prepareJMDict: { throw faultCase.makeFailure() },
                jmdictSearchDegradation: { nil }
            )
        )

        sut.model.start()

        #expect(
            await pollUntil { sut.model.phase == .failed(message) },
            "\(faultCase.phaseMessage)"
        )
        let card = sut.model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionaryFailed
        }
        if faultCase.assertsRedPersistent {
            #expect(card?.style == .redPersistent)
        }
        #expect(card?.title == "Dictionary unavailable")
        #expect(card?.body == message)
        if let bodyDetail = faultCase.bodyDetail {
            #expect(
                card?.body.contains(bodyDetail) == true,
                "\(faultCase.detailMessage)"
            )
        }
        if faultCase.forbidsOpaqueBody {
            #expect(
                card?.body.contains("operation couldn’t be completed") == false
                    && card?.body.contains("operation couldn't be completed") == false,
                "\(faultCase.detailMessage)"
            )
        }
        #expect(
            !sut.model.toasts.toasts.contains { toast in toast.key == ToastKey.sessionFailed },
            "\(faultCase.sessionFailedMessage)"
        )
        if faultCase.assertsNoCapture {
            #expect(!sut.log.names.contains("capture.start"), "\(faultCase.captureMessage)")
        }

        if faultCase.includesHealthyRetry {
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
            #expect(await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle }, "the session winds down")
        }
    }

    @Test("a superseded start's dictionary fault cannot fail the start that replaced it")
    func supersededDictionaryFaultCannotFailReplacementStart() async {
        // Two attempts on one model. Attempt 1 parks in the dictionary gate and
        // is stopped; attempt 2 replaces it and owns `.starting`, also gated.
        // Only while attempt 2 owns the phase is attempt 1's late fault illegal
        // — that is the generation guard's case; with the phase back at `.idle`
        // the machine would drop the fault by itself.
        let gateA = AsyncGate()
        let gateB = AsyncGate()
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
            await pollUntil(timeout: resultTimeout) { sut.model.phase == .idle },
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
    gate: AsyncGate, failure: DictionaryStore.DictionaryStoreError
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

private struct BeginFailureSUT {
    let model: AppModel
    let controller: SessionController
    let engine: ScriptedASREngine
    let log: CallLog
}

/// One dictionary-gate fault row: which error the gate throws, the
/// body-detail pin that row carries, and which of the shared card facts
/// its assertions cover. File-scope and internal so the parameterized
/// gate test can take it as an argument.
struct DictionaryGateFaultCase: Sendable {
    enum Kind: Sendable {
        case smokeTest
        case indexBuild
        case fileSystem
        case corpus
    }

    let kind: Kind
    let phaseMessage: String
    let bodyDetail: String?
    let detailMessage: String
    let sessionFailedMessage: String
    let captureMessage: String
    let forbidsOpaqueBody: Bool
    let assertsRedPersistent: Bool
    let assertsNoCapture: Bool
    let includesHealthyRetry: Bool

    init(
        kind: Kind, phaseMessage: String, bodyDetail: String? = nil,
        detailMessage: String = "", sessionFailedMessage: String,
        captureMessage: String = "", forbidsOpaqueBody: Bool = false,
        assertsRedPersistent: Bool = true, assertsNoCapture: Bool = true,
        includesHealthyRetry: Bool = false
    ) {
        self.kind = kind
        self.phaseMessage = phaseMessage
        self.bodyDetail = bodyDetail
        self.detailMessage = detailMessage
        self.sessionFailedMessage = sessionFailedMessage
        self.captureMessage = captureMessage
        self.forbidsOpaqueBody = forbidsOpaqueBody
        self.assertsRedPersistent = assertsRedPersistent
        self.assertsNoCapture = assertsNoCapture
        self.includesHealthyRetry = includesHealthyRetry
    }

    /// The gate fault this row throws, built fresh per throw so the
    /// `@Sendable` gate closure captures only the row.
    func makeFailure() -> any Error {
        switch kind {
        case .smokeTest:
            DictionaryStore.DictionaryStoreError.smokeTestFailed(
                reason: "no entry for the smoke word"
            )
        case .indexBuild:
            DictionaryStore.DictionaryStoreError.indexBuildFailed(
                reason: "SQLite error 8: attempt to write a readonly database (macOS 15.5, SQLite 3.43.2)"
            )
        case .fileSystem:
            NSError(
                domain: NSCocoaErrorDomain, code: 640, // NSFileWriteOutOfSpaceError
                userInfo: nil
            )
        case .corpus:
            JMDictFTSIndex.IndexError.senseCountOverflow(maxOrd: 200)
        }
    }
}
