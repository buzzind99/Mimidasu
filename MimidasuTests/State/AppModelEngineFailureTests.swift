import Foundation
@testable import Mimidasu
import Testing

/// Tests the engine-failure state `AppModel` publishes from the session
/// controller: a mock standing in for a failed native load and the warning
/// notice it posts, a refused build, and the reason surviving the stop
/// teardown.
@MainActor
@Suite("AppModel engine failure state")
struct AppModelEngineFailureTests {

    private let runtimeFailure = ASREngineError.runtimeNotFound(
        "dlopen(libcrispasr.dylib): built for a newer macOS"
    )

    private func makeSUT() async -> AppModel {
        let model = makeIdleModel(suite: "test.AppModelEngineFailure")
        await model.initialModelCheck?.value
        return model
    }

    @Test("a mock chosen for a failed native load publishes the reason; a native choice clears it")
    func onEngineChosenPublishesFailureReason() async {
        let model = await makeSUT()

        model.sessionController.onEngineChosen?(true, nil, runtimeFailure)

        #expect(model.asrEngineFailure == runtimeFailure)
        #expect(model.engineIsMock)

        model.sessionController.onEngineChosen?(false, nil, nil)

        #expect(model.asrEngineFailure == nil, "a native engine clears the stale reason")
    }

    @Test("a mock stand-in for a failed native load posts a warning notice")
    func mockFallbackPostsWarningNotice() async {
        let model = await makeSUT()

        model.sessionController.onEngineChosen?(true, nil, runtimeFailure)

        #expect(
            model.notices.message
                == "Native ASR unavailable — using the mock transcriber (development build)"
        )
        #expect(model.notices.tone == .warning)
    }

    @Test("a mock by model absence posts no warning notice")
    func mockByAbsencePostsNoNotice() async {
        let model = await makeSUT()

        model.sessionController.onEngineChosen?(true, nil, nil)

        #expect(model.notices.message == nil, "a missing model is the ordinary no-model stand-in")
    }

    @Test("a refused engine build posts no mock notice and clears a stale mock label")
    func refusedBuildClearsStaleMockLabel() async {
        let model = await makeSUT()
        model.engineIsMock = true

        model.sessionController.onEngineUnavailable?(runtimeFailure)

        #expect(!model.engineIsMock, "the refused engine is not a previous session's mock")
        #expect(model.asrEngineFailure == runtimeFailure)
        #expect(model.notices.message == nil, "a refusal fails Start; it posts no mock advisory")
    }

    @Test("a refused engine build records the reason without reporting an engine")
    func onEngineUnavailablePublishesFailure() async {
        let model = await makeSUT()

        model.sessionController.onEngineUnavailable?(runtimeFailure)

        #expect(model.asrEngineFailure == runtimeFailure)
        #expect(!model.engineIsMock, "a refused build reports no mock engine")
    }

    @Test("a session teardown keeps the recorded engine failure")
    func teardownKeepsEngineFailure() async {
        let model = await makeSUT()
        model.sessionController.onEngineUnavailable?(runtimeFailure)

        model.sessionTeardownDidFinish(at: ContinuousClock.now)

        #expect(model.asrEngineFailure == runtimeFailure, "the reason survives the stop teardown")
    }

    @Test("a native session begin with no failure leaves the state empty")
    func nativeEngineKeepsFailureEmpty() async {
        let model = await makeSUT()

        model.sessionController.onEngineChosen?(false, nil, nil)

        #expect(model.asrEngineFailure == nil)
        #expect(!model.engineIsMock)
    }
}
