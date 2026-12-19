import Foundation
@testable import Mimidasu
import Testing

/// The production `AppModel.phase` write sites, encoded as a spec table.
///
/// Each row names the production file and the function enclosing the write,
/// the value production writes, the guard immediately before it, and the
/// phase outcome the machine must reproduce. The rows are the contract: if
/// the machine and this table disagree, the table is what production does.
///
/// Rows whose production guard admits more than one phase are listed once per
/// admitted phase — the write site number stays the same.
///
/// Sites are pinned by enclosing function, not absolute line: the source
/// check in `ProductionWriteSiteSpecTests` resolves the production sources,
/// finds every `reducePhase(.…)` call with its enclosing function, and
/// compares those with the rows below — so a new, removed, or re-homed
/// write site fails loudly, while an unrelated line shift above it does not.
enum ProductionSiteTable {

    /// How many `reducePhase(.…)` calls the production files make in
    /// total, counted from the rows below: every distinct site once,
    /// plus site 19's second latch-release call in `resume()` (its two
    /// rows share one number, function, and action, so the per-key set
    /// compare cannot count them — this total can). A deleted or
    /// added call site moves the total and fails the source check.
    static let callSiteCount = 21

    struct Site: Sendable {
        let number: Int
        let file: String
        let function: String
        let value: String
        let guardDescription: String
        let from: SessionPhase
        let action: SessionAction
        let to: SessionPhase
        let category: SessionTransition.Category
    }

