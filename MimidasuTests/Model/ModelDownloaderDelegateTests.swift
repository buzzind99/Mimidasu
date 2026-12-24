import Foundation
@testable import Mimidasu
import Testing

@MainActor
@Suite("ModelDownloader delegate callbacks", Tier2Trait())
struct ModelDownloaderDelegateTests {

    private let temporary: TemporaryDirectory

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-download-delegate")
    }

    // MARK: - Helpers

    private func makeDownloadTask() throws -> URLSessionDownloadTask {
        let url = try #require(URL(string: "https://example.invalid/mimidasu-test.gguf"))
        return URLSession.shared.downloadTask(with: url)
    }

    private func makeDownloader(
        artifact: ASRModelArtifact,
        epoch: UUID = UUID(),
        mode: ModelDownloaderMode,
        store: ModelVerifier.VerdictStore
    ) -> ModelDownloader {
        ModelDownloader(
            choice: .haas,
            artifact: artifact,
            epoch: epoch,
            mode: mode,
            verdictStore: store,
            makeSession: { _ in URLSession(configuration: .ephemeral) },
            makeTask: { _ in nil }
        )
    }

    private func attachRecorder(to downloader: ModelDownloader) -> ModelEventRecorder {
        let recorder = ModelEventRecorder()
        downloader.onEvent = { event in
            recorder.record(event)
        }
        return recorder
    }

    private func key(for url: URL, pin: String) throws -> ModelVerifier.CacheKey {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try ModelVerifier.CacheKey(
            pin: pin,
            path: url.path,
            size: #require(attributes[.size] as? Int64),
            modified: #require(attributes[.modificationDate] as? Date)
        )
    }
}

extension ModelDownloaderDelegateTests {

    // MARK: - didWriteData

    @Test("didWriteData publishes zero progress, a nil total, and an epoch-tagged event for an unknown total")
    func didWriteDataPublishesZeroProgressForUnknownTotal() async throws {
        let artifact = makeTinyArtifact(pinning: Data("artifact".utf8))
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch,
            mode: .fresh(destination: temporary.fileURL("zero.gguf")),
            store: makeVerdictStore(in: temporary)
        )
        let recorder = attachRecorder(to: downloader)
        let task = try makeDownloadTask()

        downloader.urlSession(
            .shared, downloadTask: task,
            didWriteData: 100, totalBytesWritten: 300, totalBytesExpectedToWrite: 0
        )

