import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Scripted ASR lane for the import job suites: VAD spans and per-call
/// decode results are queued by the test; the decode hook runs inside the
/// call so a test can latch the job's cancel token at an exact piece.
final class FileImportFakeASR: FileImportASR, @unchecked Sendable {
    struct State {
        var spans: [(startS: Double, endS: Double)] = []
        var spansError: ASREngineError?
        var decodeResults: [Result<[DecodedSegment], ASREngineError>] = []
        var decodeCalls = 0
        var decodedCounts: [Int] = []
        var vadCalls = 0
        var onDecode: (@Sendable (Int) -> Void)?
        var onVAD: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var decodeCalls: Int {
        state.withLock { current in current.decodeCalls }
    }

    var decodedCounts: [Int] {
        state.withLock { current in current.decodedCounts }
    }

    var vadCalls: Int {
        state.withLock { current in current.vadCalls }
    }

    func configure(_ body: (inout State) -> Void) {
        state.withLock { current in body(&current) }
    }

    func vadSpans(pcm: [Float]) throws -> [(startS: Double, endS: Double)] {
        state.withLock { current in current.vadCalls += 1 }
        let hook = state.withLock { current in current.onVAD }
        hook?()
        let snapshot = state.withLock { current in
            (current.spans, current.spansError)
        }
        if let error = snapshot.1 {
            throw error
        }
        return snapshot.0
    }

    func decodeSpan(pcm: [Float]) throws -> [DecodedSegment] {
        let call = state.withLock { current -> Int in
            current.decodeCalls += 1
            current.decodedCounts.append(pcm.count)
            return current.decodeCalls
        }
        let hook = state.withLock { current in current.onDecode }
        hook?(call)
        let result = state.withLock { current -> Result<[DecodedSegment], ASREngineError> in
            current.decodeResults.isEmpty ? .success([]) : current.decodeResults.removeFirst()
        }
        switch result {
        case let .success(segments): return segments
        case let .failure(error): throw error
        }
    }
}

/// Scripted decode lane: serves fixed-size chunks of a constant sample
/// value, optionally parking one serve on a gate and reporting a forced
/// total for the backstop test.
final class FileImportFakeDecoder: FileImportDecoding, @unchecked Sendable {
    struct State {
        var chunkCount = 3
        var samplesPerChunk = 16000
        var sampleValue: Float = 0.1
        var served = 0
        var handed = 0
        var forcedTotal: Int?
        var gate: AsyncGate?
        var gateAtServe: Int?
        var errorAtServe: Int?
        var sampleValuesByServe: [Int: Float] = [:]
        var customChunksByServe: [Int: [Float]] = [:]
        var onServe: (@Sendable (Int) -> Void)?
    }

    private let state = Mutex(State())
    let anchor: Double

    init(anchor: Double = 0) {
        self.anchor = anchor
    }

    func configure(_ body: (inout State) -> Void) {
        state.withLock { current in body(&current) }
    }

    var totalHandedOut: Int {
        get async {
            state.withLock { current in current.forcedTotal ?? current.handed }
        }
    }

    var startOffsetSeconds: Double {
        get async { anchor }
    }

    func nextChunk(maxSamples: Int) async throws -> [Float]? {
        let serve = state.withLock { current -> Int in
            current.served += 1
            return current.served
        }
        let snapshot = state.withLock { current in
            (current.onServe, current.gate, current.gateAtServe, current.chunkCount,
             current.samplesPerChunk, current.sampleValue, current.errorAtServe,
             current.sampleValuesByServe[serve] ?? current.sampleValue,
             current.customChunksByServe[serve])
        }
        snapshot.0?(serve)
        if snapshot.1 != nil, snapshot.2 == serve {
            await snapshot.1?.wait()
        }
        if snapshot.6 == serve {
            throw FileDecodeError.readFailed("fake decode failure")
        }
        guard serve <= snapshot.3 else { return nil }
        let chunk = snapshot.8 ?? Array(repeating: snapshot.7, count: snapshot.4)
        state.withLock { current in current.handed += chunk.count }
        return chunk
    }
}

/// The job callbacks' landing pad: every published staging snapshot,
/// terminal outcome, and prompt request, in arrival order.
@MainActor
final class FileImportRecorder {
    var snapshots: [FileImportStaging] = []
    var terminals: [FileImportTerminal] = []
    var prompts: [Int] = []
}

/// Late-bound job reference for fake hooks that must latch the job's
/// flags from inside a decode/serve call, before the job exists. The
/// flags box is relayed separately (hoisted on the main actor when the
/// job is bound) so the `@Sendable` hooks never reach through the
/// main-actor-isolated job to touch it.
final class FileImportJobSlot: @unchecked Sendable {
    var job: FileImportJob?
    var flags: FileImportRunFlags?
    var projection: ArchiveProjection?
}

/// The import job suites' shared construction: an isolated store and
/// projection, a job wired to recorders, and seam overrides per test.
enum FileImportJobFixtures {
    struct Harness {
        var job: FileImportJob
        var recorder: FileImportRecorder
        var slot: FileImportJobSlot
        var store: ArchiveStore
        var projection: ArchiveProjection
    }

