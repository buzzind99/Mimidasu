import Foundation

/// The translation timeout policy in one place: fixed-contract batch
/// requests, LLM requests, the re-translate lane's arm and probe waits,
/// and the `Retry-After` cap the ladder backs off to.
enum TranslationTimeouts {
    /// Google/DeepL batch request timeout.
    static let batch: TimeInterval = 15
    /// LLM provider request timeout.
    static let llm: TimeInterval = 30
    /// How long the re-translate lane waits for an arming session.
    static let laneArm: TimeInterval = 5
    /// How long an Apple-kind lane waits for the activation probe.
    static let probeSettle: TimeInterval = 3
    /// Upper bound on a provider's `Retry-After` hint.
    static let retryAfterCap: TimeInterval = 60
}

/// Thin `URLSession` wrapper shared by every cloud provider client.
///
/// HTTPS is enforced (no ATS exceptions exist or will be added); the injectable
/// `perform` closure replaces the whole round-trip in tests. Error responses
/// are classified into the `TranslationEngineError` taxonomy by a
/// provider-supplied closure; transport-level failures (URLSession errors,
/// cancellation) map to `.network` / `CancellationError`.
///
/// The transport never logs request headers or bodies — both carry key
/// material.
struct HTTPTranslationTransport: Sendable {
    /// A non-2xx response classified by the provider client. `retryAfter`
    /// carries the `Retry-After` header (capped at
    /// `TranslationTimeouts.retryAfterCap`) so the retry ladder can back
    /// off accordingly; nil when absent or unparseable.
    struct Failure: Error, Sendable {
        let engineError: TranslationEngineError
        let retryAfter: TimeInterval?
    }

    private let perform: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    /// - Parameters:
    ///   - timeout: per-provider request timeout (`TranslationTimeouts.batch`
    ///     for the fixed-contract APIs, `TranslationTimeouts.llm` for LLM
    ///     providers).
    ///   - configuration: injectable `URLSession` stack; production uses
    ///     `.default`. Ignored when `perform` is supplied. Tests inject a
    ///     `protocolClasses` stub to drive the real `URLSession` round-trip
    ///     without a network.
    ///   - perform: injectable round-trip for tests; nil drives a real
    ///     `URLSession` configured with the timeout.
    init(
        timeout: TimeInterval,
        configuration: URLSessionConfiguration = .default,
        perform: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))? = nil
    ) {
        if let perform {
            self.perform = perform
        } else {
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpShouldSetCookies = false
            let session = URLSession(configuration: configuration)
            self.perform = { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw TranslationEngineError.badResponse("Non-HTTP response from provider")
                }
                return (data, http)
            }
        }
    }

    /// Performs the request. 2xx responses return the body; non-2xx throw
    /// `Failure` with the provider's classification. Only HTTPS endpoints are
    /// accepted — a plain-HTTP URL is a configuration bug, not a runtime
    /// condition, and maps to `.network`.
    func send(
        _ request: URLRequest,
        classify: @Sendable (_ status: Int, _ body: Data) -> TranslationEngineError?
    ) async throws -> Data {
        guard let url = request.url, url.scheme?.lowercased() == "https" else {
            throw TranslationEngineError.network
        }

        do {
            let (data, response) = try await perform(request)
            if let engineError = classify(response.statusCode, data) {
                throw Failure(
                    engineError: engineError,
                    retryAfter: Self.retryAfter(from: response)
                )
            }
            return data
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            // Genuine task cancellation must stay `CancellationError`: the
            // queue treats it as a torn-down run (idle), not an outage.
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let engineError as TranslationEngineError {
            // The default round-trip raises `.badResponse` for a non-HTTP
            // response; keep that taxonomy instead of relabeling it `.network`.
            throw engineError
        } catch {
            throw TranslationEngineError.network
        }
    }

    /// Builds a JSON POST: the `Content-Type` header first, then the
    /// caller's headers (auth first when the caller merges its own), the
    /// body JSON-encoded. Every cloud client sends through this one
    /// builder so the header spelling and encoding cannot drift.
    static func postJSON(
        endpoint: URL,
        headers: [String: String],
        body: some Encodable
    ) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    /// Parses `Retry-After` (seconds or HTTP-date forms are handled as
    /// seconds only — providers in play send seconds), capped at
    /// `TranslationTimeouts.retryAfterCap`.
    static func retryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)),
              seconds.isFinite, seconds > 0
        else { return nil }
        return min(seconds, TranslationTimeouts.retryAfterCap)
    }
}
