import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The staged-import owner's press surface: the legal press claim, the
/// side-effect-free preflight refusals, the late-probe fence, the frozen
/// confirmation dwell and the run-fact gate that drops any publication from
/// a job the owner no longer runs.
@MainActor
@Suite("Staged import press", Tier2Trait())
struct StagedImportPressTests {

    private func stagedModel(
        suite: String,
        url: URL = AppModelFileImportLockFixtures.tempFileURL()
    ) -> AppModel {
        AppModelFileImportLockFixtures.stagedModel(
            url: url, suite: "test.StagedImportPress.\(suite)"
        )
    }

    // MARK: - Preflight

    @Test("preflight probe failure restages with the probe reason")
    func preflightProbeFailure() async {
        let model = stagedModel(suite: "probefail")
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.probeFn = { _, _ in .failed(.unreadable) }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }

        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )

        #expect(preparation == .refused)
        let staging = model.importStaging
        #expect(staging?.control == .staging)
        #expect(staging?.jobState == .staged)
        #expect(staging?.progress == nil)
        #expect(staging?.failureReason == .unreadable)
        #expect(staging?.probeOutcome == .failed(.unreadable))
        #expect(staging?.durationMS == nil)
        #expect(staging?.trackReadout == nil)
        #expect(model.fileImportJob == nil, "a refused press never starts a run")
    }

    @Test("a cancelled preflight probe reads as aborted with no failure published", Tier0Trait())
    func preflightCancelledProbeAborts() async {
        let model = stagedModel(suite: "probecancel")
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.probeFn = { _, _ in .failed(.cancelled) }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }

        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )

        #expect(preparation == .aborted)
        let staging = model.importStaging
        #expect(staging?.control == .staging)
        #expect(staging?.progress == nil)
        #expect(staging?.failureReason == nil, "a cancellation is not a refusal reason")
        #expect(staging?.noticeTitle == nil)
        guard case .ready = staging?.probeOutcome else {
            Issue.record("prior ready outcome stands, got \(String(describing: staging?.probeOutcome))")
            return
        }
        #expect(model.fileImportJob == nil)
    }

    @Test("preflight refuses while the archive store is degraded")
    func preflightStoreDegraded() async {
        let model = stagedModel(suite: "degraded")
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.isStoreDegraded = { true }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }

        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )

        #expect(preparation == .refused)
        #expect(model.importStaging?.noticeTitle == "Archive unavailable")
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(model.fileImportJob == nil)
    }

    @Test("preflight model resolution failure restages with the model copy")
    func preflightMissingModel() async {
        let model = stagedModel(suite: "missingmodel")
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.resolveModel = { _ in nil }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }

        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )

        #expect(preparation == .refused)
        #expect(model.importStaging?.noticeTitle == "Couldn’t prepare the model")
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(model.importStaging?.durationMS == 3000, "the staged facts stand")
        #expect(model.fileImportJob == nil)
    }

    @Test("a degraded archive refuses the claim in place with its notice")
    func claimRefusesDegradedArchive() {
        let model = stagedModel(suite: "claimdegraded")
        let before = model.importStaging

        let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: true
        )

        #expect(attempt == nil)
        #expect(model.importStaging?.noticeTitle == "Archive unavailable")
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(model.importStaging?.picks == before?.picks)
        #expect(model.fileImportJob == nil)
    }
}

extension StagedImportPressTests {

    // MARK: - Late preflight results

    @Test("a late preflight probe after cancel cannot overwrite newer picks")
    func lateProbeAfterCancelKeepsNewerPicks() async {
        let model = stagedModel(suite: "latepick")
        let gate = AsyncGate()
        defer { gate.open() }
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let result = FileImportJobFixtures.probeResult()
        seams.probeFn = { _, _ in
            await gate.wait()
            return .ready(result, route: .audioFile)
        }
        model.fileImportSeams = seams
        let press = Task { await model.pressTranscribe() }
        #expect(await pollUntil { gate.isEntered })
        #expect(model.importStaging?.control == .preflight)

        model.cancelStaging()
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        var edited = model.importStaging?.picks ?? FileImportPicks(
            modelChoice: .lite, targetLang: "de", provider: .deepl
        )
        edited.modelChoice = .lite
        edited.targetLang = "de"
        edited.provider = .deepl
        model.updateStagingPicks(edited)
        #expect(model.importStaging?.picks == edited)

        gate.open()
        await press.value

        let staging = model.importStaging
        #expect(staging?.control == .staging)
        #expect(staging?.picks == edited, "the abandoned preflight probe never republishes its old snapshot")
        #expect(staging?.fileName == "mimidasu-import-lock-fixture.m4a")
        #expect(staging?.noticeTitle == nil)
        #expect(staging?.failureReason == nil)
        #expect(model.fileImportJob == nil)
    }

