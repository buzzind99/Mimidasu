import SwiftUI

/// One step's place in the import timeline: not started, running, done, or
/// the dimmed skipped translation step.
enum FileImportStepState: Equatable {
    case pending
    case active
    case done
    case dimmed
}

/// The three-step timeline on the darker right rail: Transcribe, Archive,
/// Translate, on a vertical connector that greens below each finished
/// step. The running step's circle pulses unless reduced motion is on.
struct FileImportStepsView: View {
    let states: [FileImportStepState]
    let subtitles: [String]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsed = false

    static let titles = ["Transcribe", "Archive", "Translate"]

    /// The step states for one job state and toggle. Staging is all
    /// pending; the run activates step one, then two while saving; the
    /// cancel prompt holds step one done. A skipped translation stays
    /// dimmed in every state.
    static func states(jobState: FileImportJobState, translateAfter: Bool) -> [FileImportStepState] {
        let translate: FileImportStepState = translateAfter ? .pending : .dimmed
        switch jobState {
        case .staged, .preflight:
            return [.pending, .pending, translate]
        case .checkingOut, .preparing, .transcribing, .cancelling:
            return [.active, .pending, translate]
        case .finalizing:
            return [.done, .active, translate]
        case .prompting:
            return [.done, .pending, translate]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(states.enumerated()), id: \.offset) { pair in
                step(pair.element, index: pair.offset, isLast: pair.offset == states.count - 1)
            }
        }
        .onAppear {
            restartPulse()
        }
        .onChange(of: activeStepIndex) { _, _ in
            restartPulse()
        }
        .onChange(of: reduceMotion) { _, _ in
            restartPulse()
        }
    }

    /// The running step's index, when one step is active.
    private var activeStepIndex: Int? {
        states.firstIndex(of: .active)
    }

    /// Restarts the pulse for the currently active step: clearing the
    /// flag first re-arms the animation for a step that just became
    /// active, and the reduced-motion read keeps toggling live.
    private func restartPulse() {
        isPulsed = false
        guard !reduceMotion, activeStepIndex != nil else { return }
        Task { @MainActor in isPulsed = true }
    }

    private func step(_ state: FileImportStepState, index: Int, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                circle(state, number: index + 1)
                if !isLast {
                    Rectangle()
                        .fill(state == .done ? Theme.dotGreen : Theme.dividerStrong)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .padding(.vertical, 3)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.titles[index])
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(subtitles[index])
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, isLast ? 0 : 18)
            Spacer(minLength: 0)
        }
        .opacity(state == .dimmed ? 0.45 : 1)
        .accessibilityElement(children: .combine)
    }

    private func circle(_ state: FileImportStepState, number: Int) -> some View {
        let fill: Color = switch state {
        case .active: Theme.accentPink
        case .done: Theme.dotGreen
        case .pending, .dimmed: Theme.tileFill
        }
        let labelColor: Color = (state == .active || state == .done)
            ? Color.white : Theme.secondaryText
        return ZStack {
            Circle()
                .fill(fill)
                .overlay(Circle().stroke(state == .pending || state == .dimmed
                        ? Theme.dividerStrong : fill, lineWidth: 1))
            Text("\(number)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(labelColor)
        }
        .frame(width: 24, height: 24)
        .opacity(state == .active && !reduceMotion ? (isPulsed ? 1 : 0.55) : 1)
        .animation(
            state == .active && !reduceMotion
                ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true) : nil,
            value: isPulsed
        )
    }
}
