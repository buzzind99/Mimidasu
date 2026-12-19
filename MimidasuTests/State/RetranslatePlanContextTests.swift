@testable import Mimidasu
import Testing

@MainActor
@Suite("RetranslatePlanContextTests", Tier2Trait())
struct RetranslatePlanContextTests {
    private let harness = RetranslateHarness(suite: "test.RetranslatePlanContext")

    private func makeModel() async -> AppModel {
        await harness.makeModel()
    }

    @Test("copies the persisted re-translate selection and target")
    func copiesSettingsSelectionAndTarget() async {
        let model = await makeModel()
        model.translationSettings.selectRetranslate(.deepl)
        model.translationSettings.select(TargetLanguage(code: "de"))

        let plan = model.retranslate.plan(
            surface: .live,
            target: model.translationSettings.targetLanguage
        )

        #expect(plan.context.selection == .deepl)
        #expect(plan.context.effectiveSelection == .deepl)
        #expect(plan.context.target == TargetLanguage(code: "de"))
    }

    @Test("passes an explicit picker selection through")
    func explicitSelectionPassedThrough() async {
        let model = await makeModel()
        model.translationSettings.selectRetranslate(.session)

        let plan = model.retranslate.plan(surface: .archive, target: .english, selection: .google)

        #expect(plan.context.selection == .google)
        #expect(plan.context.effectiveSelection == .google)
    }

    @Test("the row facade returns the plan's row")
    func rowFacadeMatchesPlan() async {
        let model = await makeModel()
        let entry = SessionEntry(sentence: makeSentence(index: 2))
        let plan = model.retranslate.plan(surface: .live, target: .english)

        let row = model.retranslate.rowPlan(for: entry, surface: .live, target: .english)

        #expect(row == plan.row(for: entry))
    }

    @Test("copies the target's probe evidence")
    func copiesTierFacts() async {
        let model = await makeModel()
        model.translationSession.appleHighFidelityProbe = (installed: false, targetCode: "en")

        let plan = model.retranslate.plan(surface: .live, target: .english)

        #expect(plan.context.tier.highFidelityKnownUnavailable)
        #expect(!plan.context.tier.highFidelityOffered)
    }

    @Test("copies the live Apple identity")
    func copiesAppleIdentity() async {
        let model = await makeModel()

        let plan = model.retranslate.plan(surface: .live, target: .english)

        #expect(plan.context.live.activeEngineKind == .appleFast)
        #expect(plan.context.live.attachedProvider == nil)
        #expect(plan.context.live.runsFast == !AppleTierAvailability.supportsStrategySelection)
        #expect(!plan.context.live.runsHighFidelity)
    }

    @Test("copies the live external identity")
    func copiesExternalIdentity() async {
        let model = await makeModel()
        model.translationSession.activeTranslationEngine = .external
        model.translationSession.activeExternalProvider = .deepl

        let plan = model.retranslate.plan(surface: .live, target: .english)

        #expect(plan.context.live.activeEngineKind == .deepl)
        #expect(plan.context.live.attachedProvider == .deepl)
        #expect(!plan.context.live.runsFast)
        #expect(!plan.context.live.runsHighFidelity)
    }

