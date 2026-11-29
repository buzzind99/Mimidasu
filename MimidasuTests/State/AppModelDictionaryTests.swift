import Foundation
@testable import Mimidasu
import Testing

/// Tests the dictionary preparation wiring on `AppModel`.
///
/// The property under test is that **both artifacts are always handed to the
/// store**, never a resolve probe deciding at this layer whether a build is
/// needed. That gate existed and it was the bug: `resolveJMDict()` answers "does
/// the file exist", not "is the file usable", so a database promoted before the
/// gloss index existed short-circuited every prepare and was adopted forever —
/// silently answering every Latin query with zero rows. Whether a re-stage is
/// needed belongs to `DictionaryStore.run`, which is the only thing that can see
/// the index.
///
/// Both entry points drive the methods with fake closures — no real store
/// touched.
@MainActor
@Suite("AppModel dictionary preparation")
struct AppModelDictionaryTests {

    /// Stubbed launch check: the real locator hashes the dev GGUF and feeds
    /// the engine warm-up — real blocking work tests must never trigger.
    /// Passing `launchPreparation` replaces the launch kick's real store with
    /// the injected gate, which is how the launch-path tests stay hermetic.
    private func makeModel(
        launchPreparation: DictionaryPreparation? = nil
    ) -> AppModel {
        makeIdleModel(
            suite: "test.AppModelDictionary",
            dictionaryPreparation: launchPreparation
        )
    }

    private static let ipadic = URL(fileURLWithPath: "/tmp/ipadic.dic")
    private static let jmDict = URL(fileURLWithPath: "/tmp/jmdict.sqlite")

    // MARK: - Launch kick

    @Test("asks the store even when nothing is missing, so adoption is decided in one place")
    func alwaysAsksTheStore() async {
        // The regression this pins: a resolve gate here meant a database that
        // merely *existed* was never offered to `DictionaryStore.run`, so its
        // index-aware adoption check — the whole self-heal for an install that
        // promoted before the gloss index existed — was unreachable, and every
        // Latin gloss query returned zero rows with no error to show for it.
        let model = makeModel()
        var prepareCalls = 0
        var jmDictPrepareCalls = 0

        model.prepareDictionaries(
            prepare: {
                prepareCalls += 1
                return Self.ipadic
            },
            prepareJMDict: {
                jmDictPrepareCalls += 1
                return Self.jmDict
            }
        )

        #expect(await pollUntil { jmDictPrepareCalls == 1 }, "the JMDict store must always be asked")
        #expect(prepareCalls == 1)
    }

    @Test("a failed preparation is log-only and raises no user-visible error")
    func failedPreparationsStayQuiet() async {
        let model = makeModel()
        var prepareCalls = 0
        var jmDictPrepareCalls = 0

        model.prepareDictionaries(
            prepare: {
                prepareCalls += 1
                throw DictionaryStore.DictionaryStoreError.libraryUnavailable
            },
            prepareJMDict: { Self.jmDict }
        )

        #expect(await pollUntil { prepareCalls == 1 }, "the failing tokenizer preparation runs")
        #expect(!model.isPreparingDictionary)

        model.prepareDictionaries(
            prepare: { Self.ipadic },
            prepareJMDict: {
                jmDictPrepareCalls += 1
                throw DictionaryStore.DictionaryStoreError.smokeTestFailed(reason: "smoke")
            }
        )

        #expect(await pollUntil { jmDictPrepareCalls == 1 }, "the failing JMDict preparation runs")
        #expect(!model.isPreparingDictionary)
    }

    // MARK: - Session-start gate (`ensureDictionaryReady`)

    @Test("session-start gate confirms both artifacts and clears the flag")
    func gateConfirmsBothArtifacts() async throws {
        let model = makeModel()
        var prepareCalls = 0
        var jmDictPrepareCalls = 0
        var preparingDuringPreparation = false

        try await model.ensureDictionaryReady(
            prepare: {
                prepareCalls += 1
                preparingDuringPreparation = model.isPreparingDictionary
                return Self.ipadic
            },
            prepareJMDict: {
                jmDictPrepareCalls += 1
                return Self.jmDict
            }
        )

        #expect(prepareCalls == 1)
        #expect(jmDictPrepareCalls == 1)
        #expect(preparingDuringPreparation)
        #expect(!model.isPreparingDictionary)
    }