        let expectedEvent = ModelDownloaderEvent.downloading(
            epoch: epoch, progress: 0, bytes: 300, total: nil
        )
        let expectedState = ModelDownloader.State.downloading(progress: 0, bytes: 300, total: nil)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloader.state == expectedState && recorder.events == [expectedEvent]
            }
        )
    }

    @Test("didWriteData throttles a sub-0.5% progress delta within the publish interval")
    func didWriteDataThrottlesSmallDeltas() async throws {
        let artifact = makeTinyArtifact(pinning: Data("artifact".utf8))
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch,
            mode: .fresh(destination: temporary.fileURL("throttle.gguf")),
            store: makeVerdictStore(in: temporary)
        )
        let recorder = attachRecorder(to: downloader)
        let task = try makeDownloadTask()

        // First callback always publishes (0.25 ≥ the delta threshold from
        // the -1 seed); the second (0.251, +0.1%) is throttled.
        downloader.urlSession(
            .shared, downloadTask: task,
            didWriteData: 250, totalBytesWritten: 250, totalBytesExpectedToWrite: 1000
        )
        downloader.urlSession(
            .shared, downloadTask: task,
            didWriteData: 1, totalBytesWritten: 251, totalBytesExpectedToWrite: 1000
        )

        let firstState = ModelDownloader.State.downloading(progress: 0.25, bytes: 250, total: 1000)
        #expect(await pollUntil(timeout: resultTimeout) { downloader.state == firstState })
        await flushObservations()

        let firstEvent = ModelDownloaderEvent.downloading(
            epoch: epoch, progress: 0.25, bytes: 250, total: 1000
        )
        #expect(recorder.events == [firstEvent], "the sub-threshold delta within the interval is throttled")
        #expect(downloader.state == firstState)
    }

    @Test("didWriteData republishes after the publish interval despite a sub-threshold delta")
    func didWriteDataRepublishesAfterPublishInterval() async throws {
        let artifact = makeTinyArtifact(pinning: Data("artifact".utf8))
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch,
            mode: .fresh(destination: temporary.fileURL("interval.gguf")),
            store: makeVerdictStore(in: temporary)
        )
        let recorder = attachRecorder(to: downloader)
        let task = try makeDownloadTask()

        downloader.urlSession(
            .shared, downloadTask: task,
            didWriteData: 250, totalBytesWritten: 250, totalBytesExpectedToWrite: 1000
        )
        #expect(
            await pollUntil(timeout: resultTimeout) {
                recorder.events.count == 1
            },
            "the first publish seeds the interval clock"
        )

        try await Task.sleep(for: .milliseconds(200))
        // Same +0.1% delta as the throttle test, but past the 100 ms publish
        // interval, so the time arm (not the delta arm) republishes.
        downloader.urlSession(
            .shared, downloadTask: task,
            didWriteData: 1, totalBytesWritten: 251, totalBytesExpectedToWrite: 1000
        )

        let secondEvent = ModelDownloaderEvent.downloading(
            epoch: epoch, progress: 0.251, bytes: 251, total: 1000
        )
        let secondState = ModelDownloader.State.downloading(progress: 0.251, bytes: 251, total: 1000)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                recorder.events.last == secondEvent && downloader.state == secondState
            }
        )
        #expect(recorder.events.count == 2)
    }

    // MARK: - didFinishDownloadingTo: fresh mode

    @Test("a fresh completion verifies, creates the parent, moves to the destination, records the verdict, and emits done")
    func freshCompletionSucceeds() async throws {
        let data = Data("fresh-model-bytes".utf8)
        let fileName = "fresh-\(UUID().uuidString).gguf"
        let artifact = makeTinyArtifact(pinning: data, fileName: fileName)
        let destination = temporary.fileURL("fresh-parent").appendingPathComponent(fileName)
        let tempFile = try temporary.write(data, named: "fresh-temp.gguf")
        let store = makeVerdictStore(in: temporary)
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch, mode: .fresh(destination: destination), store: store
        )
        let recorder = attachRecorder(to: downloader)
        let task = try makeDownloadTask()

        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let doneEvent = ModelDownloaderEvent.done(epoch: epoch, destination: destination)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloader.state == .done(destination) && recorder.events == [doneEvent]
            }
        )
        #expect(FileManager.default.fileExists(atPath: destination.path))
        let stored = try Data(contentsOf: destination)
        #expect(stored == data)
        #expect(!FileManager.default.fileExists(atPath: tempFile.path), "the temp file is consumed by the move")

        let destinationKey = try key(for: destination, pin: artifact.pinnedSHA256)
        #expect(store.contains(destinationKey), "the destination verdict is recorded with the artifact pin")
        #expect(
            ModelVerifier.VerdictStore(url: store.url).contains(destinationKey),
            "the recorded verdict is persisted for the next launch"
        )
        #expect(store.isVerified(destination, for: artifact), "the hot verdict answers without a re-hash")
    }

    @Test("a fresh completion replaces an existing destination only at move time")
    func freshCompletionReplacesExistingDestination() async throws {
        let data = Data("replacement-bytes".utf8)
        let artifact = makeTinyArtifact(pinning: data, fileName: "replace.gguf")
        let destination = try temporary.write(Data("old-bytes".utf8), named: "replace.gguf")
        let tempFile = try temporary.write(data, named: "replace-temp.gguf")
        let store = makeVerdictStore(in: temporary)
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch, mode: .fresh(destination: destination), store: store
        )
        let recorder = attachRecorder(to: downloader)

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let doneEvent = ModelDownloaderEvent.done(epoch: epoch, destination: destination)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                recorder.events == [doneEvent]
            }
        )
        let stored = try Data(contentsOf: destination)
        #expect(stored == data)
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
    }

    @Test("a fresh digest mismatch removes the temp file, leaves the destination untouched, and emits failed")
    func freshCompletionDigestMismatch() async throws {
        let oldData = Data("old-destination-bytes".utf8)
        let artifact = makeTinyArtifact(pinning: Data("expected-bytes".utf8), fileName: "mismatch.gguf")
        let destination = try temporary.write(oldData, named: "mismatch.gguf")
        let tempFile = try temporary.write(Data("wrong-bytes".utf8), named: "mismatch-temp.gguf")
        let store = makeVerdictStore(in: temporary)
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch, mode: .fresh(destination: destination), store: store
        )
        let recorder = attachRecorder(to: downloader)
        let mismatch = ModelVerifier.VerificationError(
            message: ModelVerifier.checksumMismatchMessage, isDigestMismatch: true
        )
        let expectedMessage = ModelDownloader.verificationFailureMessage(mismatch)

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let failedEvent = ModelDownloaderEvent.failed(epoch: epoch, message: expectedMessage)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloader.state == .failed(expectedMessage) && recorder.events == [failedEvent]
            }
        )
        #expect(!FileManager.default.fileExists(atPath: tempFile.path), "the unverified temp file is removed")
        let stored = try Data(contentsOf: destination)
        #expect(stored == oldData, "a failed verification never touches the destination")
        let destinationKey = try key(for: destination, pin: artifact.pinnedSHA256)
        #expect(!store.contains(destinationKey))
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "no verdict is persisted")
    }

    @Test("a fresh move failure removes the temp file and emits a verification failure message")
    func freshCompletionMoveFailure() async throws {
        let data = Data("good-bytes".utf8)
        let artifact = makeTinyArtifact(pinning: data, fileName: "blocked.gguf")
        let blocker = try temporary.write(Data("blocker".utf8), named: "blocker")
        let destination = blocker.appendingPathComponent("nested").appendingPathComponent("blocked.gguf")
        let tempFile = try temporary.write(data, named: "blocked-temp.gguf")
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch,
            mode: .fresh(destination: destination),
            store: makeVerdictStore(in: temporary)
        )
        let recorder = attachRecorder(to: downloader)

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let sawFailure = await pollUntil(timeout: resultTimeout) {
            recorder.events.contains { event in
                if case let .failed(eventEpoch, message) = event {
                    return eventEpoch == epoch && message.hasPrefix("Verification failed: ")
                }
                return false
            }
        }
        #expect(sawFailure)
        if case let .failed(message) = downloader.state {
            #expect(message.hasPrefix("Verification failed: "))
        } else {
            Issue.record("expected a failed state after a move failure, got \(downloader.state)")
        }
        #expect(!FileManager.default.fileExists(atPath: tempFile.path), "the temp file is removed on move failure")
        #expect(FileManager.default.fileExists(atPath: blocker.path), "the unrelated blocker file is untouched")
    }

    // MARK: - didFinishDownloadingTo: update mode

    @Test("an update completion verifies and stages the bytes without touching the models directory or recording a destination verdict")
    func updateCompletionStagesOnly() async throws {
        let data = Data("staged-model-bytes".utf8)
        let fileName = "update-\(UUID().uuidString).gguf"
        let artifact = makeTinyArtifact(pinning: data, fileName: fileName)
        let stagingParent = temporary.fileURL("model-staging")
        let stagingURL = stagingParent.appendingPathComponent("\(UUID().uuidString).gguf")
        let canonical = ModelLocator.downloadedURL(for: artifact)
        let tempFile = try temporary.write(data, named: "update-temp.gguf")
        let store = makeVerdictStore(in: temporary)
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch, mode: .update(stagingURL: stagingURL), store: store
        )
        let recorder = attachRecorder(to: downloader)

        #expect(!FileManager.default.fileExists(atPath: canonical.path), "precondition: no canonical file")

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let stagedEvent = ModelDownloaderEvent.staged(epoch: epoch, stagingURL: stagingURL)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloader.state == .done(stagingURL) && recorder.events == [stagedEvent]
            }
        )
        #expect(FileManager.default.fileExists(atPath: stagingURL.path), "the verified bytes sit at the epoch staging URL")
        let staged = try Data(contentsOf: stagingURL)
        #expect(staged == data)
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        #expect(!FileManager.default.fileExists(atPath: canonical.path), "update mode never moves into modelsDirectory")
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "update mode records no verdict at all")
        #expect(recorder.events.allSatisfy { event in
            if case .staged = event {
                return true
            }
            return false
        })
    }

    @Test("an update digest mismatch removes the temp file and leaves staging and canonical paths untouched")
    func updateCompletionDigestMismatch() async throws {
        let fileName = "update-mismatch-\(UUID().uuidString).gguf"
        let artifact = makeTinyArtifact(pinning: Data("expected-update".utf8), fileName: fileName)
        let stagingURL = temporary.fileURL("model-staging").appendingPathComponent("epoch.gguf")
        try FileManager.default.createDirectory(
            at: stagingURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let existingStaging = Data("preexisting-stage".utf8)
        try existingStaging.write(to: stagingURL)
        let tempFile = try temporary.write(Data("wrong-update".utf8), named: "update-bad-temp.gguf")
        let store = makeVerdictStore(in: temporary)
        let canonical = ModelLocator.downloadedURL(for: artifact)
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch, mode: .update(stagingURL: stagingURL), store: store
        )
        let recorder = attachRecorder(to: downloader)
        let mismatch = ModelVerifier.VerificationError(
            message: ModelVerifier.checksumMismatchMessage, isDigestMismatch: true
        )
        let expectedMessage = ModelDownloader.verificationFailureMessage(mismatch)

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let failedEvent = ModelDownloaderEvent.failed(epoch: epoch, message: expectedMessage)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloader.state == .failed(expectedMessage) && recorder.events == [failedEvent]
            }
        )
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        let staging = try Data(contentsOf: stagingURL)
        #expect(staging == existingStaging, "verification failure leaves the staging path untouched")
        #expect(!FileManager.default.fileExists(atPath: canonical.path))
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "no verdict is recorded for a bad update file")
    }

    @Test("an update move failure removes the temp file and emits a verification failure message")
    func updateCompletionMoveFailure() async throws {
        let data = Data("good-update-bytes".utf8)
        let artifact = makeTinyArtifact(pinning: data, fileName: "update-blocked.gguf")
        let blocker = try temporary.write(Data("blocker".utf8), named: "update-blocker")
        let stagingURL = blocker.appendingPathComponent("nested").appendingPathComponent("stage.gguf")
        let tempFile = try temporary.write(data, named: "update-blocked-temp.gguf")
        let store = makeVerdictStore(in: temporary)
        let canonical = ModelLocator.downloadedURL(for: artifact)
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch, mode: .update(stagingURL: stagingURL), store: store
        )
        let recorder = attachRecorder(to: downloader)

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFile)

        let sawFailure = await pollUntil(timeout: resultTimeout) {
            recorder.events.contains { event in
                if case let .failed(eventEpoch, message) = event {
                    return eventEpoch == epoch && message.hasPrefix("Verification failed: ")
                }
                return false
            }
        }
        #expect(sawFailure)
        if case let .failed(message) = downloader.state {
            #expect(message.hasPrefix("Verification failed: "))
        } else {
            Issue.record("expected a failed state after a staging move failure, got \(downloader.state)")
        }
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        #expect(!FileManager.default.fileExists(atPath: canonical.path))
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    // MARK: - didCompleteWithError

    @Test("a transport failure emits an epoch-tagged failed event with the download failure message")
    func didCompleteWithErrorPublishesFailure() async throws {
        let artifact = makeTinyArtifact(pinning: Data("artifact".utf8))
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch,
            mode: .fresh(destination: temporary.fileURL("transport.gguf")),
            store: makeVerdictStore(in: temporary)
        )
        let recorder = attachRecorder(to: downloader)
        let error = NSError(
            domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "offline"]
        )
        let expectedMessage = ModelDownloader.downloadFailureMessage(error)

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, task: task, didCompleteWithError: error)

        let failedEvent = ModelDownloaderEvent.failed(epoch: epoch, message: expectedMessage)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloader.state == .failed(expectedMessage) && recorder.events == [failedEvent]
            }
        )
    }

    struct CompletionRow: Sendable {
        let summary: String
        let isCancelled: Bool
    }

    @Test("didCompleteWithError without a real failure stays idle and emits nothing", arguments: [
        CompletionRow(summary: "nil error: success is handled by didFinishDownloadingTo", isCancelled: false),
        CompletionRow(summary: "cancelled error: cancel() already published idle", isCancelled: true)
    ])
    func didCompleteWithoutFailureStaysIdle(row: CompletionRow) async throws {
        let artifact = makeTinyArtifact(pinning: Data("artifact".utf8))
        let epoch = UUID()
        let downloader = makeDownloader(
            artifact: artifact, epoch: epoch,
            mode: .fresh(destination: temporary.fileURL("completion.gguf")),
            store: makeVerdictStore(in: temporary)
        )
        let recorder = attachRecorder(to: downloader)
        let error: Error? = row.isCancelled
            ? NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            : nil

        let task = try makeDownloadTask()
        downloader.urlSession(.shared, task: task, didCompleteWithError: error)
        await flushObservations()

        #expect(downloader.state == .idle, "\(row.summary)")
        #expect(recorder.events.isEmpty, "\(row.summary)")
    }

    // MARK: - per-epoch independence

    @Test("two downloader instances keep independent epochs, events, and state")
    func perEpochIndependence() async throws {
        let dataA = Data("instance-a-bytes".utf8)
        let dataB = Data("instance-b-bytes".utf8)
        let artifactA = makeTinyArtifact(pinning: dataA, fileName: "two-a.gguf")
        let artifactB = makeTinyArtifact(pinning: dataB, fileName: "two-b.gguf")
        let destinationA = temporary.fileURL("two-a-destination").appendingPathComponent("two-a.gguf")
        let destinationB = temporary.fileURL("two-b-destination").appendingPathComponent("two-b.gguf")
        let epochA = UUID()
        let epochB = UUID()
        let store = makeVerdictStore(in: temporary)
        let downloaderA = makeDownloader(
            artifact: artifactA, epoch: epochA, mode: .fresh(destination: destinationA), store: store
        )
        let downloaderB = makeDownloader(
            artifact: artifactB, epoch: epochB, mode: .fresh(destination: destinationB), store: store
        )
        let recorderA = attachRecorder(to: downloaderA)
        let recorderB = attachRecorder(to: downloaderB)
        let task = try makeDownloadTask()

        downloaderA.urlSession(
            .shared, downloadTask: task,
            didWriteData: 100, totalBytesWritten: 100, totalBytesExpectedToWrite: 1000
        )
        downloaderB.urlSession(
            .shared, downloadTask: task,
            didWriteData: 500, totalBytesWritten: 500, totalBytesExpectedToWrite: 1000
        )
        let eventA = ModelDownloaderEvent.downloading(epoch: epochA, progress: 0.1, bytes: 100, total: 1000)
        let eventB = ModelDownloaderEvent.downloading(epoch: epochB, progress: 0.5, bytes: 500, total: 1000)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                recorderA.events == [eventA] && recorderB.events == [eventB]
            }
        )

        // Cancelling B never mutates A or feeds B resume data anywhere.
        downloaderB.cancel()
        #expect(downloaderB.state == .idle)
        #expect(downloaderA.state == .downloading(progress: 0.1, bytes: 100, total: 1000))

        let tempFileA = try temporary.write(dataA, named: "two-temp-a.gguf")
        downloaderA.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: tempFileA)

        let doneA = ModelDownloaderEvent.done(epoch: epochA, destination: destinationA)
        #expect(
            await pollUntil(timeout: resultTimeout) {
                downloaderA.state == .done(destinationA) && recorderA.events == [eventA, doneA]
            }
        )
        #expect(downloaderB.state == .idle)
        #expect(recorderB.events == [eventB], "B's events all carry B's epoch and nothing else")
        #expect(recorderA.events.allSatisfy { event in
            switch event {
            case let .downloading(epoch, _, _, _): epoch == epochA
            case let .done(epoch, _): epoch == epochA
            case let .staged(epoch, _): epoch == epochA
            case let .failed(epoch, _): epoch == epochA
            }
        })
        #expect(!FileManager.default.fileExists(atPath: destinationB.path))
    }
}

/// Records events delivered on the main actor by a downloader.
@MainActor
private final class ModelEventRecorder {
    private(set) var events: [ModelDownloaderEvent] = []

    func record(_ event: ModelDownloaderEvent) {
        events.append(event)
    }
}
