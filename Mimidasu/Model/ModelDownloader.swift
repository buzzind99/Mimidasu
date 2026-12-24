import Foundation
import Observation

/// Which artifact-bound transfer a downloader performs:
/// - fresh: verify the downloaded bytes, move them to the canonical
///   destination, and record the destination's pin-aware verdict.
/// - update: verify the downloaded bytes and move them to an epoch-unique
///   app-owned staging file only; nothing touches the models directory and no
///   destination verdict is recorded.
enum ModelDownloaderMode: Equatable, Sendable {
    case fresh(destination: URL)
    case update(stagingURL: URL)
}

/// Every observable step of a transfer, tagged with the epoch that owns it so
/// stale callbacks from a cancelled or replaced instance can be rejected.
enum ModelDownloaderEvent: Equatable, Sendable {
    case downloading(epoch: UUID, progress: Double, bytes: Int64, total: Int64?)
    case done(epoch: UUID, destination: URL)
    case staged(epoch: UUID, stagingURL: URL)
    case failed(epoch: UUID, message: String)
}

/// One epoch of one artifact download: progress, SHA-256 verification against
/// the artifact's own pin, and placement of the verified bytes. A fresh
/// instance (and fresh URLSession) is created per epoch and never reused, so
/// no resume data or cancelled-session completion can cross into a later
/// attempt.
///
/// Main-actor isolated: all state mutation happens on the main actor. The
/// URLSession delegate entry points are `nonisolated` (the session invokes
/// them on its delegate queue) and hop via `Task { @MainActor in }`. The
/// delegate performs verification and the destination move off-main before
/// returning, because the temp file disappears once the callback returns.
/// `start()` never hashes or even inspects an existing destination: callers
/// preflight canonical destinations off-main with `ModelDestinationPreparer`.
@Observable
@MainActor
final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    enum State: Equatable, Sendable {
        case idle
        case downloading(progress: Double, bytes: Int64, total: Int64?)
        /// Carries the installed location: the canonical destination for a
        /// fresh transfer, or the staging file for an update transfer.
        case done(URL)
        case failed(String)
    }

    /// Mutated only on the main actor (delegate callbacks hop via Task).
    private(set) var state: State = .idle

    /// The artifact whose URL and SHA-256 pin this downloader works against.
    let artifact: ASRModelArtifact
    /// The choice the artifact belongs to.
    let choice: ASRModelChoice
    /// The epoch every emitted event carries.
    let epoch: UUID
    /// Where the verified bytes are placed.
    let mode: ModelDownloaderMode

    /// Called on the main actor for throttled progress, terminal done/staged,
    /// and failures.
    var onEvent: ((ModelDownloaderEvent) -> Void)?

    /// User-facing copy for a downloaded file that failed verification or
    /// could not be placed.
    nonisolated static func verificationFailureMessage(_ error: Error) -> String {
        "Verification failed: \(error.localizedDescription)"
    }

    /// User-facing copy for a transfer that failed outright.
    nonisolated static func downloadFailureMessage(_ error: Error) -> String {
        "Download failed: \(error.localizedDescription). Retry, or drop the GGUF into "
            + "\(ModelLocator.modelsDirectory.path) manually."
    }

    /// Positive-verdict cache consulted when a verified file is placed at its
    /// destination; injectable so tests never touch the production cache.
    private let verdictStore: ModelVerifier.VerdictStore
    private let makeSession: (URLSessionDownloadDelegate) -> URLSession
    private let makeTask: (URLSession) -> URLSessionDownloadTask?

    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var hasStarted = false

    init(
        choice: ASRModelChoice,
        artifact: ASRModelArtifact,
        epoch: UUID,
        mode: ModelDownloaderMode,
        verdictStore: ModelVerifier.VerdictStore = .shared,
        makeSession: @escaping (URLSessionDownloadDelegate) -> URLSession = { delegate in
            URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        },
        makeTask: ((URLSession) -> URLSessionDownloadTask?)? = nil
    ) {
        self.choice = choice
        self.artifact = artifact
        self.epoch = epoch
        self.mode = mode
        self.verdictStore = verdictStore
        self.makeSession = makeSession
        self.makeTask = makeTask ?? { session in
            session.downloadTask(with: artifact.downloadURL)
        }
        super.init()
    }

    /// Progress-publish throttle (main-actor confined): republish only on a
    /// ≥0.5% progress delta or ≥100 ms since the last publish — the delegate
    /// fires many times per second for a multi-hundred-MB download. Terminal
    /// states always publish.
    private static let progressDeltaThreshold = 0.005
    private static let progressIntervalThreshold: TimeInterval = 0.1
    private var lastPublishedProgress: Double = -1
    private var lastPublishDate: Date?

    /// Begins the transfer on the main actor. This instance is single-use: a
    /// transfer already started (or finished/cancelled) is never restarted,
    /// and no existing destination is inspected, hashed, or removed here.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        lastPublishedProgress = -1
        lastPublishDate = nil
        state = .downloading(progress: 0, bytes: 0, total: nil)
        let session = makeSession(self)
        self.session = session
        task = makeTask(session)
        task?.resume()
    }

    /// Cancels the transfer and invalidates the session. Resume data is
    /// discarded by design: a retry always uses a fresh epoch instance.
    func cancel() {
        task?.cancel()
        task = nil
        invalidateSession()
        if state != .idle {
            state = .idle
        }
    }

    /// The session strongly retains its delegate; invalidate to break the
    /// cycle once the download reaches a terminal state.
    private func invalidateSession() {
        session?.finishTasksAndInvalidate()
        session = nil
    }

    // MARK: - Main-actor completion handling

    private enum Completion: Sendable {
        case fresh(URL)
        case update(URL)
        case failure(String)
    }

    private func finish(_ completion: Completion) {
        task = nil
        invalidateSession()
        switch completion {
        case let .fresh(destination):
            state = .done(destination)
            onEvent?(.done(epoch: epoch, destination: destination))
        case let .update(stagingURL):
            state = .done(stagingURL)
            onEvent?(.staged(epoch: epoch, stagingURL: stagingURL))
        case let .failure(message):
            state = .failed(message)
            onEvent?(.failed(epoch: epoch, message: message))
        }
    }

    private func handleWrite(
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let progress = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0
        let now = Date()
        let enoughDelta = progress - lastPublishedProgress >= Self.progressDeltaThreshold
        let enoughTime = lastPublishDate.map { date in
            now.timeIntervalSince(date) >= Self.progressIntervalThreshold
        } ?? true
        guard enoughDelta || enoughTime else { return }
        lastPublishedProgress = progress
        lastPublishDate = now
        let total: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        state = .downloading(progress: progress, bytes: totalBytesWritten, total: total)
        onEvent?(.downloading(
            epoch: epoch, progress: progress, bytes: totalBytesWritten, total: total
        ))
    }

    private func handleCompletion(errorMessage: String?, isCancelled: Bool) {
        task = nil
        invalidateSession()
        guard let errorMessage else { return } // success handled by didFinishDownloadingTo
        if isCancelled { return }
        state = .failed(errorMessage)
        onEvent?(.failed(epoch: epoch, message: errorMessage))
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        Task { @MainActor in
            self.handleWrite(
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // The temp file is deleted once this delegate method returns, so
        // verification and the move happen synchronously here. Nothing has
        // been placed yet when verification fails: the destination and
        // staging paths are untouched until the bytes match the pin.
        let fm = FileManager.default
        var completion: Completion
        do {
            try ModelVerifier.verify(location, for: artifact)
            switch mode {
            case let .fresh(destination):
                try fm.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                do {
                    try fm.moveItem(at: location, to: destination)
                } catch {
                    // Only a failed move can leave a partial destination, and
                    // only after the old file at the destination was removed.
                    try? fm.removeItem(at: destination)
                    throw error
                }
                // The completed file is verified: record it now so the
                // post-download resolve does not re-hash the whole model.
                verdictStore.recordVerified(destination, for: artifact)
                completion = .fresh(destination)
            case let .update(stagingURL):
                try fm.createDirectory(
                    at: stagingURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                if fm.fileExists(atPath: stagingURL.path) {
                    try fm.removeItem(at: stagingURL)
                }
                do {
                    try fm.moveItem(at: location, to: stagingURL)
                } catch {
                    try? fm.removeItem(at: stagingURL)
                    throw error
                }
                completion = .update(stagingURL)
            }
        } catch {
            try? fm.removeItem(at: location)
            completion = .failure(Self.verificationFailureMessage(error))
        }
        Task { @MainActor in
            self.finish(completion)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        guard let error else {
            Task { @MainActor in
                self.handleCompletion(errorMessage: nil, isCancelled: false)
            }
            return
        }
        let isCancelled = (error as NSError).code == NSURLErrorCancelled
        let message = Self.downloadFailureMessage(error)
        Task { @MainActor in
            self.handleCompletion(errorMessage: message, isCancelled: isCancelled)
        }
    }
}
