import Foundation

// MARK: - Index failure text

/// The user-facing text an index failure or a recorded degradation
/// carries. Kept off the store's main body: composing it is one concern,
/// and these helpers answer for it alone.
extension DictionaryStore {
    /// SQLite's own words for a failed index build, in the same
    /// code-and-message shape `DictionaryError` reports its failures in.
    private static func describe(_ error: SQLiteDatabase.Error) -> String {
        switch error {
        case .unavailable: "database unavailable"
        case let .sqlite(code, message): DictionaryError.sqliteError(code: code, message: message).localizedDescription
        }
    }

    /// SQLite's wrapper for every tokenizer-constructor failure. The library
    /// discards the real cause behind this string, so it is the only signature
    /// that the tokenizer — not the corpus or the disk — rejected a statement.
    private static let tokenizerConstructorError = "error in tokenizer constructor"

    /// The host versions every index failure names, macOS and SQLite.
    ///
    /// A report carrying only SQLite's own words cannot be acted on: naming
    /// both lets an old system SQLite be told apart from a disk or I/O fault
    /// without the user having to find a build log. This text is user-facing —
    /// it rides a card body — so it is built from the structured version
    /// rather than `operatingSystemVersionString`, which carries the build
    /// number a user has no use for: `macOS 15.5, SQLite 3.43.2`. The patch
    /// component is shown only when non-zero (the OS reports it even for
    /// release builds that have none).
    static var hostDescription: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let patch = version.patchVersion > 0 ? ".\(version.patchVersion)" : ""
        return "macOS \(version.majorVersion).\(version.minorVersion)\(patch), "
            + "SQLite \(SQLiteDatabase.libraryVersion)"
    }

    /// The reason text on `.indexBuildFailed`: SQLite's own words, the host
    /// versions, and — when SQLite's wrapper hid a tokenizer rejection — the
    /// actionable reading of it.
    static func indexBuildFailureReason(_ error: Error) -> String {
        let message = (error as? SQLiteDatabase.Error).map(Self.describe) ?? "\(error)"
        let hint = message.contains(tokenizerConstructorError)
            ? " — this Mac's SQLite is too old for the search index"
            : ""
        return "\(message) (\(hostDescription))\(hint)"
    }

    /// The recorded reason a JMDict database has no queryable gloss index:
    /// this host's SQLite cannot create the resolved declaration. Names the
    /// host versions for the same reason `indexBuildFailureReason` does.
    static var indexUnavailableReason: String {
        "this Mac's SQLite cannot create the search index (\(hostDescription))"
    }
}
