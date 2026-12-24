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
    let subtitle: String
    let transfer: ModelCardTransferPresentation
}
