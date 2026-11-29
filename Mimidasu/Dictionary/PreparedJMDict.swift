import Foundation

/// One resolved JMDict artifact and the capabilities its connection offers.
///
/// Resolution is fixed here: the debug-only `MIMIDASU_JMDICT` override, the
/// prepared destination, then the debug checkout artifact. Opening is the
/// single readiness path: a missing file is `.databaseMissing`, an unopenable
/// path or a file that is not SQLite is `.sqliteError`, and a valid database
/// without a usable gloss index still opens with `hasGlossIndex == false`.
struct PreparedJMDict: Sendable {
    let url: URL

    struct Opened: Sendable {
        let database: SQLiteDatabase
        let hasGlossIndex: Bool
    }

    /// Resolves through the process environment and the real locations.
    static func resolve() -> PreparedJMDict? {
        resolve(
            environment: ProcessInfo.processInfo.environment,
            destination: DictionaryStore.defaultDestinationDirectory,
            fileExists: { url in FileManager.default.fileExists(atPath: url.path) }
        )
    }

    /// Injectable core of `resolve()`.
    static func resolve(
        environment: [String: String],
        destination: URL = DictionaryStore.defaultDestinationDirectory,
        fileExists: (URL) -> Bool
    ) -> PreparedJMDict? {
        var candidates: [URL] = []
        #if DEBUG
            if let override = environment["MIMIDASU_JMDICT"], !override.isEmpty {
                candidates.append(URL(fileURLWithPath: override))
            }
        #endif
        candidates.append(destination.appendingPathComponent(JMDictPin.preparedFileName))
        #if DEBUG
            candidates.append(DictionaryStore.debugRepoURL(JMDictPin.debugCheckoutPath))
        #endif
        guard let url = candidates.first(where: fileExists) else { return nil }
        return PreparedJMDict(url: url)
    }

    /// Whether a file already at `url` can be adopted as-is.
    ///
    /// The gloss index has to be **usable on this file** unless this host's
    /// SQLite cannot create one (`available` asks that by executing the
    /// resolved declaration, so a host that predates the pinned tokenizer
    /// option does not keep re-staging a database it could never index). The
    /// caller passes the capability its store was built with so the verdict
    /// follows the same host answer the build would; the default is the
    /// process-wide probe. The case-headword index is deliberately not
    /// required: its absence changes only the cost of loading the case
    /// spellings, and the versioned filename already retires databases from
    /// older pins.
    ///
    /// A path that cannot be opened as a database is never adoptable, whatever
    /// the capability: a missing path must be staged, and a file that opens
    /// but is not readable SQLite would only throw on every query. That is the
    /// difference between the usable probe's two false answers — a valid
    /// database without a usable index answers false, an unreadable one
    /// throws — so a corrupt file cannot ride the `available == false` branch
    /// either.
    static func isAdoptable(
        at url: URL, available: Bool = JMDictFTSIndex.isAvailable
    ) -> Bool {
        guard let database = try? SQLiteDatabase(path: url.path) else { return false }
        defer { database.close() }
        guard let usable = try? JMDictFTSIndex.isUsable(in: database) else { return false }
        return usable || !available
    }

    /// Opens a read-only connection and reads its capabilities.
    ///
    /// A missing file is `.databaseMissing`. A file that exists but cannot be
    /// opened, or is not SQLite, is `.sqliteError` (code -1 when SQLite could
    /// not create a handle at all, SQLite's own code otherwise). A valid
    /// database whose gloss index is missing, empty, or unqueryable still
    /// opens, with `hasGlossIndex == false`: that flag reports whether **this
    /// connection** can query the gloss stage, not merely whether the table is
    /// there.
    func open() throws(DictionaryError) -> Opened {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw .databaseMissing
        }
        let database: SQLiteDatabase
        do {
            database = try SQLiteDatabase(path: url.path)
        } catch {
            throw Self.dictionaryError(for: error)
        }
        do {
            let hasGlossIndex = try JMDictFTSIndex.isUsable(in: database)
            return Opened(database: database, hasGlossIndex: hasGlossIndex)
        } catch {
            database.close()
            throw Self.dictionaryError(for: error)
        }
    }

    private static func dictionaryError(for error: SQLiteDatabase.Error) -> DictionaryError {
        switch error {
        case .unavailable:
            .sqliteError(code: -1, message: "failed to open JMDict database")
        case let .sqlite(code, message):
            .sqliteError(code: code, message: message)
        }
    }
}