    @Test("copies the live queue's unavailable gate")
    func copiesQueueUnavailableGate() async {
        let model = await makeModel()
        model.translationSession.handleStatus(.unavailable("boom", .permanent))

        #expect(model.retranslate.plan(surface: .live, target: .english).context.live.queueUnavailable)

        model.translationSession.handleStatus(.ready)
        #expect(!model.retranslate.plan(surface: .live, target: .english).context.live.queueUnavailable)

        model.translationSession.handleStatus(.unavailable("boom", .permanent))
        model.translationSession.sessionDidEnd()
        #expect(
            !model.retranslate.plan(surface: .live, target: .english).context.live.queueUnavailable,
            "a session boundary leaves the gate open for the next session"
        )
    }

    @Test("the gate publishes on the flip only, never on the per-batch churn")
    func queueUnavailableGatePublishesOnlyOnFlip() async {
        let model = await makeModel()
        model.phase = .running
        model.translationSettings.selectRetranslate(.session)
        model.translationSession.workerAttached = true
        let entry = SessionEntry(sentence: makeSentence(index: 0))
        let row = model.retranslate.plan(surface: .live, target: .english).row(for: entry)
        #expect(row.isEnabled, "precondition: a live row with a worker can be retried")

        let gate = ObservedValuesRecorder(read: { model.translationSession.queueUnavailable })
        let rowEnabled = ObservedValuesRecorder(read: {
            model.retranslate.plan(surface: .live, target: .english).row(for: entry).isEnabled
        })

        // The queue's per-batch churn: neither reader may wake.
        model.translationSession.handleStatus(.translating)
        model.translationSession.handleStatus(.ready)
        await flushObservations()
        #expect(gate.values.isEmpty, "batch churn never writes the gate")
        #expect(rowEnabled.values.isEmpty, "so the row plan's reader stays asleep")

        // The one status fact the gate owns wakes both.
        model.translationSession.handleStatus(.unavailable("offline", .permanent))
        await flushObservations()
        #expect(gate.values == [true], "the gate publishes the flip")
        #expect(rowEnabled.values == [false], "and the row gate re-reads disabled")

        model.translationSession.handleStatus(.ready)
        await flushObservations()
        #expect(gate.values == [true, false], "and publishes the recovery")
        #expect(rowEnabled.values == [false, true], "re-enabling the row")
    }

    @Test("reads the observable worker mirror the queue's callback keeps in sync")
    func copiesWorkerMirror() async {
        let model = await makeModel()
        let idle = model.retranslate.plan(surface: .live, target: .english)

        #expect(!idle.context.live.workerAttached)

        model.translationSession.workerAttached = true
        let mirrorOnly = model.retranslate.plan(surface: .live, target: .english)

        #expect(mirrorOnly.context.live.workerAttached)

        let worker = await harness.attachWorker(model)
        defer { worker.cancel() }

        let attached = model.retranslate.plan(surface: .live, target: .english)

        #expect(attached.context.live.workerAttached)
    }

    @Test("copies stored keys and configured providers separately")
    func copiesKeys() async {
        let model = await makeModel()
        try? model.translationSettings.saveKey("sk-google", for: .google)
        try? model.translationSettings.saveKey("sk-deepl", for: .deepl)
        model.translationSettings.setTestResult(.success, for: .google)

        let plan = model.retranslate.plan(surface: .live, target: .english)

        #expect(plan.context.keys.keyed == [.google, .deepl])
        #expect(plan.context.keys.configured == [.google])
    }

    @Test("copies the phase liveness")
    func copiesPhase() async {
        let model = await makeModel()

        model.phase = .paused
        let livePlan = model.retranslate.plan(surface: .live, target: .english)

        #expect(livePlan.context.live.phaseIsLive)

        model.phase = .idle
        let idlePlan = model.retranslate.plan(surface: .live, target: .english)

        #expect(!idlePlan.context.live.phaseIsLive)
    }

    @Test("copies the archive job's running flag")
    func copiesArchiveJobFlag() async {
        let model = await makeModel()
        let idlePlan = model.retranslate.plan(surface: .archive, target: .english)

        #expect(!idlePlan.context.row.archiveJobRunning)

        let claimed = model.archiveTranslationJob.claim(ArchiveTranslationJobFixtures.makeRequest())
        let runningPlan = model.retranslate.plan(surface: .archive, target: .english)

        #expect(claimed)
        #expect(runningPlan.context.row.archiveJobRunning)
    }

    @Test("copies pending indexes, the marker toggle, and the probe target")
    func copiesRowFacts() async {
        let model = await makeModel()
        // Two parked lane clicks own the pending indexes; the divide is
        // driven through the retry path, not seeded by hand.
        let gate = LaneGatedEngine()
        model.phase = .running
        try? model.translationSettings.saveKey("sk-test-google", for: .google)
        model.translationSettings.selectRetranslate(.google)
        model.retranslate.retranslateEngineFactory = { _, _ in gate }
        let first = makeSentence(index: 3)
        let second = makeSentence(index: 5)
        model.sessionController.onSentence?(first)
        model.sessionController.onSentence?(second)
        model.retranslate.retranslateSentence(first)
        model.retranslate.retranslateSentence(second)
        defer { gate.openGate() }
        #expect(
            await pollUntil(timeout: 5) {
                model.retranslate.pendingRetranslations == [3, 5]
            },
            "both parked retries own their markers"
        )
        model.translationSettings.showsRetranslateMarker = false
        model.translationSession.appleHighFidelityProbe = (installed: true, targetCode: "de")

        let plan = model.retranslate.plan(surface: .live, target: .english)

        #expect(plan.context.row.pendingIndexes == [3, 5])
        #expect(!plan.context.row.showsMarker)
        #expect(plan.context.row.probeTargetCode == "de")
    }

    @Test("a probe landing re-routes the live plan and refreshes its options")
    func probeLandingChangesLivePlan() async throws {
        try TestEnvironment.requireMacOS26_4("the strategy probe requires macOS 26.4")
        let model = await makeModel()
        model.phase = .running
        model.translationSettings.selectRetranslate(.appleFast)

        let before = model.retranslate.plan(surface: .live, target: .english)

        #expect(before.route == .lane(.appleFast))
        #expect(before.options.contains(where: { option in option.engine == .appleHighFidelity }))

        model.translationSession.appleHighFidelityProbe = (installed: false, targetCode: "en")
        let after = model.retranslate.plan(surface: .live, target: .english)

        #expect(after.route == .session)
        #expect(!after.options.contains(where: { option in option.engine == .appleFast }))
        #expect(!after.options.contains(where: { option in option.engine == .appleHighFidelity }))
    }

    @Test("a click-time explicit selection survives a later settings change")
    func clickTimeSelectionSurvivesSettingsChange() async {
        let model = await makeModel()
        model.translationSettings.selectRetranslate(.appleFast)

        let clickTime = model.retranslate.plan(
            surface: .live, target: .english, selection: .google
        )

        model.translationSettings.selectRetranslate(.deepl)
        let later = model.retranslate.plan(
            surface: .live, target: .english, selection: .google
        )

        #expect(clickTime.context.selection == .google)
        #expect(later.context.selection == .google)
    }

    @Test("high-fidelity evidence is scoped to the plan's target")
    func targetScopesHighFidelityEvidence() async throws {
        try TestEnvironment.requireMacOS26_4("the strategy probe requires macOS 26.4")
        let model = await makeModel()
        model.translationSettings.select(TargetLanguage.english)
        model.translationSession.appleHighFidelityProbe = (installed: false, targetCode: "en")
        model.translationSettings.select(TargetLanguage(code: "de"))

        let english = model.retranslate.plan(surface: .archive, target: .english)
        let german = model.retranslate.plan(surface: .archive, target: TargetLanguage(code: "de"))

        #expect(english.context.tier.highFidelityKnownUnavailable)
        #expect(!german.context.tier.highFidelityKnownUnavailable)
        #expect(!english.context.tier.highFidelityOffered)
        #expect(german.context.tier.highFidelityOffered)
        #expect(english.defaultEngine == .appleFast)
        #expect(german.defaultEngine == .appleHighFidelity)
        #expect(!english.options.contains(where: { option in option.engine == .appleHighFidelity }))
        #expect(german.options.contains(where: { option in option.engine == .appleHighFidelity }))
    }
}
