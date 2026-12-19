import Foundation
@testable import Mimidasu
import Testing

/// One jitter row: the pinned random source, the Retry-After on the first
/// failure (nil for a plain rate-limited error), and the single recorded
/// delay the ladder must sleep.
struct LadderJitterCase {
    let random: Double
    let retryAfter: TimeInterval?
    let expectedDelay: Duration
}

/// Which error type a throwing hook row raises on every attempt.
enum LadderHookThrowKind {
    case transportFailure
    case plainRateLimited
}

/// One throwing rate-limit-hook row.
struct LadderHookThrowCase {
    let retries: Int
    let retryAfter: TimeInterval?
    let kind: LadderHookThrowKind
    let expectedCalls: Int
    let expectedRateLimits: [TimeInterval?]
    let expectDelaysEmpty: Bool
}

/// Which way a success/silent hook row ends.
enum LadderHookOutcomeKind {
    case failOnceThenSucceed
    case nonTransient
    case cancellation
}

/// Tests the shared transient-retry ladder: attempt counts, backoff
/// selection (including `Retry-After`), progress reporting, and the
/// non-transient fast path. Sleeps are injected no-ops.
@Suite("TransientRetryLadder", Tier1Trait())
struct TransientRetryLadderTests {

    /// Locked counters for `@Sendable` closures.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var delays: [Duration] = []
        private(set) var calls = 0
        private(set) var entries: [RetryProgress] = []
        private(set) var rateLimits: [TimeInterval?] = []

        func recordCall() {
            lock.lock()
            defer { lock.unlock() }
            calls += 1
        }

        func recordDelay(_ duration: Duration) {
            lock.lock()
            defer { lock.unlock() }
            delays.append(duration)
        }

        func recordProgress(_ progress: RetryProgress) {
            lock.lock()
            defer { lock.unlock() }
            entries.append(progress)
        }

