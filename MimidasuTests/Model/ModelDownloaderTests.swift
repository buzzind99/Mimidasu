import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// Tests `ModelDownloader`'s per-epoch lifecycle over injected transports —
/// a temp destination plus a no-op or suspended task factory, so nothing
/// touches the network or the real installed model. The downloader is
/// single-use, never inspects an existing destination on the main actor, and
/// emits no failure on cancel. Delegate-callback behavior (progress,
/// verification, staging, completion) lives in `ModelDownloaderDelegateTests`.
@MainActor
@Suite("ModelDownloader", Tier2Trait())
struct ModelDownloaderTests {

    private let temporary: TemporaryDirectory

    init() throws {
        temporary = try TemporaryDirectory(prefix: "mimidasu-download")
    }

    // MARK: - Helpers

    /// A transport whose task factory never starts network work.
    private func makeOfflineTransport(
        artifact: ASRModelArtifact = ASRModelChoice.lite.currentArtifact,
        choice: ASRModelChoice = .lite,
        epoch: UUID = UUID(),
        mode: ModelDownloaderMode,
        verdictStore: ModelVerifier.VerdictStore,
        makeTask: @escaping (URLSession) -> URLSessionDownloadTask? = { _ in nil }
    ) -> ModelDownloader {
        ModelDownloader(
            choice: choice,
            artifact: artifact,
            epoch: epoch,
            mode: mode,
            verdictStore: verdictStore,
            makeSession: { _ in URLSession(configuration: .ephemeral) },
            makeTask: makeTask
        )
    }

    // MARK: - configuration

    @Test("init exposes its artifact, choice, epoch, mode, and idle state")
    func initExposesConfiguration() {
        let destination = temporary.fileURL("derived.gguf")
        let updateStaging = temporary.fileURL("staging.gguf")
        let mode = ModelDownloaderMode.fresh(destination: destination)
        let epoch = UUID()
        let downloader = makeOfflineTransport(
            artifact: .haasV10,
            choice: .haas,
            epoch: epoch,
            mode: mode,
            verdictStore: makeVerdictStore(in: temporary)
        )

        #expect(downloader.artifact == .haasV10)
        #expect(downloader.choice == .haas)
        #expect(downloader.epoch == epoch)
        #expect(downloader.mode == mode)
        #expect(downloader.state == .idle)
        #expect(downloader.onEvent == nil)

        let updateMode = ModelDownloaderMode.update(stagingURL: updateStaging)
        #expect(updateMode == .update(stagingURL: updateStaging))
        #expect(updateMode != mode)

        let event = ModelDownloaderEvent.downloading(epoch: epoch, progress: 0.5, bytes: 5, total: 10)
        #expect(event == .downloading(epoch: epoch, progress: 0.5, bytes: 5, total: 10))
        #expect(event != .downloading(epoch: UUID(), progress: 0.5, bytes: 5, total: 10))
        #expect(ModelDownloaderEvent.done(epoch: epoch, destination: destination) != .staged(epoch: epoch, stagingURL: destination))
    }

    // MARK: - cancel

    @Test("cancel while idle is a no-op that republishes nothing")
    func cancelWhileIdle() async {
        let downloader = makeOfflineTransport(
            mode: .fresh(destination: temporary.fileURL("idle.gguf")),
            verdictStore: makeVerdictStore(in: temporary)
        )
        let emissions = ObservedValuesRecorder(read: { downloader.state })

        downloader.cancel()
        downloader.cancel()
        await emissions.settle()

        #expect(emissions.values.isEmpty, "idle cancel must not republish .idle")
        #expect(downloader.state == .idle)
    }

