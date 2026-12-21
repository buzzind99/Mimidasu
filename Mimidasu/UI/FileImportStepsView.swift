import SwiftUI

/// One step's place in the import timeline: not started, running, done, or
/// the dimmed skipped translation step.
enum FileImportStepState: Equatable {
    case pending
    case active
    case done
    case dimmed
}

/// The three-step timeline: Transcribe, Archive, Translate, on a vertical
/// connector that greens below each finished step. The running step's
/// circle pulses unless reduced motion is on.
struct FileImportStepsView: View {
    let states: [FileImportStepState]
    let subtitles: [String]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsed = false
    /// Measured text-block heights per step, so each connector spans
    /// exactly its row instead of stretching to the proposed height.
    @State private var textHeights: [CGFloat] = []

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
        HStack(alignment: .top, spacing: 11) {
            VStack(spacing: 0) {
                circle(state, number: index + 1)
                    .padding(.top, 11)
                if !isLast {
                    Rectangle()
                        .fill(state == .done ? Theme.dotGreen : Theme.dividerStrong)
                        .frame(width: 2, height: connectorHeight(index: index))
                }
            }
            .frame(width: 23)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.titles[index])
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(subtitles[index])
                    .font(.system(size: 11.4))
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 10)
            .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.height } action: { height in
                setTextHeight(height, index: index)
            }
            Spacer(minLength: 0)
        }
        .opacity(state == .dimmed ? 0.52 : 1)
        .accessibilityElement(children: .combine)
    }

    /// The connector below one step's circle: from the circle's bottom
    /// (top padding 11 + 23pt circle) through its row to just above the
    /// next circle, tracking the measured text block.
    private func connectorHeight(index: Int) -> CGFloat {
        let textHeight = index < textHeights.count ? textHeights[index] : 68
        return max(0, textHeight - 24)
    }

    private func setTextHeight(_ height: CGFloat, index: Int) {
        if textHeights.count <= index {
            textHeights.append(contentsOf: Array(
                repeating: 0, count: index - textHeights.count + 1
            ))
        }
        if textHeights[index] != height {
            textHeights[index] = height
        }
    }

    private func circle(_ state: FileImportStepState, number: Int) -> some View {
        let fill: Color = switch state {
        case .active: FileImportPalette.coralSoft
        case .done: Theme.dotGreen.opacity(0.12)
        case .pending, .dimmed: Theme.tileFill
        }
        let border: Color = switch state {
        case .active: FileImportPalette.coralLine
        case .done: Theme.dotGreen
        case .pending, .dimmed: .clear
        }
        let labelColor: Color = switch state {
        case .active: FileImportPalette.coralInk
        case .done: Theme.dotGreen
        case .pending, .dimmed: Theme.secondaryText
        }
        return ZStack {
            Circle()
                .fill(fill)
                .overlay(Circle().stroke(border, lineWidth: 1))
            Text("\(number)")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(labelColor)
        }
        .frame(width: 23, height: 23)
        .opacity(state == .active && !reduceMotion ? (isPulsed ? 1 : 0.55) : 1)
        .animation(
            state == .active && !reduceMotion
                ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true) : nil,
            value: isPulsed
        )
    }
}