        func recordRateLimit(_ retryAfter: TimeInterval?) {
            lock.lock()
            defer { lock.unlock() }
            rateLimits.append(retryAfter)
        }
    }

    private func makeLadder(log: Log) -> TransientRetryLadder {
        TransientRetryLadder(
            sleep: { duration in log.recordDelay(duration) },
            random: { 0.5 }
        )
    }

    @Test("transient failures retry twice with exponential backoff")
    func retriesTwiceThenSucceeds() async throws {
        let log = Log()
        let ladder = makeLadder(log: log)

        let result = try await ladder.run {
            log.recordCall()
            if log.calls < 3 {
                throw TranslationEngineError.rateLimited
            }
            return "ok"
        }

        #expect(result == "ok")
        #expect(log.calls == 3)
        #expect(log.delays == [.milliseconds(250), .seconds(1)])
    }

    @Test("exhausted retries rethrow the last error untouched")
    func exhaustionRethrows() async {
        let ladder = makeLadder(log: Log())

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await ladder.run { throw TranslationEngineError.network }
        }

        #expect(thrown == .network)
    }

    @Test("non-transient errors throw immediately without retries", Tier0Trait())
    func nonTransientFailsFast() async {
        let log = Log()
        let ladder = makeLadder(log: log)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await ladder.run {
                log.recordCall()
                throw TranslationEngineError.invalidKey
            }
        }

        #expect(thrown == .invalidKey)
        #expect(log.calls == 1)
        #expect(log.delays.isEmpty)
    }

    @Test("invalidConfiguration is non-transient and spends no retry budget")
    func invalidConfigurationNotRetried() async {
        let log = Log()
        let ladder = makeLadder(log: log)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await ladder.run {
                log.recordCall()
                throw TranslationEngineError.invalidConfiguration("unsupported model")
            }
        }

        #expect(thrown == .invalidConfiguration("unsupported model"))
        #expect(log.calls == 1)
        #expect(log.delays.isEmpty)
    }

    @Test("transient failures still retry before an invalidConfiguration stops the ladder")
    func transientRetryStillRunsBeforeInvalidConfiguration() async {
        let log = Log()
        let ladder = makeLadder(log: log)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await ladder.run {
                log.recordCall()
                if log.calls == 1 {
                    throw TranslationEngineError.rateLimited
                }
                throw TranslationEngineError.invalidConfiguration("unsupported model")
            }
        }

        #expect(thrown == .invalidConfiguration("unsupported model"))
        #expect(log.calls == 2)
        #expect(log.delays == [.milliseconds(250)])
    }

    @Test("badResponse is non-transient by default")
    func badResponseNotRetriedByDefault() async {
        let log = Log()
        let ladder = makeLadder(log: log)

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await ladder.run {
                log.recordCall()
                throw TranslationEngineError.badResponse("rambled")
            }
        }

        #expect(thrown == .badResponse("rambled"))
        #expect(log.calls == 1)
        #expect(log.delays.isEmpty)
    }

    @Test("badResponse retries when the ladder opts in")
    func badResponseRetriedWhenOptedIn() async throws {
        let log = Log()
        let ladder = TransientRetryLadder(
            retriesBadResponse: true,
            sleep: { duration in log.recordDelay(duration) },
            random: { 0.5 }
        )

        let result = try await ladder.run {
            log.recordCall()
            if log.calls < 3 {
                throw TranslationEngineError.badResponse("rambled")
            }
            return "ok"
        }

        #expect(result == "ok")
        #expect(log.calls == 3)
        #expect(log.delays == [.milliseconds(250), .seconds(1)])
    }

    @Test("an opted-in ladder still fails invalidKey immediately")
    func optedInLadderKeepsInvalidKeyNonTransient() async {
        let log = Log()
        let ladder = TransientRetryLadder(
            retriesBadResponse: true,
            sleep: { duration in log.recordDelay(duration) },
            random: { 0.5 }
        )

        let thrown = await #expect(throws: TranslationEngineError.self) {
            try await ladder.run {
                log.recordCall()
                throw TranslationEngineError.invalidKey
            }
        }

        #expect(thrown == .invalidKey)
        #expect(log.calls == 1)
        #expect(log.delays.isEmpty)
    }

    @Test("onRetry reports the stage and remaining attempts")
    func progressReporting() async throws {
        let log = Log()
        let ladder = makeLadder(log: log)

        _ = try await ladder.run {
            log.recordCall()
            if log.calls < 3 {
                throw TranslationEngineError.serverError(500)
            }
            return "ok"
        } onRetry: { progress in
            log.recordProgress(progress)
        }

        #expect(log.entries == [
            RetryProgress(stage: .batchRetry, attemptsLeft: 2),
            RetryProgress(stage: .batchRetry, attemptsLeft: 1)
        ])
    }

    @Test("cancellation propagates as CancellationError")
    func cancellationPropagates() async {
        let ladder = makeLadder(log: Log())

        await #expect(throws: CancellationError.self) {
            try await ladder.run { throw CancellationError() }
        }
    }

    // MARK: - Status copy

    @Test("status copy renders every engine error")
    func statusMessageRendersEveryError() {
        #expect(TranslationEngineError.invalidKey.statusMessage == "Invalid API key")
        #expect(TranslationEngineError.quotaExceeded.statusMessage == "API quota exceeded")
        #expect(TranslationEngineError.rateLimited.statusMessage == "Rate limited by the provider")
        #expect(TranslationEngineError.serverError(503).statusMessage == "Provider server error (503)")
        #expect(
            TranslationEngineError.badResponse("boom").statusMessage
                == "Unexpected provider response: boom"
        )
        #expect(
            TranslationEngineError.invalidConfiguration("model not supported").statusMessage
                == "model not supported"
        )
        #expect(TranslationEngineError.network.statusMessage == "Network error")
        #expect(TranslationEngineError.cancelled.statusMessage == "Cancelled")
    }
}

extension TransientRetryLadderTests {

    // MARK: - Jitter

    @Test("jitter scales the fixed backoff and the Retry-After delay", arguments: [
        LadderJitterCase(random: 0, retryAfter: nil, expectedDelay: .zero),
        LadderJitterCase(random: 0.5, retryAfter: 42, expectedDelay: .milliseconds(44500)),
        LadderJitterCase(random: 0.5, retryAfter: 3, expectedDelay: .milliseconds(4500))
    ])
    func jitterScalesDelays(row: LadderJitterCase) async throws {
        let log = Log()
        let ladder = TransientRetryLadder(
            sleep: { duration in log.recordDelay(duration) },
            random: { row.random }
        )

        let result = try await ladder.run {
            log.recordCall()
            if log.calls == 1 {
                if let retryAfter = row.retryAfter {
                    throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: retryAfter)
                }
                throw TranslationEngineError.rateLimited
            }
            return "ok"
        }

