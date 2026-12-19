@testable import Mimidasu
import Testing

/// Tests the pure sidebar status mapping: the session capsule's
/// title/icon/gradient-choice/disabled gate per phase (including the
/// model-check gating that must not disable Stop), the ASR dot tone, the
/// translation detail line with its fallback-latch override, and the
/// ENGINES card's engine-name row. The translation pill's tone/label
/// mapping lives in the extension below, sharing the one tone scale.
@Suite("Sidebar status mapping", Tier2Trait())
struct SidebarStatusTests {

    // MARK: - Session capsule

    @Test(
        "each phase maps to its capsule's live flag, title, icon, and gate",
        arguments: [
            (SessionPhase.idle, false, "Start session", "play.fill", false),
            (.needsModel, false, "Start session", "play.fill", false),
            (.failed("boom"), false, "Start session", "play.fill", false),
            (.starting, false, "Starting…", "play.fill", true),
            (.stopping, false, "Stopping…", "play.fill", true),
            (.running, true, "Stop session", "stop.fill", false),
            (.sourceLost, true, "Stop session", "stop.fill", false),
            (.paused, true, "Stop session", "stop.fill", false)
        ]
    )
    func phaseCapsule(
        phase: SessionPhase, isLive: Bool, title: String, icon: String, disabled: Bool
    ) {
        let status = SidebarStatus.map(phase: phase, isCheckingModel: false)

        #expect(status.isLiveSession == isLive)
        #expect(status.sessionTitle == title)
        #expect(status.sessionIcon == icon)
        #expect(status.isSessionDisabled == disabled)
    }

    @Test(
        "the pause button shows only while running or paused",
        arguments: zip(
            [
                SessionPhase.running, .paused, .idle, .needsModel,
                .starting, .stopping, .sourceLost, .failed("x")
            ],
            [true, true, false, false, false, false, false, false]
        )
    )
    func pauseButtonVisibility(phase: SessionPhase, expectedShown: Bool) {
        #expect(
            SidebarStatus.map(phase: phase, isCheckingModel: false).showsPauseButton
                == expectedShown
        )
    }

    @Test("paused reads neutral on the ASR dot and keeps Stop reachable")
    func pausedPresentation() {
        let status = SidebarStatus.map(phase: .paused, isCheckingModel: false)

        #expect(status.asrDot == .neutral)
        #expect(!status.isSessionDisabled)
    }

    @Test("archive open shows the close button; a live phase always wins")
    func archiveOpenPresentation() {
        let open = SidebarStatus.map(phase: .idle, isCheckingModel: false, archiveOpen: true)
        #expect(open.showsCloseArchive)
        #expect(!open.showsPauseButton)
        #expect(!open.isLiveSession)
        #expect(open.sessionTitle == "Start session")

        // Open implies a non-live phase by construction; a live phase never
        // shows the close affordance even if the flag were passed.
        let live = SidebarStatus.map(phase: .running, isCheckingModel: false, archiveOpen: true)
        #expect(!live.showsCloseArchive)
        #expect(live.showsPauseButton)

        #expect(!SidebarStatus.map(phase: .idle, isCheckingModel: false).showsCloseArchive)
    }

    @Test(
        "an in-flight model check gates Start but never Stop",
        arguments: zip(
            [
                SessionPhase.idle, .needsModel, .failed("boom"),
                .running, .sourceLost
            ],
            [true, true, true, false, false]
        )
    )
    func modelCheckGating(phase: SessionPhase, expectedDisabled: Bool) {
        #expect(
            SidebarStatus.map(phase: phase, isCheckingModel: true).isSessionDisabled
                == expectedDisabled
        )
    }

    // MARK: - ASR dot

    @Test("the ASR dot follows the phase's tone")
    func asrDotTone() {
        #expect(SidebarStatus.map(phase: .running, isCheckingModel: false).asrDot == .green)
        #expect(SidebarStatus.map(phase: .starting, isCheckingModel: false).asrDot == .yellow)
        #expect(SidebarStatus.map(phase: .stopping, isCheckingModel: false).asrDot == .yellow)
        #expect(SidebarStatus.map(phase: .sourceLost, isCheckingModel: false).asrDot == .red)
        #expect(SidebarStatus.map(phase: .failed("x"), isCheckingModel: false).asrDot == .red)
        #expect(SidebarStatus.map(phase: .idle, isCheckingModel: false).asrDot == .neutral)
        #expect(SidebarStatus.map(phase: .needsModel, isCheckingModel: false).asrDot == .neutral)
    }

    // MARK: - Translation detail

    @Test("healthy states name the active engine")
    func healthyEngineLabels() {
        #expect(
            SidebarStatus.translationDetail(
                status: .ready, activeEngine: .apple, fallbackActive: false
            ) == "On-device"
        )
        #expect(
            SidebarStatus.translationDetail(
                status: .ready, activeEngine: .external, fallbackActive: false
            ) == "External"
        )
        #expect(
            SidebarStatus.translationDetail(
                status: .translating, activeEngine: .external, fallbackActive: false
            ) == "External"
        )
        #expect(
            SidebarStatus.translationDetail(
                status: .idle, activeEngine: .apple, fallbackActive: false
            ) == "On-device"
        )
    }

    @Test("the fallback latch and degraded both read On-device (fallback)")
    func fallbackLabels() {
        #expect(
            SidebarStatus.translationDetail(
                status: .ready, activeEngine: .apple, fallbackActive: true
            ) == "On-device (fallback)"
        )
        #expect(
            SidebarStatus.translationDetail(
                status: .degraded("degraded", .permanent),
                activeEngine: .apple, fallbackActive: false
            ) == "On-device (fallback)"
        )
    }

    @Test("unavailable reads Unavailable; retrying stays on the external engine")
    func failureLabels() {
        #expect(
            SidebarStatus.translationDetail(
                status: .unavailable("failed", .permanent),
                activeEngine: .external, fallbackActive: false
            ) == "Unavailable"
        )
        #expect(
            SidebarStatus.translationDetail(
                status: .retrying("2 retries left"),
                activeEngine: .external, fallbackActive: false
            ) == "External"
        )
    }

    @Test("the latch never masks failure — unavailable and retrying win over it")
    func latchDoesNotMaskFailure() {
        #expect(
            SidebarStatus.translationDetail(
                status: .unavailable("failed", .permanent),
                activeEngine: .apple, fallbackActive: true
            ) == "Unavailable"
        )
        #expect(
            SidebarStatus.translationDetail(
                status: .retrying("2 retries left"),
                activeEngine: .external, fallbackActive: true
            ) == "External"
        )
    }

    // MARK: - Engine name

    @Test("the Apple row names Apple Intelligence only when available")
    func appleEngineName() {
        #expect(
            SidebarStatus.translationEngineName(
                activeEngine: .apple, externalProvider: nil,
                selectedProvider: .apple, appleHighFidelity: true
            ) == "Apple Intelligence"
        )
        #expect(
            SidebarStatus.translationEngineName(
                activeEngine: .apple, externalProvider: nil,
                selectedProvider: .apple, appleHighFidelity: false
            ) == "Apple (NMT)"
        )
    }

    @Test("external runs name the attached provider and ignore the marker")
    func externalEngineName() {
        #expect(
            SidebarStatus.translationEngineName(
                activeEngine: .external, externalProvider: .deepl,
                selectedProvider: .openrouter, appleHighFidelity: false
            ) == "DeepL"
        )
        #expect(
            SidebarStatus.translationEngineName(
                activeEngine: .external, externalProvider: nil,
                selectedProvider: .google, appleHighFidelity: true
            ) == "Google"
        )
    }

    // MARK: - Dot tone bridge

    @Test("the sidebar's two dots share one tone scale")
    func dotToneScaleIsShared() {
        // The ASR row and the translation row are dots on the same scale: the
        // sidebar reads the pill's tone directly, so "healthy" in one row
        // must mean "healthy" in the other.
        #expect(
            SidebarStatus.map(phase: .running, isCheckingModel: false).asrDot
                == TranslationPill.map(status: .ready, activeEngine: .apple, fallbackActive: false).tone
        )
        #expect(
            SidebarStatus.map(phase: .sourceLost, isCheckingModel: false).asrDot
                == TranslationPill.map(
                    status: .unavailable("", .transient),
                    activeEngine: .apple,
                    fallbackActive: false
                ).tone
        )
        #expect(
            SidebarStatus.map(phase: .idle, isCheckingModel: false).asrDot
                == TranslationPill.map(status: .idle, activeEngine: .apple, fallbackActive: false).tone
        )
    }
}