    @Test("cancel while a suspended task is in flight returns to idle without any failure event")
    func cancelWhileTaskInFlight() async throws {
        let url = try #require(URL(string: "https://example.invalid/mimidasu-test.gguf"))
        let downloader = ModelDownloader(
            choice: .haas,
            artifact: .haasV15,
            epoch: UUID(),
            mode: .fresh(destination: temporary.fileURL("in-flight.gguf")),
            verdictStore: makeVerdictStore(in: temporary),
            makeSession: { _ in URLSession(configuration: .ephemeral) },
            makeTask: { session in
                let task = session.downloadTask(with: url)
                // Suspend twice: start()'s resume() consumes one suspension,
                // leaving the task suspended so no network ever starts.
                task.suspend()
                task.suspend()
                return task
            }
        )
        let events = Mutex<[ModelDownloaderEvent]>([])
        downloader.onEvent = { event in
            events.withLock { recorded in recorded.append(event) }
        }

        downloader.start()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                if case .downloading = downloader.state {
                    return true
                }
                return false
            }
        )
        downloader.cancel()
        #expect(await pollUntil(timeout: resultTimeout) { downloader.state == .idle })
        await flushObservations()

        #expect(downloader.state == .idle)
        #expect(events.withLock { recorded in recorded.isEmpty }, "cancel emits nothing and the cancelled completion is ignored")
    }

    // MARK: - start

    @Test("start moves straight to downloading without inspecting, hashing, or removing the destination")
    func startDoesNotInspectDestination() throws {
        let existingData = Data("corrupt-existing-destination".utf8)
        let destination = try temporary.write(existingData, named: "existing.gguf")
        let store = makeVerdictStore(in: temporary)
        let createdTasks = Mutex(0)
        let events = Mutex<[ModelDownloaderEvent]>([])
        let downloader = makeOfflineTransport(
            mode: .fresh(destination: destination),
            verdictStore: store,
            makeTask: { _ in
                createdTasks.withLock { count in count += 1 }
                return nil
            }
        )
        downloader.onEvent = { event in
            events.withLock { recorded in recorded.append(event) }
        }

        downloader.start()

        #expect(downloader.state == .downloading(progress: 0, bytes: 0, total: nil))
        #expect(createdTasks.withLock { count in count } == 1)
        #expect(FileManager.default.fileExists(atPath: destination.path), "start never removes an existing destination")
        let stored = try Data(contentsOf: destination)
        #expect(stored == existingData)
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "start records no verdict")
        #expect(events.withLock { recorded in recorded.isEmpty })
    }

    @Test("a second start and a start after cancel are no-ops")
    func secondStartIsANoOp() {
        let createdTasks = Mutex(0)
        let downloader = makeOfflineTransport(
            mode: .fresh(destination: temporary.fileURL("single-use.gguf")),
            verdictStore: makeVerdictStore(in: temporary),
            makeTask: { _ in
                createdTasks.withLock { count in count += 1 }
                return nil
            }
        )

        downloader.start()
        let firstState = downloader.state
        downloader.start()

        #expect(downloader.state == firstState)
        #expect(createdTasks.withLock { count in count } == 1)

        downloader.cancel()
        #expect(downloader.state == .idle)
        downloader.start()

        #expect(downloader.state == .idle, "a cancelled instance is never restarted")
        #expect(createdTasks.withLock { count in count } == 1)
    }

    @Test("the default session factory runs start() over a real session without a transfer")
    func defaultSessionFactoryRunsStartWithoutNetwork() {
        let downloader = ModelDownloader(
            choice: .lite,
            artifact: ASRModelChoice.lite.currentArtifact,
            epoch: UUID(),
            mode: .fresh(destination: temporary.fileURL("default-session.gguf")),
            verdictStore: makeVerdictStore(in: temporary),
            makeTask: { _ in nil }
        )

        downloader.start()

        #expect(downloader.state == .downloading(progress: 0, bytes: 0, total: nil))

        // The session strongly retains its delegate, and with a nil task
        // no terminal state ever triggers invalidation — cancel breaks the
        // cycle so the pair does not leak for the rest of the process.
        downloader.cancel()
        #expect(downloader.state == .idle)
    }

    @Test("the default task factory requests the artifact's download URL")
    func defaultTaskFactoryRequestsArtifactURL() async {
        RecordingURLProtocol.requestedURLs.withLock { urls in urls.removeAll() }
        let artifact = ASRModelArtifact.haasV15
        let downloader = ModelDownloader(
            choice: .haas,
            artifact: artifact,
            epoch: UUID(),
            mode: .fresh(destination: temporary.fileURL("default-task.gguf")),
            verdictStore: makeVerdictStore(in: temporary),
            makeSession: { delegate in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [RecordingURLProtocol.self]
                return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            }
        )

        downloader.start()
        #expect(
            await pollUntil(timeout: resultTimeout) {
                RecordingURLProtocol.requestedURLs.withLock { urls in
                    urls.contains(artifact.downloadURL)
                }
            },
            "the default transfer task is built from the artifact download URL"
        )
        downloader.cancel()
    }

    // MARK: - failure copy

    @Test("failure message helpers keep their existing user-facing copy")
    func failureMessageCopy() {
        let verification = ModelVerifier.VerificationError(message: "bad digest")
        #expect(ModelDownloader.verificationFailureMessage(verification) == "Verification failed: bad digest")

        let transport = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "offline"]
        )
        #expect(
            ModelDownloader.downloadFailureMessage(transport)
                == "Download failed: offline. Retry, or drop the GGUF into "
                + "\(ModelLocator.modelsDirectory.path) manually."
        )
    }
}

/// A URLProtocol that records the requested URL and fails the transfer
/// without any network access.
private final class RecordingURLProtocol: URLProtocol {
    static let requestedURLs = Mutex<[URL]>([])

    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        if let url = request.url {
            Self.requestedURLs.withLock { urls in urls.append(url) }
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