        #expect(result == "ok")
        #expect(log.delays == [row.expectedDelay])
    }

    @Test("zero jitter records Retry-After exactly", Tier0Trait())
    func zeroJitterRetryAfterRecordsExactValue() async throws {
        let log = Log()
        let ladder = TransientRetryLadder(
            sleep: { duration in log.recordDelay(duration) },
            random: { 0 }
        )

        _ = try await ladder.run {
            log.recordCall()
            if log.calls == 1 {
                throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: 3)
            }
            return "ok"
        }

        #expect(log.delays == [.seconds(3)])
    }

    // MARK: - Rate-limit hook

    @Test("the rate-limit hook fires on every rate-limited attempt, including the last", arguments: [
        LadderHookThrowCase(
            retries: 2, retryAfter: 42, kind: .transportFailure,
            expectedCalls: 3, expectedRateLimits: [42, 42, 42], expectDelaysEmpty: false
        ),
        LadderHookThrowCase(
            retries: 0, retryAfter: 42, kind: .transportFailure,
            expectedCalls: 1, expectedRateLimits: [42], expectDelaysEmpty: true
        ),
        LadderHookThrowCase(
            retries: 2, retryAfter: nil, kind: .plainRateLimited,
            expectedCalls: 3, expectedRateLimits: [nil, nil, nil], expectDelaysEmpty: false
        )
    ])
    func rateLimitHookFiresForEveryAttempt(row: LadderHookThrowCase) async {
        let log = Log()
        let ladder = TransientRetryLadder(
            retries: row.retries,
            sleep: { duration in log.recordDelay(duration) },
            random: { 0.5 }
        )

        switch row.kind {
        case .transportFailure:
            let thrown = await #expect(throws: HTTPTranslationTransport.Failure.self) {
                try await ladder.run {
                    log.recordCall()
                    throw HTTPTranslationTransport.Failure(
                        engineError: .rateLimited, retryAfter: row.retryAfter ?? 0
                    )
                } onRateLimit: { retryAfter in
                    log.recordRateLimit(retryAfter)
                }
            }

            #expect(thrown?.retryAfter == row.retryAfter)
            #expect(log.calls == row.expectedCalls)
            #expect(log.rateLimits == row.expectedRateLimits)
            if row.expectDelaysEmpty {
                #expect(log.delays.isEmpty)
            }
        case .plainRateLimited:
            await #expect(throws: TranslationEngineError.self) {
                try await ladder.run {
                    log.recordCall()
                    throw TranslationEngineError.rateLimited
                } onRateLimit: { retryAfter in
                    log.recordRateLimit(retryAfter)
                }
            }

            #expect(log.calls == row.expectedCalls)
            #expect(log.rateLimits == row.expectedRateLimits)
        }
    }

    @Test("the rate-limit hook fires only for a failed attempt and stays silent otherwise", arguments: [
        LadderHookOutcomeKind.failOnceThenSucceed,
        .nonTransient,
        .cancellation
    ])
    func rateLimitHookOutcomeKinds(kind: LadderHookOutcomeKind) async throws {
        let log = Log()
        let ladder = makeLadder(log: log)

        switch kind {
        case .failOnceThenSucceed:
            let result = try await ladder.run {
                log.recordCall()
                if log.calls == 1 {
                    throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: 42)
                }
                return "ok"
            } onRateLimit: { retryAfter in
                log.recordRateLimit(retryAfter)
            }

            #expect(result == "ok")
            #expect(log.rateLimits == [42])
        case .nonTransient:
            await #expect(throws: TranslationEngineError.self) {
                try await ladder.run {
                    log.recordCall()
                    throw TranslationEngineError.invalidKey
                } onRateLimit: { retryAfter in
                    log.recordRateLimit(retryAfter)
                }
            }

            #expect(log.calls == 1)
            #expect(log.rateLimits.isEmpty)
        case .cancellation:
            await #expect(throws: CancellationError.self) {
                try await ladder.run {
                    throw CancellationError()
                } onRateLimit: { retryAfter in
                    log.recordRateLimit(retryAfter)
                }
            }

            #expect(log.rateLimits.isEmpty)
        }
    }
}