/// The translation pill mapping: tone × engine label per status, and the
/// fallback-latch override — a latched `.ready` is degraded (yellow),
/// not healthy (green).
extension SidebarStatusTests {

    @Test(
        "healthy ready/translating is green with the active engine's label",
        arguments: [
            (TranslationStatus.ready, ActiveTranslationEngine.apple, "On-device"),
            (.translating, .apple, "On-device"),
            (.ready, .external, "External"),
            (.translating, .external, "External")
        ]
    )
    func healthyIsGreen(status: TranslationStatus, engine: ActiveTranslationEngine, label: String) {
        let pill = TranslationPill.map(status: status, activeEngine: engine)

        #expect(pill.tone == .green)
        #expect(pill.label == label)
    }

    @Test("a latched ready is yellow, not green")
    func latchedReadyIsYellow() {
        let pill = TranslationPill.map(
            status: .ready, activeEngine: .apple, fallbackActive: true
        )

        #expect(pill.tone == .yellow)
        #expect(pill.label == "On-device")
    }

    @Test("degraded is yellow on-device regardless of the latch flag")
    func degradedIsYellowOnDevice() {
        for fallbackActive in [false, true] {
            let pill = TranslationPill.map(
                status: .degraded("degraded", .permanent),
                activeEngine: .apple,
                fallbackActive: fallbackActive
            )

            #expect(pill.tone == .yellow)
            #expect(pill.label == "On-device")
        }
    }

    @Test("unavailable is red with the active engine's label, latch or not")
    func unavailableIsRed() {
        for (engine, label) in [(ActiveTranslationEngine.apple, "On-device"), (.external, "External")] {
            let pill = TranslationPill.map(
                status: .unavailable("failed", .permanent),
                activeEngine: engine,
                fallbackActive: engine == .apple
            )

            #expect(pill.tone == .red)
            #expect(pill.label == label)
        }
    }

    @Test("retrying is yellow external; idle is neutral")
    func retryingAndIdle() {
        let retrying = TranslationPill.map(status: .retrying("2 retries left"), activeEngine: .external)

        #expect(retrying.tone == .yellow)
        #expect(retrying.label == "External")

        let idle = TranslationPill.map(status: .idle, activeEngine: .apple)

        #expect(idle.tone == .neutral)
        #expect(idle.label == "On-device")
    }
}