    static func probeResult(durationMS: Int = 3000) -> FileProbeResult {
        FileProbeResult(
            url: URL(fileURLWithPath: "/tmp/import-fixture.m4a"),
            durationMS: durationMS,
            sourceExt: "m4a",
            fileSizeBytes: 12345,
            trackReadout: "Japanese · AAC",
            formatReadout: "M4A"
        )
    }

    static func staging(durationMS: Int = 3000) -> FileImportStaging {
        let result = probeResult(durationMS: durationMS)
        return FileImportStaging(
            probeOutcome: .ready(result, route: .audioFile),
            isProbing: false,
            picks: FileImportPicks(
                modelChoice: .haas, translateAfter: false,
                targetLang: "en", provider: .appleFast
            ),
            jobState: .staged,
            progress: nil,
            noticeTitle: nil,
            noticeBody: nil,
            phase2Running: false,
            failureReason: nil,
            fileName: "import-fixture.m4a",
            trackReadout: result.trackReadout,
            formatReadout: result.formatReadout,
            durationMS: durationMS,
            fileSizeBytes: result.fileSizeBytes,
            swapRejection: nil
        )
    }

    static func segment(_ text: String, _ t0: Int32, _ t1: Int32) -> DecodedSegment {
        DecodedSegment(text: text, t0cs: t0, t1cs: t1)
    }

    static func jaSegment(_ text: String = "こんにちは") -> DecodedSegment {
        segment(text, 50, 150)
    }

    @MainActor
    static func makeHarness(
        asr: FileImportFakeASR,
        decoder: FileImportFakeDecoder,
        durationMS: Int = 3000,
        appendFn: (@Sendable ([Sentence], Int64?, SessionMetadata) -> Int64?)? = nil,
        finalizeCompleteFn: (@MainActor (Int64, Int) -> Bool)? = nil,
        finalizeInterruptedFn: (@MainActor (Int64) -> Bool)? = nil,
        checkoutFn: (@Sendable (URL, @escaping @Sendable () -> Bool) async throws -> any FileImportASR)? = nil,
        makeDecoderFn: (@Sendable (FileProbeResult, FileRoute, URL) async throws -> any FileImportDecoding)? = nil,
        probeFn: (@Sendable (URL, Bool) async -> FileProbeOutcome)? = nil,
        resolveModelFn: (@Sendable (ASRModelChoice) -> URL?)? = nil,
        statFn: (@Sendable (URL) -> FileImportFileStat?)? = nil,
        deleteFn: (@MainActor (Int64) -> Bool)? = nil,
        archive: ArchiveStore? = nil,
        storeDegraded: Bool = false
    ) -> Harness {
        let store = archive ?? isolatedArchive()
        let projection = ArchiveProjection(store: store)
        let result = probeResult(durationMS: durationMS)
        let seams = FileImportJobSeams(
            probeFn: probeFn ?? { _, _ in .ready(result, route: .audioFile) },
            makeDecoder: makeDecoderFn ?? { _, _, _ in decoder },
            checkoutFn: checkoutFn ?? { _, _ in asr },
            resolveModel: resolveModelFn ?? { _ in URL(fileURLWithPath: "/tmp/model.gguf") },
            store: store,
            appendFn: appendFn ?? { sentences, sessionID, metadata in
                store.appendBatch(sentences: sentences, sessionID: sessionID, metadata: metadata)
            },
            statFn: statFn ?? { _ in
                FileImportFileStat(sizeBytes: 12345, modificationDate: nil, pathExtension: "m4a")
            },
            isStoreDegraded: { storeDegraded },
            finalizeCompleteFn: finalizeCompleteFn ?? { sessionID, ms in
                projection.finalize(session: sessionID, durationMS: ms, saved: false)
            },
            finalizeInterruptedFn: finalizeInterruptedFn ?? { sessionID in
                projection.finalizeInterrupted(session: sessionID)
            },
            deleteFn: deleteFn ?? { sessionID in
                projection.delete(id: sessionID)
            }
        )
        let recorder = FileImportRecorder()
        let slot = FileImportJobSlot()
        let job = FileImportJob(
            url: result.url, securityScoped: false,
            staging: staging(durationMS: durationMS), seams: seams
        )
        job.onStagingChange = { snapshot in recorder.snapshots.append(snapshot) }
        job.onTerminal = { outcome in recorder.terminals.append(outcome) }
        job.onPromptRequest = { count in recorder.prompts.append(count) }
        slot.job = job
        slot.flags = job.flags
        return Harness(job: job, recorder: recorder, slot: slot, store: store, projection: projection)
    }

