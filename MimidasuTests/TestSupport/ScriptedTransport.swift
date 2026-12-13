import Foundation
@testable import Mimidasu
import Synchronization

/// The one scripted-transport recorder for the provider suites: captures the
/// requests an engine issues and replies with a scripted response. Two modes
/// mirror the two shapes the suites drive — a single request/response pair
/// (`init(response:)`, read back through `request`/`body`) and a per-request
/// handler indexed by request order (`init(handler:)`, read back through
/// `requests`/`bodies`/`requestCount`). `transport(timeout:)` wires the
/// recorder into an `HTTPTranslationTransport`: in handler mode the index is
/// the count recorded before the current request, exactly as the suites'
/// hand-rolled wiring spelled it.
final class ScriptedRequestRecorder: @unchecked Sendable {
    private enum Mode {
        case single(response: @Sendable () throws -> (Data, HTTPURLResponse))
        case multi(handler: @Sendable (_ index: Int) throws -> (Data, HTTPURLResponse))
    }

    private struct State {
        var requests: [URLRequest] = []
        var bodies: [Data] = []
        var request: URLRequest?
        var body: Data?
        var recordedCount = 0
    }

    private let mode: Mode
    private let state = Mutex(State())

    init(response: @escaping @Sendable () throws -> (Data, HTTPURLResponse)) {
        mode = .single(response: response)
    }

    init(handler: @escaping @Sendable (_ index: Int) throws -> (Data, HTTPURLResponse)) {
        mode = .multi(handler: handler)
    }

    /// The single-mode capture: the most recently recorded request.
    var request: URLRequest? {
        state.withLock { current in current.request }
    }

    /// The single-mode capture: the most recently recorded request's body.
    var body: Data? {
        state.withLock { current in current.body }
    }

    /// Every recorded request, in order (handler mode).
    var requests: [URLRequest] {
        state.withLock { current in current.requests }
    }

    /// Every recorded request's body, in order (handler mode); a nil body is
    /// recorded as empty data.
    var bodies: [Data] {
        state.withLock { current in current.bodies }
    }

    var requestCount: Int {
        state.withLock { current in current.recordedCount }
    }

    /// Single-mode recording: keeps only the latest request and its body.
    func record(_ request: URLRequest) {
        state.withLock { current in
            current.request = request
            current.body = request.httpBody
            current.recordedCount += 1
        }
    }

    /// Handler-mode recording: appends the request and its body.
    func record(_ request: URLRequest, body: Data?) {
        state.withLock { current in
            current.requests.append(request)
            current.bodies.append(body ?? Data())
            current.recordedCount += 1
        }
    }

    /// A transport that records each request here and answers from the
    /// scripted response or handler.
    func transport(timeout: TimeInterval = 1) -> HTTPTranslationTransport {
        HTTPTranslationTransport(timeout: timeout) { request in
            switch self.mode {
            case let .single(response):
                self.record(request)
                return try response()
            case let .multi(handler):
                let index = self.requestCount
                self.record(request, body: request.httpBody)
                return try handler(index)
            }
        }
    }
}

/// Locked progress log for an engine's `onRetry` hook: records every
/// reported retry so tests assert the ladder's progress reporting.
final class ProgressLog: @unchecked Sendable {
    private let state = Mutex<[RetryProgress]>([])

    var entries: [RetryProgress] {
        state.withLock { current in current }
    }

    func append(_ progress: RetryProgress) {
        state.withLock { current in current.append(progress) }
    }
}
