import Foundation

/// The one declaration site for the reading-annotation, cursor-mode, and
/// UI-scale defaults every `@AppStorage` surface starts from, so a default
/// change lands once instead of per view.
enum AppStorageDefaults {
    static let readingAnnotation = ReadingAnnotation.romaji
    static let cursorMode = CursorMode.none
    static let uiScale = UIScale.default
}