    static let sites: [Site] = [
        // 1
        Site(
            number: 1, file: "Mimidasu/State/AppModel+Session.swift", function: "refreshModelAvailability", value: ".needsModel",
            guardDescription: "the machine's `.idle` + unresolved pair (was: `if url == nil, phase == .idle`)",
            from: .idle,
            action: .modelResolved(resolved: false),
            to: .needsModel,
            category: .legal
        ),
        // 2
        Site(
            number: 2, file: "Mimidasu/State/AppModel+Session.swift", function: "refreshModelAvailability", value: ".idle",
            guardDescription: "the machine's `.needsModel` + resolved pair (was: `else if url != nil, phase == .needsModel`)",
            from: .needsModel,
            action: .modelResolved(resolved: true),
            to: .idle,
            category: .legal
        ),
        // 3
        Site(
            number: 3, file: "Mimidasu/State/AppModel.swift", function: "wireSessionController", value: ".sourceLost",
            guardDescription: "the machine's `.running`/`.starting` legal-from set (after the .paused deferral)",
            from: .running,
            action: .captureLost("stream died"),
            to: .sourceLost,
            category: .legal
        ),
        // 3 — the second legal from-phase of the same write
        Site(
            number: 3, file: "Mimidasu/State/AppModel.swift", function: "wireSessionController", value: ".sourceLost",
            guardDescription: "the machine's `.running`/`.starting` legal-from set (after the .paused deferral)",
            from: .starting,
            action: .captureLost("stream died"),
            to: .sourceLost,
            category: .legal
        ),
        // 4
        Site(
            number: 4, file: "Mimidasu/State/AppModel.swift", function: "performCaptureRestart", value: ".starting",
            guardDescription: "the machine's `.sourceLost`/`.paused` legal-from set (was an unconditional write)",
            from: .sourceLost,
            action: .captureRestartRequested,
            to: .starting,
            category: .legal
        ),
        // 4 — the resume-deferred caller of the same write
        Site(
            number: 4, file: "Mimidasu/State/AppModel.swift", function: "performCaptureRestart", value: ".starting",
            guardDescription: "the machine's `.sourceLost`/`.paused` legal-from set (was an unconditional write)",
            from: .paused,
            action: .captureRestartRequested,
            to: .starting,
            category: .legal
        ),
        // 5
        Site(
            number: 5, file: "Mimidasu/State/AppModel.swift", function: "performCaptureRestart", value: ".running",
            guardDescription: "the machine's `.starting` legal-from set (was: `guard phase == .starting`)",
            from: .starting,
            action: .captureRestartSucceeded,
            to: .running,
            category: .legal
        ),
        // 6
        Site(
            number: 6, file: "Mimidasu/State/AppModel.swift", function: "performCaptureRestart", value: ".sourceLost",
            guardDescription: "the machine's `.starting` legal-from set (was: `guard phase == .starting`)",
            from: .starting,
            action: .captureRestartFailed("boom"),
            to: .sourceLost,
            category: .legal
        ),
        // 7
        Site(
            number: 7, file: "Mimidasu/State/AppModel+Session.swift", function: "pause", value: ".paused",
            guardDescription: "the machine's `.running` legal-from set (was: `guard phase == .running`)",
            from: .running,
            action: .pauseRequested,
            to: .paused,
            category: .legal
        ),
        // 8
        Site(
            number: 8, file: "Mimidasu/State/AppModel+Session.swift", function: "resume", value: ".running",
            guardDescription: "the machine's `.paused` legal-from set (was: `guard phase == .paused`)",
            from: .paused,
            action: .resumeSucceeded,
            to: .running,
            category: .legal
        ),
        // 9
        Site(
            number: 9, file: "Mimidasu/State/AppModel+Session.swift", function: "resume", value: ".sourceLost",
            guardDescription: "the machine's `.paused` legal-from set (was: `guard phase == .paused`)",
            from: .paused,
            action: .resumeFailed("boom"),
            to: .sourceLost,
            category: .legal
        ),
        // 10
        Site(
            number: 10, file: "Mimidasu/State/AppModel+Session.swift", function: "start", value: ".starting",
            guardDescription: "the machine's `.idle`/`.failed` legal-from set + the terminating latch"
                + " + openArchive == nil + !isCheckingModel",
            from: .idle,
            action: .startRequested,
            to: .starting,
            category: .legal
        ),
        // 10 — the `.failed` arm of the same switch
        Site(
            number: 10, file: "Mimidasu/State/AppModel+Session.swift", function: "start", value: ".starting",
            guardDescription: "the machine's `.idle`/`.failed` legal-from set + the terminating latch"
                + " + openArchive == nil + !isCheckingModel",
            from: .failed("boom"),
            action: .startRequested,
            to: .starting,
            category: .legal
        ),
        // 11
        Site(
            number: 11, file: "Mimidasu/State/AppModel+Session.swift", function: "reportBeginFailure",
            value: ".failed(error.localizedDescription)",
            guardDescription: "the machine's `.starting` legal-from set (was: `guard self.phase == .starting`)",
            from: .starting,
            action: .beginFailed("boom"),
            to: .failed("boom"),
            category: .legal
        ),
        // 12 — the teardown the interrupted bring-up owes
        Site(
            number: 12, file: "Mimidasu/State/AppModel+Session.swift", function: "beginSession", value: "(none — the phase stays)",
            guardDescription: "the machine's compensating branch (was: `guard phase == .starting else"
                + " { await sessionController.stop(); ... }`)",
            from: .stopping,
            action: .beginInterruptedByTeardown,
            to: .stopping,
            category: .compensating
        ),
        // 12 — the wind-back, after the teardown has landed
        Site(
            number: 12, file: "Mimidasu/State/AppModel+Session.swift", function: "beginSession", value: ".idle",
            guardDescription: "the machine's wind-back (was: `if phase == .stopping { phase = .idle }`"
                + " after the teardown)",
            from: .stopping,
            action: .teardownCompleted,
            to: .idle,
            category: .legal
        ),
        // 12 — a stop that targets a start still parked on the previous
        // teardown: nothing began, so the wind-back runs without a host end.
        Site(
            number: 12, file: "Mimidasu/State/AppModel+Session.swift", function: "stop", value: ".idle",
            guardDescription: "the machine's wind-back for a cancelled bring-up that never reached `begin`",
            from: .stopping,
            action: .teardownCompleted,
            to: .idle,
            category: .legal
        ),
        // 13
        Site(
            number: 13, file: "Mimidasu/State/AppModel+Session.swift", function: "beginSession", value: ".needsModel",
            guardDescription: "guard started (begin() returned false), after the interruption check",
            from: .starting,
            action: .beginReturnedNoModel,
            to: .needsModel,
            category: .legal
        ),
        // 14
        Site(
            number: 14, file: "Mimidasu/State/AppModel+Session.swift", function: "beginSession", value: ".running",
            guardDescription: "the machine's `.starting` legal-from set",
            from: .starting,
            action: .beginSucceeded,
            to: .running,
            category: .legal
        ),
        // 15 — the `.running` arm
        Site(
            number: 15, file: "Mimidasu/State/AppModel+Session.swift", function: "stop", value: ".stopping",
            guardDescription: "the machine's `.starting`/`.running`/`.paused`/`.sourceLost` legal-from set",
            from: .running,
            action: .stopRequested,
            to: .stopping,
            category: .legal
        ),
        // 15 — the `.paused` arm
        Site(
            number: 15, file: "Mimidasu/State/AppModel+Session.swift", function: "stop", value: ".stopping",
            guardDescription: "the machine's `.starting`/`.running`/`.paused`/`.sourceLost` legal-from set",
            from: .paused,
            action: .stopRequested,
            to: .stopping,
            category: .legal
        ),
        // 15 — the `.sourceLost` arm
        Site(
            number: 15, file: "Mimidasu/State/AppModel+Session.swift", function: "stop", value: ".stopping",
            guardDescription: "the machine's `.starting`/`.running`/`.paused`/`.sourceLost` legal-from set",
            from: .sourceLost,
            action: .stopRequested,
            to: .stopping,
            category: .legal
        ),
        // 15 — the `.starting` arm: a session the user cancels mid-start is
        // stoppable, and a stop during the bring-up must never let the
        // session come up afterwards.
        Site(
            number: 15, file: "Mimidasu/State/AppModel+Session.swift", function: "stop", value: ".stopping",
            guardDescription: "the machine's `.starting`/`.running`/`.paused`/`.sourceLost` legal-from set",
            from: .starting,
            action: .stopRequested,
            to: .stopping,
            category: .legal
        ),
        // 16
        Site(
            number: 16, file: "Mimidasu/State/AppModel+SessionLifecycle.swift", function: "sessionTeardownDidFinish", value: ".idle",
            guardDescription: "the machine's `.stopping`/`.idle` legal-from set (was unconditional, post-teardown)",
            from: .stopping,
            action: .stopCompleted,
            to: .idle,
            category: .legal
        ),
        // 16 — the site-12 race: the phase was already wound back to idle
        Site(
            number: 16, file: "Mimidasu/State/AppModel+SessionLifecycle.swift", function: "sessionTeardownDidFinish", value: ".idle",
            guardDescription: "the machine's `.stopping`/`.idle` legal-from set; reachable from .idle when site 12 won",
            from: .idle,
            action: .stopCompleted,
            to: .idle,
            category: .legal
        ),
        // 17 — the `.running` arm
        Site(
            number: 17, file: "Mimidasu/State/AppModel+Session.swift", function: "shutdownForTermination", value: ".stopping",
            guardDescription: "the machine's live-phase branch (was: `else if phase == .starting || .running"
                + " || .paused || .stopping || .sourceLost`)",
            from: .running,
            action: .terminationStarted,
            to: .stopping,
            category: .legal
        ),
        // 17 — the `.sourceLost` arm
        Site(
            number: 17, file: "Mimidasu/State/AppModel+Session.swift", function: "shutdownForTermination", value: ".stopping",
            guardDescription: "the machine's live-phase branch (was: `else if phase == .starting || .running"
                + " || .paused || .stopping || .sourceLost`)",
            from: .sourceLost,
            action: .terminationStarted,
            to: .stopping,
            category: .legal
        ),
        // 17 — the `.starting` arm: quitting during the TCC-prompted bring-up
        Site(
            number: 17, file: "Mimidasu/State/AppModel+Session.swift", function: "shutdownForTermination", value: ".stopping",
            guardDescription: "the machine's live-phase branch (was: `else if phase == .starting || .running"
                + " || .paused || .stopping || .sourceLost`)",
            from: .starting,
            action: .terminationStarted,
            to: .stopping,
            category: .legal
        ),
        // 17 — the `.paused` arm: quitting while the session is paused
        Site(
            number: 17, file: "Mimidasu/State/AppModel+Session.swift", function: "shutdownForTermination", value: ".stopping",
            guardDescription: "the machine's live-phase branch (was: `else if phase == .starting || .running"
                + " || .paused || .stopping || .sourceLost`)",
            from: .paused,
            action: .terminationStarted,
            to: .stopping,
            category: .legal
        ),
        // 17 — the `.stopping` arm: a stop is already staged and owns the
        // teardown, so the machine waits for it before retiring the engine.
        Site(
            number: 17, file: "Mimidasu/State/AppModel+Session.swift", function: "shutdownForTermination",
            value: "(none — the staged stop owns the teardown)",
            guardDescription: "the machine's staged-stop branch (was: `await stopTask.value`)",
            from: .stopping,
            action: .terminationStarted,
            to: .stopping,
            category: .legal
        ),
        // 18 — the resume request: the machine arms the resume latch, and
        // the phase stays `.paused` until the IOProc is actually back.
        Site(
            number: 18, file: "Mimidasu/State/AppModel+Session.swift", function: "resume", value: "(none — the phase stays `.paused`)",
            guardDescription: "the machine's `.paused` legal-from set + the resume latch",
            from: .paused,
            action: .resumeRequested,
            to: .paused,
            category: .legal
        ),
        // 19 — the latch release when a stop won the resume race
        Site(
            number: 19, file: "Mimidasu/State/AppModel+Session.swift", function: "resume", value: "(none — the phase stays)",
            guardDescription: "the machine's latch release (the stop won the race)",
            from: .stopping,
            action: .resumeAbandoned,
            to: .stopping,
            category: .legal
        ),
        // 19 — the latch release after the deferred capture rebuild took over
        Site(
            number: 19, file: "Mimidasu/State/AppModel+Session.swift", function: "resume", value: "(none — the phase stays)",
            guardDescription: "the machine's latch release (the rebuild moved the phase to `.starting`)",
            from: .starting,
            action: .resumeAbandoned,
            to: .starting,
            category: .legal
        )
    ]
}