    @Test("session-start gate rethrows a failed preparation so the start fails visibly")
    func gateRethrowsFailedPreparation() async throws {
        let model = makeModel()
        let failure = DictionaryStore.DictionaryStoreError.prepareFailed(returnCode: 1)

        await #expect(throws: (any Error).self) {
            try await model.ensureDictionaryReady(
                prepare: { throw failure },
                prepareJMDict: { Self.jmDict }
            )
        }

        #expect(!model.isPreparingDictionary)
    }

    @Test("session-start gate rethrows a failed JMDict preparation so the start fails visibly")
    func gateRethrowsFailedJMDictPreparation() async throws {
        let model = makeModel()
        let failure = DictionaryStore.DictionaryStoreError.bundledJMDictMissing

        await #expect(throws: (any Error).self) {
            try await model.ensureDictionaryReady(
                prepare: { Self.ipadic },
                prepareJMDict: { throw failure }
            )
        }

        #expect(!model.isPreparingDictionary)
    }

    // MARK: - Gloss-search degradation

    /// A verdict shaped like the store's: `DictionaryStore` composes the host
    /// versions into the reason, and the gate publishes it verbatim.
    private static let searchDegradation =
        "this Mac's SQLite cannot create the search index "
            + "(macOS 15.5, SQLite 3.34.0)"

    private static let searchAdvisoryTitle = "English search unavailable"

    private static func searchAdvisoryBody(reason: String) -> String {
        "Search by English meaning is unavailable on this macOS — headword "
            + "and reading search, lookups, and furigana still work.\n\(reason)"
    }

    @Test("a gate on a host that cannot build the gloss index passes and posts the advisory")
    func degradedGlossSearchPassesGateAndPostsAdvisory() async throws {
        let model = makeModel()

        try await model.ensureDictionaryReady(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict },
            jmdictSearchDegradation: { Self.searchDegradation }
        )

        #expect(!model.isPreparingDictionary, "the gate finishes")
        #expect(
            model.dictionarySearchDegradedReason == Self.searchDegradation,
            "the gate records the observable verdict the reference window reads"
        )
        let card = model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionarySearchDegraded
        }
        #expect(card?.style == .yellowPersistent, "a standing limitation, not the transient pill")
        #expect(card?.title == Self.searchAdvisoryTitle)
        #expect(card?.body == Self.searchAdvisoryBody(reason: Self.searchDegradation))
        #expect(card?.isClosable == true)
    }

    @Test("repeated degraded gates refresh the advisory in place instead of stacking")
    func repeatedDegradedGatesDoNotStack() async throws {
        let model = makeModel()

        for _ in 0 ..< 3 {
            try await model.ensureDictionaryReady(
                prepare: { Self.ipadic },
                prepareJMDict: { Self.jmDict },
                jmdictSearchDegradation: { Self.searchDegradation }
            )
        }

        let degradedCards = model.toasts.toasts.filter { toast in
            toast.key == ToastKey.dictionarySearchDegraded
        }
        #expect(degradedCards.count == 1, "one keyed card, refreshed in place")
    }

    @Test("a later gate that finds a searchable database retires the advisory")
    func healthyGateRetiresAdvisory() async throws {
        let model = makeModel()
        try await model.ensureDictionaryReady(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict },
            jmdictSearchDegradation: { Self.searchDegradation }
        )
        #expect(model.dictionarySearchDegradedReason == Self.searchDegradation)

        // The retirement branch is defensive/seam-only in production: the
        // store records the verdict once per process, so a later gate cannot
        // find a different answer. The seam still has to clear both the card
        // and the observable verdict it feeds.
        try await model.ensureDictionaryReady(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict },
            jmdictSearchDegradation: { nil }
        )

        #expect(
            !model.toasts.toasts.contains { toast in
                toast.key == ToastKey.dictionarySearchDegraded
            },
            "the advisory goes when the condition clears"
        )
        #expect(model.dictionarySearchDegradedReason == nil, "the live verdict clears with it")
    }

    @Test("a healthy gate posts no advisory")
    func healthyGatePostsNoAdvisory() async throws {
        let model = makeModel()

        try await model.ensureDictionaryReady(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict },
            jmdictSearchDegradation: { nil }
        )

        #expect(
            !model.toasts.toasts.contains { toast in
                toast.key == ToastKey.dictionarySearchDegraded
            }
        )
    }

    // MARK: - Launch-time preparation advisory

    @Test("a launch-time preparation on a degraded host posts the standing advisory")
    func launchPreparationPostsAdvisory() async {
        // The advisory is a host condition, not a session one: it has to be up
        // as soon as the launch-time preparation lands, before any Start. The
        // gate is injected through `makeIdleModel`, so this covers the real
        // `AppModel.init` launch path instead of a hand-driven kick.
        let model = makeModel(
            launchPreparation: appModelDictionaryLaunchPreparation(
                degradation: Self.searchDegradation
            )
        )

        #expect(
            await pollUntil {
                model.toasts.toasts.contains { toast in
                    toast.key == ToastKey.dictionarySearchDegraded
                }
            },
            "the launch-time preparation publishes the search advisory"
        )
        let card = model.toasts.toasts.first { toast in
            toast.key == ToastKey.dictionarySearchDegraded
        }
        #expect(card?.style == .yellowPersistent)
        #expect(card?.title == Self.searchAdvisoryTitle)
        #expect(card?.body == Self.searchAdvisoryBody(reason: Self.searchDegradation))
        #expect(card?.isClosable == true)
        #expect(card?.isStanding == true, "the advisory outlives the session-scoped stack")
        #expect(
            model.dictionarySearchDegradedReason == Self.searchDegradation,
            "the launch path records the observable verdict the reference window reads"
        )
    }

    @Test("a launch-time preparation that finds a searchable database posts no advisory")
    func healthyLaunchPreparationPostsNoAdvisory() async {
        let model = makeModel(
            launchPreparation: appModelDictionaryLaunchPreparation(degradation: nil)
        )

        #expect(
            await pollUntil { model.readyDictionaryArtifacts.contains(.jmDict) },
            "the launch-time JMDict preparation completed"
        )
        #expect(
            !model.toasts.toasts.contains { toast in
                toast.key == ToastKey.dictionarySearchDegraded
            }
        )
        #expect(model.dictionarySearchDegradedReason == nil, "a healthy host has no verdict")
    }

    // MARK: - Annotation refresh

    @Test("each artifact bumps on its first readiness and never again")
    func artifactReadinessBumpsOncePerArtifact() {
        let model = makeModel()
        let before = model.dictionaryRevision

        model.dictionaryArtifactDidBecomeReady(.tokenizer)
        model.dictionaryArtifactDidBecomeReady(.tokenizer)
        #expect(model.dictionaryRevision == before + 1)

        model.dictionaryArtifactDidBecomeReady(.jmDict)
        model.dictionaryArtifactDidBecomeReady(.jmDict)
        #expect(model.dictionaryRevision == before + 2)
    }

    @Test("a repeated session-start gate does not re-bump already-ready artifacts")
    func repeatedGateDoesNotRebump() async throws {
        let model = makeModel()
        try await model.ensureDictionaryReady(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict }
        )
        let afterFirst = model.dictionaryRevision

        try await model.ensureDictionaryReady(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict }
        )

        #expect(model.dictionaryRevision == afterFirst)
    }

    @Test("a successful launch preparation bumps the revision after the artifact completes")
    func successfulPreparationBumpsRevision() async {
        let model = makeModel()
        let before = model.dictionaryRevision

        model.prepareDictionaries(
            prepare: { Self.ipadic },
            prepareJMDict: { Self.jmDict }
        )

        // The model's own launch preparation may land concurrently, so this
        // asserts progress rather than an exact delta.
        #expect(await pollUntil { model.dictionaryRevision > before })
    }
}

/// A launch preparation over the suite's throwaway artifact URLs, for the
/// `@Sendable` closures `DictionaryPreparation` takes. The suite's static
/// properties are main-actor isolated, so a `@Sendable` closure cannot
/// capture them; a file-scope helper keeps the values nonisolated.
private func appModelDictionaryLaunchPreparation(
    degradation: String?
) -> DictionaryPreparation {
    DictionaryPreparation(
        prepare: { URL(fileURLWithPath: "/tmp/ipadic.dic") },
        prepareJMDict: { URL(fileURLWithPath: "/tmp/jmdict.sqlite") },
        jmdictSearchDegradation: { degradation }
    )
}
