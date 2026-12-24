import Foundation
@testable import Mimidasu
import Synchronization
import Testing

@MainActor
@Suite("FileImport model identity", Tier2Trait())
struct FileImportModelIdentityTests {

    private func legacyArtifact() -> ASRModelArtifact {
        .haasV10
    }

    @Test("preparePress freezes the resolved legacy artifact URL and model ID")
    func preparePressFreezesLegacyArtifact() async {
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            suite: "test.FileImportIdentity.legacy"
        )
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let legacyURL = URL(fileURLWithPath: "/tmp/legacy-haas.gguf")
        seams.resolveModel = { choice in
            ResolvedASRModel(
                choice: choice, artifact: legacyArtifact(), url: legacyURL, source: .downloaded
            )
        }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("ready staging must claim the press")
            return
        }
        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        guard case let .ready(prepared) = preparation else {
            Issue.record("expected ready preparation, got \(preparation)")
            return
        }
        #expect(prepared.modelURL == legacyURL)
        #expect(prepared.modelID == "Haas-ja-v1.0-GGUF")
    }

    @Test("preparePress freezes the current target artifact URL and model ID")
    func preparePressFreezesCurrentArtifact() async {
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            suite: "test.FileImportIdentity.current"
        )
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        let currentURL = URL(fileURLWithPath: "/tmp/current-haas.gguf")
        seams.resolveModel = { choice in
            ResolvedASRModel(
                choice: choice, artifact: choice.currentArtifact, url: currentURL, source: .downloaded
            )
        }
        guard let attempt = model.stagedImport.claimPress(
            settingsTarget: "en", archiveDegraded: false
        ) else {
            Issue.record("ready staging must claim the press")
            return
        }
        let preparation = await model.stagedImport.preparePress(
            attempt: attempt, seams: seams, pressedAt: Date()
        )
        guard case let .ready(prepared) = preparation else {
            Issue.record("expected ready preparation, got \(preparation)")
            return
        }
        #expect(prepared.modelURL == currentURL)
        #expect(prepared.modelID == "Haas-ja-v1.5-GGUF")
    }

    @Test("detached import metadata records the frozen artifact model ID")
    func detachedImportRecordsFrozenModelID() async {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2.5)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment("こんにちは")])]
        }
        let harness = FileImportJobFixtures.makeHarness(
            asr: asr, decoder: FileImportFakeDecoder(),
            resolveModelFn: { choice in
                ResolvedASRModel(
                    choice: choice, artifact: .haasV10,
                    url: URL(fileURLWithPath: "/tmp/legacy.gguf"), source: .downloaded
                )
            }
        )
        var prepared = FileImportJobFixtures.preparedPress(harness)
        prepared.modelID = "Haas-ja-v1.0-GGUF"
        prepared.modelURL = URL(fileURLWithPath: "/tmp/legacy.gguf")
        harness.job.proceedAfterPreflight(prepared)
        #expect(await pollUntil { !harness.recorder.terminals.isEmpty })
        guard case let .completed(sessionID) = harness.recorder.terminals.first else {
            Issue.record("expected a completed import, got \(harness.recorder.terminals)")
            return
        }
        let summary = harness.store.summaryResult(id: sessionID).successValue ?? nil
        #expect(summary?.model == "Haas-ja-v1.0-GGUF")
    }
}

@MainActor
@Suite("Model update import gates", Tier2Trait())
struct ModelUpdateImportGateTests {

    @Test("import entry refuses with visible notices during update or quarantine")
    func stagingRefusedWithNotices() async {
        let model = makeIdleModel(suite: "test.ImportGate.entry")
        await model.initialModelCheck?.value
        let wav = URL(fileURLWithPath: "/tmp/voice.wav")
        let record = model.modelTransfers.begin(.update, for: .haas)
        #expect(!model.stageImportedFile(url: wav, securityScoped: false))
        #expect(model.toasts.toasts.contains { toast in
            toast.title == FileImportCopy.entryModelUpdating.title
                && toast.body == FileImportCopy.entryModelUpdating.body
        })
        model.modelTransfers.clearRecord(record.epoch, for: .haas)
        let quarantine = model.sessionController.runtimeQuarantine
        defer { quarantine.resetForTesting() }
        quarantine.latch()
        #expect(!model.stageImportedFile(url: wav, securityScoped: false))
        #expect(model.toasts.toasts.contains { toast in
            toast.title == FileImportCopy.entryRuntimeQuarantined.title
                && toast.body == FileImportCopy.entryRuntimeQuarantined.body
        })
    }

    @Test("press transcribe does not claim or start a run while updating or quarantined")
    func pressRefusedWhileUpdating() async {
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            suite: "test.ImportGate.press"
        )
        let record = model.modelTransfers.begin(.update, for: .haas)
        await model.pressTranscribe()
        #expect(model.fileImportJob == nil)
        #expect(model.importStaging?.control == .staging)
        model.modelTransfers.clearRecord(record.epoch, for: .haas)
        let quarantine = model.sessionController.runtimeQuarantine
        defer { quarantine.resetForTesting() }
        quarantine.latch()
        await model.pressTranscribe()
        #expect(model.fileImportJob == nil)
        #expect(model.importStaging?.control == .staging)
    }

    @Test("press aborts back to staging with a notice when an update starts during preflight")
    func pressAbortsWhenGateLatchesDuringProbe() async {
        let model = AppModelFileImportLockFixtures.stagedModel(
            url: AppModelFileImportLockFixtures.tempFileURL(),
            suite: "test.ImportGate.pressAbort"
        )
        let entered = Mutex(false)
        let release = Mutex(false)
        var seams = AppModelFileImportLockFixtures.testSeams(model: model)
        seams.probeFn = { url, _ in
            entered.withLock { value in value = true }
            while !release.withLock({ value in value }) {
                try? await Task.sleep(for: .milliseconds(1))
            }
            return .ready(FileProbeResult(
                url: url, durationMS: 3000, sourceExt: "m4a", fileSizeBytes: 12345,
                trackReadout: "Japanese · AAC", formatReadout: "M4A"
            ), route: .audioFile)
        }
        model.fileImportSeams = seams
        let press = Task { await model.pressTranscribe() }
        #expect(await pollUntil(timeout: resultTimeout) { entered.withLock { value in value } })
        let record = model.modelTransfers.begin(.update, for: .haas)
        release.withLock { value in value = true }
        await press.value
        #expect(model.fileImportJob == nil)
        #expect(model.importStaging?.control == .staging)
        #expect(model.importStaging?.noticeTitle == FileImportCopy.entryModelUpdating.title)
        #expect(model.importStaging?.noticeBody == FileImportCopy.entryModelUpdating.body)
        model.modelTransfers.clearRecord(record.epoch, for: .haas)
    }
}