extension SessionAction {
    /// The case name, as it appears in a `reducePhase(.…)` call. The
    /// associated values are not part of the name.
    var callLabel: String {
        switch self {
        case .startRequested: "startRequested"
        case .beginSucceeded: "beginSucceeded"
        case .beginReturnedNoModel: "beginReturnedNoModel"
        case .beginFailed: "beginFailed"
        case .beginInterruptedByTeardown: "beginInterruptedByTeardown"
        case .teardownCompleted: "teardownCompleted"
        case .pauseRequested: "pauseRequested"
        case .resumeRequested: "resumeRequested"
        case .resumeSucceeded: "resumeSucceeded"
        case .resumeFailed: "resumeFailed"
        case .resumeAbandoned: "resumeAbandoned"
        case .captureLost: "captureLost"
        case .captureRestartRequested: "captureRestartRequested"
        case .captureRestartSucceeded: "captureRestartSucceeded"
        case .captureRestartFailed: "captureRestartFailed"
        case .modelResolved: "modelResolved"
        case .stopRequested: "stopRequested"
        case .stopCompleted: "stopCompleted"
        case .terminationStarted: "terminationStarted"
        }
    }
}

/// The machine honours the production-site spec table.
@Suite(Tier2Trait())
struct ProductionWriteSiteSpecTests {

