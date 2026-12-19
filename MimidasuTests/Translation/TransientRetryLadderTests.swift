import Foundation
@testable import Mimidasu
import Testing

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

    @Test("a transport Retry-After overrides the default backoff")
    func retryAfterRespected() async throws {
        let log = Log()
        // Zero jitter keeps the recorded delay exactly the Retry-After.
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

    @Test("zero jitter makes the fixed backoff zero")
    func zeroJitterFixedBackoffRecordsZeroDelay() async throws {
        let log = Log()
        let ladder = TransientRetryLadder(
            sleep: { duration in log.recordDelay(duration) },
            random: { 0 }
        )

        let result = try await ladder.run {
            log.recordCall()
            if log.calls == 1 {
                throw TranslationEngineError.rateLimited
            }
            return "ok"
        }

        #expect(result == "ok")
        #expect(log.delays == [.zero])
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

    @Test("half jitter adds 2.5 seconds to a 42-second Retry-After")
    func halfJitterLongRetryAfterAddsTwoAndHalfSeconds() async throws {
        let log = Log()
        let ladder = makeLadder(log: log)

        _ = try await ladder.run {
            log.recordCall()
            if log.calls == 1 {
                throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: 42)
            }
            return "ok"
        }

        #expect(log.delays == [.milliseconds(44500)])
    }

    @Test("half jitter adds half the Retry-After when it is under the jitter cap")
    func halfJitterShortRetryAfterAddsHalfOfValue() async throws {
        let log = Log()
        let ladder = makeLadder(log: log)

        _ = try await ladder.run {
            log.recordCall()
            if log.calls == 1 {
                throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: 3)
            }
            return "ok"
        }

        #expect(log.delays == [.milliseconds(4500)])
    }

    // MARK: - Rate-limit hook

    @Test("the rate-limit hook fires on every rate-limited attempt, including the last")
    func rateLimitHookFiresForEveryAttempt() async {
        let log = Log()
        let ladder = makeLadder(log: log)

        let thrown = await #expect(throws: HTTPTranslationTransport.Failure.self) {
            try await ladder.run {
                log.recordCall()
                throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: 42)
            } onRateLimit: { retryAfter in
                log.recordRateLimit(retryAfter)
            }
        }

        #expect(thrown?.retryAfter == 42)
        #expect(log.calls == 3)
        #expect(log.rateLimits == [42, 42, 42])
    }

    @Test("the rate-limit hook fires once when no retries remain")
    func rateLimitHookFiresOnceWithNoRetries() async {
        let log = Log()
        let ladder = TransientRetryLadder(
            retries: 0,
            sleep: { duration in log.recordDelay(duration) },
            random: { 0.5 }
        )

        let thrown = await #expect(throws: HTTPTranslationTransport.Failure.self) {
            try await ladder.run {
                log.recordCall()
                throw HTTPTranslationTransport.Failure(engineError: .rateLimited, retryAfter: 42)
            } onRateLimit: { retryAfter in
                log.recordRateLimit(retryAfter)
            }
        }

        #expect(thrown?.retryAfter == 42)
        #expect(log.calls == 1)
        #expect(log.rateLimits == [42])
        #expect(log.delays.isEmpty)
    }

    @Test("the rate-limit hook receives nil when no Retry-After was sent")
    func rateLimitHookReceivesNilWithoutRetryAfter() async {
        let log = Log()
        let ladder = makeLadder(log: log)

        await #expect(throws: TranslationEngineError.self) {
            try await ladder.run {
                log.recordCall()
                throw TranslationEngineError.rateLimited
            } onRateLimit: { retryAfter in
                log.recordRateLimit(retryAfter)
            }
        }

        #expect(log.calls == 3)
        #expect(log.rateLimits == [nil, nil, nil])
    }

    @Test("the rate-limit hook fires only for the failed attempt")
    func rateLimitHookFiresOnlyForFailedAttempt() async throws {
        let log = Log()
        let ladder = makeLadder(log: log)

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
    }

    @Test("the rate-limit hook stays silent for non-transient errors")
    func rateLimitHookSilentForNonTransientError() async {
        let log = Log()
        let ladder = makeLadder(log: log)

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
    }

    @Test("the rate-limit hook stays silent on cancellation")
    func rateLimitHookSilentOnCancellation() async {
        let log = Log()
        let ladder = makeLadder(log: log)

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