    @MainActor
    static func pressAndProceed(_ harness: Harness) async {
        let picks = harness.job.staging.picks
        let preparation = await harness.job.preparePress(picks: picks, settingsTarget: "en")
        guard case let .ready(prepared) = preparation else {
            Issue.record("preflight unexpectedly refused: \(preparation)")
            return
        }
        harness.job.proceedAfterPreflight(prepared)
    }

    static func storedEntries(_ harness: Harness, id: Int64) -> [SessionEntry] {
        switch harness.store.sessionResult(id: id) {
        case let .success(.some(stored)): stored.entries
        default: []
        }
    }
}

/// A reference-boxed recorded value for tests: a `@Sendable` seam closure
/// records into it while the test reads it back afterwards. The box is an
/// ordinary class reference, so it crosses the seam boundary without any
/// ownership annotation on the parameter that carries it.
final class FileImportObservedLog<Value: Sendable>: @unchecked Sendable {
    private let storage: Mutex<Value>

    init(_ initial: Value) {
        storage = Mutex(initial)
    }

    var value: Value {
        storage.withLock { current in current }
    }

    func mutate(_ body: (inout Value) -> Void) {
        storage.withLock { current in body(&current) }
    }
}

/// The lock suites' shared construction: a ready staging snapshot, a
/// seam-driven model, and a dummy claimed bulk run for the gate tests.
enum AppModelFileImportLockFixtures {

    static func readyStaging(
        url: URL,
        provider: RetranslateEngine = .appleFast,
        translateAfter: Bool = false,
        target: String = "en"
    ) -> FileImportStaging {
        let result = FileProbeResult(
            url: url, durationMS: 3000, sourceExt: "m4a", fileSizeBytes: 12345,
            trackReadout: "Japanese · AAC", formatReadout: "M4A"
        )
        return FileImportStaging(
            probeOutcome: .ready(result, route: .audioFile),
            isProbing: false,
            picks: FileImportPicks(
                modelChoice: .haas, translateAfter: translateAfter,
                targetLang: target, provider: provider
            ),
            jobState: .staged,
            progress: nil,
            noticeTitle: nil,
            noticeBody: nil,
            phase2Running: false,
            failureReason: nil,
            fileName: url.lastPathComponent,
            trackReadout: result.trackReadout,
            formatReadout: result.formatReadout,
            durationMS: result.durationMS,
            fileSizeBytes: result.fileSizeBytes,
            swapRejection: nil
        )
    }

    /// A staging URL the scripted seams never actually read: identity is
    /// stat-seamed, so no fixture file needs to exist.
    static func tempFileURL() -> URL {
        URL(fileURLWithPath: "/tmp/mimidasu-import-lock-fixture.m4a")
    }