    @Test("a late preflight probe after cancel cannot overwrite a completed swap")
    func lateProbeAfterCancelKeepsCompletedSwap() async throws {
        let directory = try TemporaryDirectory()
        let first = directory.fileURL("first.wav")
        try writeFileImportWAV(url: first, seconds: 0.5, tone: true)
        let second = directory.fileURL("second.wav")
        try writeFileImportWAV(url: second, seconds: 1.0, tone: true)
        let model = stagedModel(suite: "lateswap", url: first)
        let gate = AsyncGate()
        defer { gate.open() }
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let result = FileImportJobFixtures.probeResult()
        seams.probeFn = { _, _ in
            await gate.wait()
            return .ready(result, route: .audioFile)
        }
        model.fileImportSeams = seams
        let press = Task { await model.pressTranscribe() }
        #expect(await pollUntil { gate.isEntered })
        #expect(model.importStaging?.control == .preflight)

        model.cancelStaging()
        model.swapStagedFile(url: second, securityScoped: false)
        #expect(await pollUntil(timeout: resultTimeout) {
            model.importStaging?.fileName == "second.wav"
                && model.importStaging?.isProbing == false
        })
        let swapped = model.importStaging
        #expect(swapped?.control == .staging)
        #expect((900 ... 1100).contains(swapped?.durationMS ?? -1))

        gate.open()
        await press.value

        let staging = model.importStaging
        #expect(staging?.fileName == "second.wav")
        #expect(staging?.durationMS == swapped?.durationMS)
        #expect(staging?.trackReadout == swapped?.trackReadout)
        #expect(staging?.picks == swapped?.picks)
        #expect(staging?.control == .staging)
        #expect(staging?.noticeTitle == nil)
        #expect(model.importStagedURL == second)
        #expect(model.fileImportJob == nil)
    }

    @Test("quit aborts a gated preflight probe and restores staging with no failure")
    func quitAbortsGatedPreflightProbe() async {
        let model = stagedModel(suite: "quitprobe")
        let gate = AsyncGate()
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.probeFn = { _, _ in
            await gate.wait()
            return .ready(FileImportJobFixtures.probeResult(), route: .audioFile)
        }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }
        let preparation = Task {
            await model.stagedImport.preparePress(
                attempt: attempt, seams: seams, pressedAt: Date()
            )
        }
        #expect(await pollUntil { gate.isEntered })

        model.stagedImport.abortPressForQuit()
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)

        gate.open()
        let outcome = await preparation.value
        #expect(outcome == .aborted)
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.failureReason == nil)
        #expect(model.importStaging?.noticeTitle == nil)
        #expect(model.fileImportJob == nil)
    }

    // MARK: - Phase-2 confirmation dwell

    @Test("the confirmation dwell is a distinct control phase that freezes edits, swaps and presses")
    func confirmationDwellFreezesCapabilities() async {
        let model = stagedModel(suite: "dwell")
        let seams = AppModelFileImportLockFixtures.testSeams(model: model)
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }
        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        guard case let .ready(prepared) = preparation else {
            Issue.record("preflight unexpectedly refused: \(preparation)")
            return
        }
        let picksBefore = model.importStaging?.picks
        model.stagedImport.awaitConfirmation(
            attempt: attempt, prepared: prepared, seams: seams
        )

        #expect(model.importStaging?.control == .awaitingConfirmation)
        #expect(model.pendingImportPhase2Confirmation)
        #expect(model.importStaging?.jobState == .staged, "the shell reads staged during the dwell")
        #expect(model.importStaging?.progress == nil)
        #expect(model.importStaging?.canEditPicks == false)
        #expect(model.importStaging?.canSwapFile == false)
        #expect(model.importStaging?.canBeginPress == false)

        var edited = picksBefore ?? FileImportPicks(
            modelChoice: .lite, targetLang: "de", provider: .deepl
        )
        edited.modelChoice = .lite
        model.updateStagingPicks(edited)
        #expect(model.importStaging?.picks == picksBefore, "picks freeze behind the confirmation")
        model.swapStagedFile(
            url: URL(fileURLWithPath: "/tmp/mimidasu-dwell-swap.wav"),
            securityScoped: false
        )
        #expect(model.importStaging?.isProbing == false, "no swap probe starts during the dwell")
        #expect(model.importStaging?.fileName == "mimidasu-import-lock-fixture.m4a")
        #expect(model.pendingImportPress == prepared)
        #expect(
            model.stagedImport.claimPress(settingsTarget: "en", archiveDegraded: false) == nil,
            "a re-press behind the confirmation is refused"
        )

        model.declineImportPhase2Cancellation()
        #expect(!model.pendingImportPhase2Confirmation)
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.canEditPicks == true)
        #expect(model.importStaging?.canSwapFile == true)
        #expect(model.importStaging?.canBeginPress == true)
        #expect(model.importStaging?.picks == picksBefore)
        #expect(model.fileImportJob == nil)
    }

    @Test("cancelling during the dwell aborts the press back to staged")
    func cancelDuringDwellReturnsToStaged() async {
        let model = stagedModel(suite: "dwellcancel")
        let seams = AppModelFileImportLockFixtures.testSeams(model: model)
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }
        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        guard case let .ready(prepared) = preparation else {
            Issue.record("preflight unexpectedly refused: \(preparation)")
            return
        }
        model.stagedImport.awaitConfirmation(
            attempt: attempt, prepared: prepared, seams: seams
        )

        model.cancelStaging()

        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(!model.pendingImportPhase2Confirmation)
        #expect(model.pendingImportPress == nil)
        #expect(model.importStaging?.canEditPicks == true)
    }

    @Test("a confirm refusal due to a changed file restages with the unavailable notice")
    func confirmationRefusalRestagesWithNotice() async {
        let model = stagedModel(suite: "dwellrefuse")
        let seams = AppModelFileImportLockFixtures.testSeams(model: model)
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }
        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        guard case let .ready(prepared) = preparation else {
            Issue.record("preflight unexpectedly refused: \(preparation)")
            return
        }
        model.stagedImport.awaitConfirmation(
            attempt: attempt, prepared: prepared, seams: seams
        )
        guard let pending = model.stagedImport.takeConfirmation() else {
            Issue.record("the dwell retained a press")
            return
        }
        #expect(!model.pendingImportPhase2Confirmation)

        let changed = FileImportFileStat(
            sizeBytes: 99999, modificationDate: nil, pathExtension: "m4a"
        )
        #expect(changed != pending.prepared.stat)
        model.stagedImport.refuseConfirmation(
            attempt: pending.attempt, notice: FileImportCopy.fileUnavailable
        )

        #expect(model.importStaging?.noticeTitle == "File unavailable")
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.progress == nil)
        #expect(model.pendingImportPress == nil)
        #expect(model.fileImportJob == nil)
        #expect(model.importStaging?.canEditPicks == true)
    }

    @Test("proceeding from the dwell starts the run job in checkingOut")
    func dwellProceedStartsRun() async {
        let model = stagedModel(suite: "dwellproceed")
        let seams = AppModelFileImportLockFixtures.testSeams(model: model)
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("a ready staged panel must claim the press")
            return
        }
        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        guard case let .ready(prepared) = preparation else {
            Issue.record("preflight unexpectedly refused: \(preparation)")
            return
        }
        model.stagedImport.awaitConfirmation(
            attempt: attempt, prepared: prepared, seams: seams
        )
        guard let pending = model.stagedImport.takeConfirmation() else {
            Issue.record("the dwell retained a press")
            return
        }

        let job = model.stagedImport.proceed(
            attempt: pending.attempt, prepared: pending.prepared, seams: pending.seams
        )

        #expect(job != nil)
        #expect(model.fileImportJob === job)
        #expect(model.importStaging?.control == .checkingOut)
        #expect(model.importStaging?.progress?.jobState == .checkingOut)
        #expect(model.importStaging?.progress?.totalMS == 3000)
        #expect(!model.pendingImportPhase2Confirmation)
        #expect(model.pendingImportPress == nil)
        #expect(await pollUntil(timeout: resultTimeout) { model.importStaging == nil })
    }

    // MARK: - Run-owned facts

    @Test("a run fact from a non-active job is dropped")
    func staleJobReportIsIgnored() {
        let model = stagedModel(suite: "stalejob")
        let seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let active = FileImportJob(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            securityScoped: false, seams: seams
        )
        model.stagedImport.activeJob = active
        let before = model.importStaging
        let stray = FileImportJob(
            url: URL(fileURLWithPath: "/tmp/mimidasu-stray.wav"),
            securityScoped: false, seams: seams
        )

        model.stagedImport.apply(.restage(FileImportCopy.noSpeech), from: stray)
        #expect(model.importStaging == before, "a non-active job changes nothing")

        model.stagedImport.apply(
            .progress(FileImportRunProgress(
                state: .preparing, processedMS: 0, saved: nil, eta: nil,
                indeterminate: true, elapsedSeconds: 1
            )),
            from: active
        )
        #expect(model.importStaging?.control == .preparing)
        #expect(model.importStaging?.progress?.elapsedSeconds == 1)

        model.stagedImport.apply(.restage(FileImportCopy.noSpeech), from: active)
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.noticeTitle == "No speech detected")
        #expect(model.importStaging?.progress == nil)
        #expect(model.importStaging?.failureReason == nil)
        #expect(model.importStaging?.swapRejection == nil)
    }

    // MARK: - Capability answers

    @Test("the published capability answers follow the authoritative control phase")
    func capabilityAnswersFollowControl() {
        var staged = FileImportJobFixtures.staging()
        #expect(staged.panel == .staging)
        #expect(staged.canEditPicks && staged.canSwapFile && staged.canBeginPress)
        #expect(staged.escapeAction == .cancelStaging)
        #expect(staged.jobState == .staged)

        var probing = staged
        probing.isProbing = true
        probing.probeOutcome = nil
        #expect(!probing.canEditPicks && !probing.canSwapFile && !probing.canBeginPress)

        var swapProbing = staged
        swapProbing.isProbing = true
        #expect(!swapProbing.canEditPicks && !swapProbing.canBeginPress)
        #expect(swapProbing.canSwapFile && swapProbing.warning == nil,
                "a replacement may supersede an in-flight swap probe")

        var swapRejected = staged
        swapRejected.swapRejection = .unreadable
        #expect(swapRejected.warning == .swapRejected(.unreadable))
        #expect(swapRejected.canEditPicks && swapRejected.canSwapFile && swapRejected.canBeginPress)

        var failed = staged
        failed.probeOutcome = .failed(.noAudioTrack)
        failed.failureReason = .noAudioTrack
        #expect(failed.panel == .probeError)
        #expect(failed.probeFailure == .noAudioTrack)
        #expect(failed.probeRefused)
        #expect(!failed.canBeginPress)

        var preflight = staged
        preflight.control = .preflight
        #expect(preflight.panel == .staging)
        #expect(preflight.jobState == .preflight)
        #expect(!preflight.canEditPicks && !preflight.canSwapFile && !preflight.canBeginPress)
        #expect(preflight.escapeAction == .cancelStaging)

        var dwell = staged
        dwell.control = .awaitingConfirmation
        #expect(dwell.panel == .staging)
        #expect(dwell.jobState == .staged)
        #expect(!dwell.canEditPicks && !dwell.canSwapFile && !dwell.canBeginPress)

        var running = staged
        running.control = .transcribing
        #expect(running.panel == .run)
        #expect(running.jobState == .transcribing)
        #expect(running.escapeAction == .cancelRun)
        #expect(!running.canEditPicks && !running.canSwapFile && !running.canBeginPress)

        var prompting = staged
        prompting.control = .prompting
        prompting.noticeTitle = "Transcription failed"
        prompting.noticeBody = "An attempt failed."
        #expect(prompting.panel == .run)
        #expect(prompting.escapeAction == .none)
        #expect(prompting.warning == .notice(title: "Transcription failed", body: "An attempt failed."))
    }

    @Test("the press readiness folds the catalog and resolved-model environment facts")
    func pressReadinessFoldsEnvironment() {
        var state = FileImportJobFixtures.staging()
        state.picks.translateAfter = false
        let modelURL = URL(fileURLWithPath: "/tmp/model.gguf")

        #expect(state.transcribeReadiness(
            catalogLoaded: false, providerOptions: [], resolvedModelURL: modelURL
        ).canPress, "the catalog is irrelevant with translation off")
        #expect(state.transcribeReadiness(
            catalogLoaded: true, providerOptions: [], resolvedModelURL: modelURL
        ).canPress)
        #expect(!state.transcribeReadiness(
            catalogLoaded: true, providerOptions: [], resolvedModelURL: nil
        ).canPress, "the picked model must resolve on disk")

        state.picks.translateAfter = true
        state.picks.provider = .deepl
        let loading = state.transcribeReadiness(
            catalogLoaded: false, providerOptions: [], resolvedModelURL: modelURL
        )
        #expect(!loading.canPress, "a target catalog still loading blocks the press")
        #expect(loading.providerUnavailableNote != nil, "an unselectable external pick names its note")

        var notReady = state
        notReady.control = .awaitingConfirmation
        #expect(!notReady.transcribeReadiness(
            catalogLoaded: true, providerOptions: [], resolvedModelURL: modelURL
        ).canPress)
    }
}
