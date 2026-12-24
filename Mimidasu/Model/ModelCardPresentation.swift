import Foundation

/// Pure presentation types shared by the model card's overlay and footer so
/// both derive from one effective transfer state.
enum ModelCardSurface: Equatable, Sendable {
    case settings
    case onboarding
}

enum ModelCardAction: Equatable, Sendable {
    case none
    case download
    case update(enabled: Bool, reason: String?)
}

enum ModelCardTransferPresentation: Equatable, Sendable {
    case checking
    case idle(action: ModelCardAction)
    case preparing
    case downloading(progress: Double, bytes: Int64, total: Int64?)
    case installing
    case failed(message: String, retryEnabled: Bool, reason: String?)
}

struct ModelCardPresentation: Equatable, Sendable {
    let modelName: String
    /// The subtitle before any version-change arrow: the installed name
    /// in the arrow form, or the whole plain subtitle otherwise.
    let subtitlePrefix: String
    /// The ` → v<target>` suffix of the version-change arrow form
    /// (`<installed> → v<target>`), tinted in the shared engine-text
    /// color by the card. Nil for plain subtitles. Only the Settings
    /// surface produces it.
    let updateArrowSuffix: String?
    let transfer: ModelCardTransferPresentation

    /// The full subtitle string: prefix plus arrow suffix when present.
    var subtitle: String {
        subtitlePrefix + (updateArrowSuffix ?? "")
    }

    /// The subtitle as tinting segments for the card: the prefix segment
    /// in primary text and, when present, the arrow-suffix segment.
    var subtitleSegments: [(text: String, isUpdateArrowSuffix: Bool)] {
        if let updateArrowSuffix {
            [(subtitlePrefix, false), (updateArrowSuffix, true)]
        } else {
            [(subtitlePrefix, false)]
        }
    }
}
