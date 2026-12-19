import Foundation
@testable import Mimidasu
import Testing

/// The production `AppModel.phase` write sites, encoded as a key table.
///
/// Each row names the production file and function enclosing one
/// `reducePhase(.…)` call, and the action that call passes. Rows sharing
/// one call site collapse to a single row; the phase outcome each action
/// produces is owned by the exhaustive transition-table replay in
/// `SessionPhaseMachineTests`, not repeated here.
///
/// Sites are pinned by enclosing function, not absolute line: the source
/// check in `ProductionWriteSiteSpecTests` resolves the production sources,
/// finds every `reducePhase(.…)` call with its enclosing function, and
/// compares those with the rows below — so a new, removed, or re-homed
/// write site fails loudly, while an unrelated line shift above it does not.
enum ProductionSiteTable {

    /// How many `reducePhase(.…)` calls the production files make in
    /// total, counted from the rows below: every distinct call site once,
    /// plus site 19's second latch-release call in `resume()` (its row shares
    /// one number, function, and action with the first, so the per-key set
    /// compare cannot count them — this total can). A deleted or added call
    /// site moves the total and fails the source check.
    static let callSiteCount = 21

    struct Site: Sendable {
        let number: Int
        let file: String
        let function: String
        let action: SessionAction
    }

    static let sites: [Site] = [
        Site(
            number: 1, file: "Mimidasu/State/AppModel+Session.swift",
            function: "refreshModelAvailability", action: .modelResolved(resolved: false)
        ),
        Site(
            number: 2, file: "Mimidasu/State/AppModel+Session.swift",
            function: "refreshModelAvailability", action: .modelResolved(resolved: true)
        ),
        Site(
            number: 3, file: "Mimidasu/State/AppModel.swift",
            function: "wireSessionController", action: .captureLost("stream died")
        ),
        Site(
            number: 4, file: "Mimidasu/State/AppModel.swift",
            function: "performCaptureRestart", action: .captureRestartRequested
        ),
        Site(
            number: 5, file: "Mimidasu/State/AppModel.swift",
            function: "performCaptureRestart", action: .captureRestartSucceeded
        ),
        Site(
            number: 6, file: "Mimidasu/State/AppModel.swift",
            function: "performCaptureRestart", action: .captureRestartFailed("boom")
        ),
        Site(
            number: 7, file: "Mimidasu/State/AppModel+Session.swift",
            function: "pause", action: .pauseRequested
        ),
        Site(
            number: 8, file: "Mimidasu/State/AppModel+Session.swift",
            function: "resume", action: .resumeSucceeded
        ),
        Site(
            number: 9, file: "Mimidasu/State/AppModel+Session.swift",
            function: "resume", action: .resumeFailed("boom")
        ),
        Site(
            number: 10, file: "Mimidasu/State/AppModel+Session.swift",
            function: "start", action: .startRequested
        ),
        Site(
            number: 11, file: "Mimidasu/State/AppModel+Session.swift",
            function: "reportBeginFailure", action: .beginFailed("boom")
        ),
        Site(
            number: 12, file: "Mimidasu/State/AppModel+Session.swift",
            function: "beginSession", action: .beginInterruptedByTeardown
        ),
        Site(
            number: 12, file: "Mimidasu/State/AppModel+Session.swift",
            function: "beginSession", action: .teardownCompleted
        ),
        Site(
            number: 12, file: "Mimidasu/State/AppModel+Session.swift",
            function: "stop", action: .teardownCompleted
        ),
        Site(
            number: 13, file: "Mimidasu/State/AppModel+Session.swift",
            function: "beginSession", action: .beginReturnedNoModel
        ),
        Site(
            number: 14, file: "Mimidasu/State/AppModel+Session.swift",
            function: "beginSession", action: .beginSucceeded
        ),
        Site(
            number: 15, file: "Mimidasu/State/AppModel+Session.swift",
            function: "stop", action: .stopRequested
        ),
        Site(
            number: 16, file: "Mimidasu/State/AppModel+SessionLifecycle.swift",
            function: "sessionTeardownDidFinish", action: .stopCompleted
        ),
        Site(
            number: 17, file: "Mimidasu/State/AppModel+Session.swift",
            function: "shutdownForTermination", action: .terminationStarted
        ),
        Site(
            number: 18, file: "Mimidasu/State/AppModel+Session.swift",
            function: "resume", action: .resumeRequested
        ),
        Site(
            number: 19, file: "Mimidasu/State/AppModel+Session.swift",
            function: "resume", action: .resumeAbandoned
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

/// The production-site spec table names every write site.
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