    /// The repository root, from this file's compile-time path: the test
    /// bundle runs from the build directory, so the source has to be found
    /// from the path the compiler recorded.
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The production files that write the phase.
    private static let productionFiles = [
        "Mimidasu/State/AppModel.swift",
        "Mimidasu/State/AppModel+Session.swift",
        "Mimidasu/State/AppModel+SessionLifecycle.swift"
    ]

    /// Every one of the production sites appears in the spec table.
    @Test("the spec table covers every production write site")
    func specCoversAllProductionSites() {
        let covered = Set(ProductionSiteTable.sites.map { site in site.number })
        #expect(covered == Set(1 ... 19), "sites covered: \(covered.sorted())")
    }

    /// The nearest function declaration above `lineIndex` — the enclosing
    /// function a call site is pinned by. Sites inside a closure in a
    /// function belong to that function: no production `func` declaration
    /// intervenes between a site and its owner in these files.
    private static func enclosingFunction(in lines: [String], before lineIndex: Int) -> String {
        for index in stride(from: lineIndex - 1, through: 0, by: -1) {
            if let match = lines[index].firstMatch(of: /\bfunc\s+(\w+)\s*\(/) {
                return String(match.1)
            }
        }
        return "(none)"
    }

    /// The spec table names **every** production call site, in the function
    /// the table says, and the production sources name nothing the table
    /// forgot.
    ///
    /// This is the check that keeps the table honest. It resolves the
    /// production sources, finds every `reducePhase(.…)` call with its
    /// enclosing function, and compares the call sites — action and
    /// function per key — with the table's rows, so a new write site, a
    /// removed one, or one re-homed to another function cannot slip past,
    /// while a line shift above a site does not trip it. Rows sharing one
    /// call site (the multi-phase arms) collapse to one entry per key.
    @Test("the spec table names every production reducePhase call site")
    func specTableMatchesTheProductionCallSites() throws {
        // The call sites production makes: "file#action" → enclosing functions.
        var found: [String: Set<String>] = [:]
        var totalFound = 0
        for file in Self.productionFiles {
            let url = Self.repositoryRoot.appendingPathComponent(file)
            let source = try String(contentsOf: url, encoding: .utf8)
            let lines = source.components(separatedBy: "\n")
            for match in source.matches(of: /reducePhase\(\.(\w+)/) {
                totalFound += 1
                let lineIndex = source[..<match.range.lowerBound]
                    .split(separator: "\n", omittingEmptySubsequences: false).count - 1
                let function = Self.enclosingFunction(in: lines, before: lineIndex)
                found["\(file)#\(match.1)", default: []].insert(function)
            }
        }

        // The call sites the table names: the same shape.
        var expected: [String: Set<String>] = [:]
        for site in ProductionSiteTable.sites {
            expected["\(site.file)#\(site.action.callLabel)", default: []].insert(site.function)
        }

        #expect(
            totalFound == ProductionSiteTable.callSiteCount,
            "production makes \(totalFound) reducePhase calls, the table counts \(ProductionSiteTable.callSiteCount)"
        )

        for key in Set(found.keys).union(expected.keys).sorted() {
            #expect(
                found[key] == expected[key],
                """
                the production call site and the spec table disagree at \(key).
                production: \(found[key]?.sorted() ?? [])
                the table: \(expected[key]?.sorted() ?? [])
                """
            )
        }
    }

