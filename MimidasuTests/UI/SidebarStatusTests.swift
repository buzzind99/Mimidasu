@testable import Mimidasu
import Testing

/// Tests the pure sidebar status mapping: the session capsule's
/// title/icon/gradient-choice/disabled gate per phase (including the
/// model-check gating that must not disable Stop), the ASR dot tone, the
/// translation detail line with its fallback-latch override, and the
/// ENGINES card's engine-name row.
@Suite("Sidebar status mapping", Tier2Trait())
struct SidebarStatusTests {

    // MARK: - Session capsule

    @Test(
        "idle-family phases offer Start and are enabled once the model check settles",
        arguments: [SessionPhase.idle, .needsModel, .failed("boom")]
    )
    func startPhases(phase: SessionPhase) {
        let status = SidebarStatus.map(phase: phase, isCheckingModel: false)

        #expect(!status.isLiveSession)
        #expect(status.sessionTitle == "Start session")
        #expect(status.sessionIcon == "play.fill")
        #expect(!status.isSessionDisabled)
    }

    @Test(
        "transition phases offer Start but disable the capsule",
        arguments: [
            (SessionPhase.starting, "Starting…"),
            (SessionPhase.stopping, "Stopping…"),
        ]
    )
    func transitionPhases(phase: SessionPhase, expectedTitle: String) {
        let status = SidebarStatus.map(phase: phase, isCheckingModel: false)

        #expect(!status.isLiveSession)
        #expect(status.sessionTitle == expectedTitle)
        #expect(status.sessionIcon == "play.fill")
        #expect(status.isSessionDisabled)
    }

    @Test(
        "live phases offer Stop and stay reachable",
        arguments: [SessionPhase.running, .sourceLost, .paused]
    )
    func livePhases(phase: SessionPhase) {
        let status = SidebarStatus.map(phase: phase, isCheckingModel: false)

        #expect(status.isLiveSession)
        #expect(status.sessionTitle == "Stop session")
        #expect(status.sessionIcon == "stop.fill")
        #expect(!status.isSessionDisabled)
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
