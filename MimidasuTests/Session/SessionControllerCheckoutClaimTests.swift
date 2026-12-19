import Foundation
@testable import Mimidasu
import Synchronization
import Testing

/// The checkout-in-progress claim: while a checkout owns the factory
/// engine, a warm-up request for another path is swallowed instead of
/// spawning a load that would swap the engine under the checkout's
/// prepare; once the checkout returns, warm-ups spawn again.
@MainActor
@Suite("SessionController checkout claim")
struct SessionControllerCheckoutClaimTests {

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// A real `CrispASREngine` over the fake library, backed by a throwaway
    /// model file — the checkout facade requires the concrete engine type.
    /// The caller removes the file.
    private func makeCrispEngine(
        library: FakeCrispASRLibrary
    ) throws -> (engine: CrispASREngine, url: URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-checkout-\(UUID().uuidString).gguf")
        try Data("gguf".utf8).write(to: url)
        return try (CrispASREngine(modelPath: url, library: library), url)
    }

    @Test("a warm-up requested during checkout is swallowed and works again afterwards")
    func warmUpDuringCheckoutIsSwallowed() async throws {
        let library = FakeCrispASRLibrary()
        let (crispEngine, modelFileURL) = try makeCrispEngine(library: library)
        defer { try? FileManager.default.removeItem(at: modelFileURL) }
        let log = CallLog()
        let release = DispatchSemaphore(value: 0)
        let factoryCalls = Mutex(0)
        let controller = SessionController(
            live: LivePartialState(), latency: LatencyState(), translationQueue: TranslationQueue(),
            makeEngine: { url, allowMock in
                let call = factoryCalls.withLock { count in count += 1; return count }
                log.record("factory \(url?.lastPathComponent ?? "nil") allowMock=\(allowMock)")
                if call == 1 {
                    release.wait()
                }
                return ASREngineBuild(engine: crispEngine)
            },
            makeCapture: { ScriptedCapture(log: log) },
            warmUpEnabled: { true }
        )
        defer { release.signal() }
        let checkoutURL = URL(fileURLWithPath: "/tmp/mimidasu-checkout-claim.gguf")
        let otherURL = URL(fileURLWithPath: "/tmp/mimidasu-warmup-other.gguf")

        let checkout = Task {
            try await controller.checkoutWarmEngine(modelURL: checkoutURL) { true }
        }
        #expect(
            await pollUntil { log.names.contains("factory mimidasu-checkout-claim.gguf allowMock=false") },
            "the checkout build is in flight"
        )

        // Requested mid-checkout: must not spawn a competing load.
        await controller.warmUpIfNeeded(modelURL: otherURL)
        await settle()
        #expect(
            log.names == ["factory mimidasu-checkout-claim.gguf allowMock=false"],
            "no warm-up load runs while the checkout owns the factory engine"
        )

        release.signal()
        let checkedOut = try await checkout.value
        #expect(checkedOut === crispEngine)

        // The claim is released with the checkout: the same warm-up request
        // now loads normally.
        await controller.warmUpIfNeeded(modelURL: otherURL)
        #expect(log.names == [
            "factory mimidasu-checkout-claim.gguf allowMock=false",
            "factory mimidasu-warmup-other.gguf allowMock=false"
        ])
    }
}