    /// The machine reproduces today's phase outcome and category for every
    /// production site.
    @Test("the machine reproduces today's outcome for every production site")
    func machineReproducesProductionOutcome() {
        for site in ProductionSiteTable.sites {
            var machine = SessionPhaseMachine(phase: site.from)
            let transition = machine.reduce(site.action)

            #expect(
                machine.phase == site.to,
                "site \(site.number) (\(site.file)#\(site.action.callLabel)) must land on \(site.to), landed on \(machine.phase)"
            )
            #expect(
                transition.phase == site.to,
                "site \(site.number) (\(site.file)#\(site.action.callLabel)) must report \(site.to), reported \(transition.phase)"
            )
            #expect(
                transition.category == site.category,
                "site \(site.number) (\(site.file)#\(site.action.callLabel)) must be \(site.category), was \(transition.category)"
            )
        }
    }

    // MARK: - Termination

    @Test("terminationStarted has no refused from-phase: every phase either stops or retires")
    func terminationHasNoRefusal() {
        for from in SessionPhaseFixtures.all {
            var machine = SessionPhaseMachine(phase: from)
            let transition = machine.reduce(.terminationStarted)

            #expect(machine.isTerminating, "\(from)")
            #expect(transition.isLegal, "\(from)")
            if from == .starting || from == .running || from == .paused || from == .sourceLost {
                #expect(machine.phase == .stopping, "\(from)")
            } else {
                #expect(machine.phase == from, "\(from) must not move")
            }
        }
    }
}