    /// Seam-driven import collaborators over the model's own store and
    /// projection. `checkoutCancelled` records the bulk job's cancelled
    /// flag at checkout time, pinning confirm-before-checkout ordering;
    /// `statMismatch` flips the identity stat after its first read;
    /// `claimAtCheckout` fills the bulk slot during the run.
    @MainActor
    static func testSeams(
        model: AppModel,
        checkoutCancelled: FileImportObservedLog<[Bool]>? = nil,
        statMismatch: Bool = false,
        claimAtCheckout: Bool = false,
        asrOverride: FileImportFakeASR? = nil,
        decoderOverride: FileImportFakeDecoder? = nil,
        checkoutGate: AsyncGate? = nil,
        makeDecoderFn: (@Sendable (FileProbeResult, FileRoute, URL) async throws -> any FileImportDecoding)? = nil,
        finalizeCompleteFn: (@MainActor (Int64, Int) -> Bool)? = nil,
        finalizeInterruptedFn: (@MainActor (Int64) -> Bool)? = nil
    ) -> FileImportJobSeams {
        let statCalls = Mutex(0)
        let expected = FileImportFileStat(
            sizeBytes: 12345, modificationDate: nil, pathExtension: "m4a"
        )
        let changed = FileImportFileStat(
            sizeBytes: 99999, modificationDate: nil, pathExtension: "m4a"
        )
        let asr = asrOverride ?? configuredFakeASR()
        let decoder = decoderOverride ?? FileImportFakeDecoder()
        let projection = model.archiveProjection
        let store = model.archive
        return FileImportJobSeams(
            probeFn: { url, _ in
                .ready(FileProbeResult(
                    url: url, durationMS: 3000, sourceExt: "m4a", fileSizeBytes: 12345,
                    trackReadout: "Japanese · AAC", formatReadout: "M4A"
                ), route: .audioFile)
            },
            makeDecoder: makeDecoderFn ?? { _, _, _ in decoder },
            checkoutFn: testCheckoutFn(
                model: model, asr: asr, cancelledLog: checkoutCancelled,
                gate: checkoutGate, claimAtCheckout: claimAtCheckout
            ),
            resolveModel: { _ in URL(fileURLWithPath: "/tmp/model.gguf") },
            store: store,
            appendFn: { sentences, sessionID, metadata in
                store.appendBatch(sentences: sentences, sessionID: sessionID, metadata: metadata)
            },
            statFn: { _ in
                let call = statCalls.withLock { current -> Int in
                    current += 1
                    return current
                }
                return statMismatch && call > 1 ? changed : expected
            },
            isStoreDegraded: { false },
            finalizeCompleteFn: finalizeCompleteFn ?? { sessionID, durationMS in
                projection.finalize(session: sessionID, durationMS: durationMS, saved: false)
            },
            finalizeInterruptedFn: finalizeInterruptedFn ?? { sessionID in
                projection.finalizeInterrupted(session: sessionID)
            },
            deleteFn: { sessionID in
                projection.delete(id: sessionID)
            }
        )
    }

    @MainActor
    private static func testCheckoutFn(
        model: AppModel,
        asr: FileImportFakeASR,
        cancelledLog: FileImportObservedLog<[Bool]>?,
        gate: AsyncGate?,
        claimAtCheckout: Bool
    ) -> @Sendable (URL, @escaping @Sendable () -> Bool) async throws -> any FileImportASR {
        { _, _ in
            if let gate {
                await gate.wait()
            }
            if let cancelledLog {
                let cancelled = await MainActor.run {
                    model.archiveTranslationJob.isCancelled
                }
                cancelledLog.mutate { current in current.append(cancelled) }
            }
            if claimAtCheckout {
                await MainActor.run {
                    _ = model.archiveTranslationJob.claim(ArchiveTranslationJob.Request(
                        sessionID: 99, lang: "en", engine: .appleFast,
                        sentences: [makeSentence()], translated: [], scope: .missing
                    ))
                }
            }
            return asr
        }
    }

    private static func configuredFakeASR() -> FileImportFakeASR {
        let asr = FileImportFakeASR()
        asr.configure { state in
            state.spans = [(startS: 0, endS: 2)]
            state.decodeResults = [.success([FileImportJobFixtures.jaSegment()])]
        }
        return asr
    }

    @MainActor
    static func stagedModel(
        url: URL,
        suite: String = "test.AppModelFileImportLock.staged",
        provider: RetranslateEngine = .appleFast,
        translateAfter: Bool = false
    ) -> AppModel {
        let model = makeIdleModel(suite: suite, archive: isolatedArchive())
        model.phase = .idle
        model.importStaging = readyStaging(
            url: url, provider: provider, translateAfter: translateAfter
        )
        model.importStagedURL = url
        return model
    }

    @MainActor
    static func claimDummyBulkRun(model: AppModel) {
        let request = ArchiveTranslationJob.Request(
            sessionID: 99, lang: "en", engine: .appleFast,
            sentences: [makeSentence()], translated: [], scope: .missing
        )
        #expect(model.archiveTranslationJob.claim(request))
    }
}

extension Result {
    var successValue: Success? {
        switch self {
        case let .success(value): value
        case .failure: nil
        }
    }
}
