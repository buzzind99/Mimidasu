import Foundation
@testable import Mimidasu
import SQLite3
import Testing

/// `SQLITE_TRANSIENT` — the destructor that makes SQLite copy a bound string;
/// the C constant itself is not exposed to Swift.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The gloss index's declaration depends on a trigram-tokenizer option that
/// only newer SQLite releases accept, while the macOS floor's system library
/// predates it. These tests prove the resolver against execution rather than
/// against a version table: the predicate that chooses the declaration is the
/// result of running it, so the two cannot disagree. The declaration and
/// capability probes need no dictionary artifacts — every statement runs
/// against a throwaway in-memory database. The usability cases build the same
/// throwaway fixture the lookup suites use, whose index comes from the
/// production DDL; see `JMDictFTSIndexErrorTests` for the error rendering.
@Suite("JMDictFTSIndex host capability", Tier2Trait())
struct JMDictFTSIndexCapabilityTests {

    // MARK: - Resolution

    @Test("the resolver maps each capability value to its own declaration")
    func resolverMapsCapabilityToDeclaration() {
        #expect(JMDictFTSIndex.createSQL(pinned: true) == JMDictFTSIndex.pinnedCreateSQL)
        #expect(JMDictFTSIndex.createSQL(pinned: false) == JMDictFTSIndex.fallbackCreateSQL)
        #expect(JMDictFTSIndex.pinnedCreateSQL != JMDictFTSIndex.fallbackCreateSQL)
    }

    @Test("the resolver follows the capability probe", Tier0Trait())
    func resolutionMatchesCapability() {
        let resolved = JMDictFTSIndex.createSQL
        let pinned = SQLiteDatabase.supportsTrigramDiacriticPin
        // The oracle is this host's execution of the pinned declaration, not
        // the probe repeated back at the resolver: the chosen branch must be
        // the one the linked SQLite can actually build.
        let expected = executesInMemory(JMDictFTSIndex.pinnedCreateSQL)
            ? JMDictFTSIndex.pinnedCreateSQL
            : JMDictFTSIndex.fallbackCreateSQL

        #expect(
            resolved == expected,
            "the resolver picks the declaration this host's SQLite actually executes"
        )
        #expect(resolved.contains("remove_diacritics 0") == pinned)
    }

    @Test("the seam hands back each declaration regardless of what this host accepts")
    func seamResolvesBothDeclarations() {
        // The fallback branch is exercised by every run, not only by a floor
        // host: each seam output must keep its own tokenizer option and the
        // two must stay distinct — an unconditional re-pin of the resolver
        // would collapse them even though this host executes the pinned form.
        let pinned = JMDictFTSIndex.createSQL(pinned: true)
        let fallback = JMDictFTSIndex.createSQL(pinned: false)

        #expect(pinned.contains("remove_diacritics 0"))
        #expect(fallback.contains("remove_diacritics") == false)
        #expect(
            pinned != fallback,
            "the two capability branches must not collapse into the same declaration"
        )
    }

    @Test("the two declarations differ only in the tokenizer option")
    func declarationsDifferOnlyInTokenizerOption() {
        // The fallback is the same index with the option omitted — if the two
        // ever drifted in `content`/`columnsize`/the table name, a floor host
        // would build a differently-shaped index under the same schema stamp.
        let fallbackFromPinned = JMDictFTSIndex.createSQL(pinned: true).replacingOccurrences(
            of: SQLiteDatabase.trigramTokenizerPinned,
            with: SQLiteDatabase.trigramTokenizerFallback
        )

        #expect(fallbackFromPinned == JMDictFTSIndex.createSQL(pinned: false))
    }

    @Test("the resolved declaration does not change the index's identity")
    func resolutionPreservesSchemaVersion() {
        // Adoption is decided by the stamp. Resolving the declaration cannot
        // move it: an existing install would otherwise re-stage a ~141 MB
        // index that is semantically identical.
        #expect(JMDictFTSIndex.schemaVersion == 1)
        #expect(JMDictFTSIndex.stampSQL == "PRAGMA user_version = 1")
        #expect(JMDictFTSIndex.schemaVersionSQL == "PRAGMA user_version")
    }

    // MARK: - Execution

    @Test("the resolved declaration executes on this host")
    func resolvedDeclarationExecutes() {
        #expect(executesInMemory(JMDictFTSIndex.createSQL))
        #expect(JMDictFTSIndex.isAvailable)
    }

    @Test("the fallback declaration executes on this host", Tier0Trait())
    func fallbackDeclarationIsAccepted() {
        // The declaration a floor host runs. It has to be spendable here too:
        // the fixture builders and the pre-3.45 path both use it.
        #expect(executesInMemory(JMDictFTSIndex.createSQL(pinned: false)))
        #expect(SQLiteDatabase.accepts(JMDictFTSIndex.createSQL(pinned: false)))
    }

    @Test("the capability probe agrees with executing the pinned declaration")
    func capabilityProbeMatchesExecution() {
        // On a host whose SQLite predates the option this is false because the
        // statement itself is rejected — which is exactly what the probe has
        // to see. No version arithmetic stands between the two, and the oracle
        // is SQLite's C API rather than the probe itself.
        let executed = executesInMemory(JMDictFTSIndex.createSQL(pinned: true))

        #expect(SQLiteDatabase.supportsTrigramDiacriticPin == executed)
        #expect(SQLiteDatabase.accepts(JMDictFTSIndex.createSQL(pinned: true)) == executed)
    }

    @Test("availability is the verdict on the declaration the build runs")
    func availabilityMatchesResolvedDeclaration() {
        #expect(JMDictFTSIndex.isAvailable == executesInMemory(JMDictFTSIndex.createSQL))
    }

    // MARK: - Fold equivalence

    @Test("the fallback declaration answers with exactly the pinned fold")
    func fallbackPreservesThePinnedFold() throws {
        let glosses = ["École", "café au lait", "school"]
        let phrases = ["éco", "caf", "eco", "sch"]
        // The fallback expectations run on every host: it is the declaration a
        // host that cannot execute the pinned form ships, so its fold has to be
        // verified there too. Only the comparison against the pinned answers
        // needs a host that can build the pinned declaration.
        let fallback = try #require(
            inMemoryAnswers(
                declaration: JMDictFTSIndex.fallbackCreateSQL, glosses: glosses, phrases: phrases
            )
        )

        // The fold is case-insensitive and keeps diacritics: `éco` and `caf`
        // reach the accented glosses, while the diacritic-stripped `eco`
        // reaches neither. Dropping `remove_diacritics 0` would make it match.
        #expect(fallback["éco"] == true)
        #expect(fallback["caf"] == true)
        #expect(fallback["eco"] == false)
        #expect(fallback["sch"] == true)

        if executesInMemory(JMDictFTSIndex.pinnedCreateSQL) {
            let pinned = try #require(
                inMemoryAnswers(
                    declaration: JMDictFTSIndex.pinnedCreateSQL, glosses: glosses, phrases: phrases
                )
            )
            // One index shape serves both declarations, so they have to fold
            // queries identically: a database an older host built can be
            // adopted by a newer one, and the reverse, without changing recall.
            #expect(pinned == fallback)
            #expect(pinned["éco"] == true)
            #expect(pinned["caf"] == true)
            #expect(pinned["eco"] == false)
            #expect(pinned["sch"] == true)
        }
    }

    // MARK: - accepts negative probes

    @Test("a statement that does not prepare is rejected")
    func invalidStatementIsRejected() {
        let invalid = "this is not sql at all"

        #expect(executesInMemory(invalid) == false)
        #expect(SQLiteDatabase.accepts(invalid) == false)
    }

    @Test("a declaration whose tokenizer is unknown is rejected")
    func unknownTokenizerIsRejected() {
        // A structurally valid FTS5 declaration whose tokenizer name is not
        // registered: the name resolves only when the statement runs, so a
        // prepare-only capability probe would accept it by mistake. The
        // rejection has to land on every host, since the tokenizer exists
        // nowhere.
        let declaration = """
        CREATE VIRTUAL TABLE tokenizer_probe USING fts5(
          probe, tokenize='definitely_not_a_tokenizer')
        """

        #expect(executesInMemory(declaration) == false)
        #expect(SQLiteDatabase.accepts(declaration) == false)
    }

    // MARK: - Usability

    @Test("an indexed fixture is usable")
    func indexedFixtureIsUsable() throws {
        guard JMDictFTSIndex.isAvailable else {
            try Test.cancel("this host's SQLite cannot build the gloss index")
        }
        let built = try JMDictFixtureDatabase.build()
        defer { built.remove() }

        #expect(JMDictFTSIndex.isUsable(at: built.url))
        let database = try SQLiteDatabase(path: built.url.path)
        defer { database.close() }
        #expect(try JMDictFTSIndex.isUsable(in: database))
    }

    @Test("an indexless copy is not usable")
    func indexlessCopyIsNotUsable() throws {
        guard JMDictFTSIndex.isAvailable else {
            try Test.cancel("this host's SQLite cannot build the gloss index")
        }
        let built = try JMDictFixtureDatabase.build()
        defer { built.remove() }
        let indexless = try copyDroppingIndex(built)
        defer { try? FileManager.default.removeItem(at: indexless) }

        #expect(JMDictFTSIndex.isPresent(at: indexless) == false)
        #expect(JMDictFTSIndex.isUsable(at: indexless) == false)
    }

    @Test("a stale stamp is not usable even though the index table is present")
    func staleStampIsNotUsable() throws {
        guard JMDictFTSIndex.isAvailable else {
            try Test.cancel("this host's SQLite cannot build the gloss index")
        }
        let built = try JMDictFixtureDatabase.build()
        defer { built.remove() }
        let database = try SQLiteDatabase.writable(path: built.url.path)
        defer { database.close() }
        try database.execute("PRAGMA user_version = 999")

        // The table is still there and still answers; only the stamp moved, so
        // presence is false while the raw answering probe is true. Usability
        // requires both halves.
        #expect(JMDictFTSIndex.isPresent(at: built.url) == false)
        #expect(JMDictFTSIndex.answers(at: built.url))
        #expect(JMDictFTSIndex.isUsable(at: built.url) == false)
    }

    @Test("a missing path is not usable")
    func missingPathIsNotUsable() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimidasu-fts-missing-\(UUID().uuidString).sqlite")

        #expect(JMDictFTSIndex.isUsable(at: missing) == false)
    }

    // MARK: - Version reporting

    @Test("reports the linked SQLite's own version", Tier0Trait())
    func libraryVersionMatchesSQLite() {
        // The two reads come from the same linked library, so they have to
        // describe the same release: a hard-coded string or a mismatched
        // number would name a version no statement actually ran under.
        let parts = SQLiteDatabase.libraryVersion
            .split(separator: ".")
            .compactMap { part in Int(part) }
        let major = parts.first ?? 0
        let minor = parts.dropFirst().first ?? 0
        let patch = parts.dropFirst(2).first ?? 0

        #expect(SQLiteDatabase.libraryVersionNumber > 0)
        #expect(!SQLiteDatabase.libraryVersion.isEmpty)
        #expect(
            SQLiteDatabase.libraryVersionNumber == major * 1_000_000 + minor * 1000 + patch,
            "the numeric version must encode the version the linked library reports"
        )
    }

    @Test("an index failure names the host versions")
    func failureReasonNamesHostVersions() {
        let error = SQLiteDatabase.Error.sqlite(
            code: 1, message: "error in tokenizer constructor"
        )

        let reason = DictionaryStore.indexBuildFailureReason(error)

        #expect(reason.contains("SQLite error 1: error in tokenizer constructor"))
        #expect(reason.contains(SQLiteDatabase.libraryVersion))
        #expect(reason.contains(Self.expectedMacOSVersionText()))
        #expect(!reason.contains(ProcessInfo.processInfo.operatingSystemVersionString))
        #expect(!reason.contains("(Build"))
        // The wrapper hides the real cause, so the rejection of a tokenizer
        // option is the one failure that gets the reading of it spelled out.
        #expect(reason.contains("too old for the search index"))
    }

    @Test("only the tokenizer wrapper gets the version hint")
    func failureReasonOmitsHintForOtherFaults() {
        let error = SQLiteDatabase.Error.sqlite(
            code: 8, message: "attempt to write a readonly database"
        )

        let reason = DictionaryStore.indexBuildFailureReason(error)

        #expect(reason.contains("SQLite error 8: attempt to write a readonly database"))
        #expect(reason.contains(Self.expectedMacOSVersionText()))
        #expect(!reason.contains(ProcessInfo.processInfo.operatingSystemVersionString))
        #expect(reason.contains(SQLiteDatabase.libraryVersion))
        #expect(reason.contains("too old for the search index") == false)
    }

    @Test("a non-SQLite failure still names the host versions")
    func failureReasonCoversUnknownErrors() {
        struct UnexpectedFailure: Error {}

        let reason = DictionaryStore.indexBuildFailureReason(UnexpectedFailure())

        #expect(reason.contains(Self.expectedMacOSVersionText()))
        #expect(!reason.contains(ProcessInfo.processInfo.operatingSystemVersionString))
        #expect(reason.contains(SQLiteDatabase.libraryVersion))
        #expect(reason.contains("too old for the search index") == false)
    }

    @Test("the card-ready host text names the macOS release without the build number")
    func hostDescriptionIsUserFacing() {
        let description = DictionaryStore.hostDescription

        #expect(
            description
                == "\(Self.expectedMacOSVersionText()), SQLite \(SQLiteDatabase.libraryVersion)"
        )
        #expect(!description.contains("Version "))
        #expect(!description.contains("(Build"))
        #expect(!description.contains(ProcessInfo.processInfo.operatingSystemVersionString))
    }

    // MARK: - Helpers

    /// The user-facing macOS text `DictionaryStore` composes: the structured
    /// version, with no "Version" word and no build number.
    private static func expectedMacOSVersionText() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        guard version.patchVersion > 0 else {
            return "macOS \(version.majorVersion).\(version.minorVersion)"
        }
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// A copy of `built` with the gloss index dropped, so the database is
    /// valid but carries none.
    private func copyDroppingIndex(_ built: JMDictFixtureDatabase.Built) throws -> URL {
        let indexless = built.url.deletingLastPathComponent()
            .appendingPathComponent("indexless-\(UUID().uuidString).sqlite")
        try FileManager.default.copyItem(at: built.url, to: indexless)
        let database = try SQLiteDatabase.writable(path: indexless.path)
        defer { database.close() }
        try database.execute(JMDictFTSIndex.dropSQL)
        return indexless
    }

    /// Runs `ddl` through SQLite's C API directly — independent of
    /// `SQLiteDatabase.accepts`, so the probe is checked against an oracle
    /// rather than against itself.
    private func executesInMemory(_ ddl: String) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            ":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        ) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            return false
        }
        defer { sqlite3_close_v2(handle) }
        return sqlite3_exec(handle, ddl, nil, nil, nil) == SQLITE_OK
    }

    /// The answers a throwaway in-memory gloss index built from `declaration`
    /// over `glosses` gives for each of `phrases`: true when at least one row
    /// matches. nil when the declaration or a row fails to execute.
    ///
    /// Through SQLite's C API like `executesInMemory`, so the two declarations
    /// are compared against the library itself rather than through the app's
    /// wrapper.
    private func inMemoryAnswers(
        declaration: String, glosses: [String], phrases: [String]
    ) -> [String: Bool]? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            ":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        ) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            return nil
        }
        defer { sqlite3_close_v2(handle) }
        guard sqlite3_exec(handle, declaration, nil, nil, nil) == SQLITE_OK else {
            return nil
        }
        for (rowid, gloss) in glosses.enumerated() {
            let insert = """
            INSERT INTO \(JMDictFTSIndex.tableName)(rowid, gloss)
            VALUES (\(rowid + 1), '\(gloss)')
            """
            guard sqlite3_exec(handle, insert, nil, nil, nil) == SQLITE_OK else {
                return nil
            }
        }
        var answers: [String: Bool] = [:]
        for phrase in phrases {
            answers[phrase] = inMemoryMatches(phrase, in: handle)
        }
        return answers
    }

    /// Whether `phrase` matches a row of an in-memory index on `handle`.
    private func inMemoryMatches(_ phrase: String, in handle: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            handle,
            "SELECT 1 FROM \(JMDictFTSIndex.tableName) WHERE \(JMDictFTSIndex.tableName) MATCH ?1 LIMIT 1",
            -1, &statement, nil
        ) == SQLITE_OK, let statement else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        let quoted = JMDictFTSIndex.phrase(phrase)
        sqlite3_bind_text(statement, 1, quoted, -1, sqliteTransient)
        return sqlite3_step(statement) == SQLITE_ROW
    }
}

/// `IndexError` reaches the user through the dictionary card's body, which
/// renders `localizedDescription`: without `LocalizedError` it would read as
/// the opaque default `(Mimidasu.JMDictFTSIndex.IndexError error 0.)`.
@Suite("JMDictFTSIndex error reporting", Tier2Trait())
struct JMDictFTSIndexErrorTests {
    @Test("a corpus overflow names the corpus fault and the addressed limit")
    func senseCountOverflowIsActionable() throws {
        let error = JMDictFTSIndex.IndexError.senseCountOverflow(maxOrd: 129)
        let description = try #require(error.errorDescription)

        // `maxOrd` is the largest 0-based sense, so the offending entry carries
        // 130 senses, and the encoding addresses `ordStride` (0…127) of them.
        #expect(description.contains("130 senses"))
        #expect(description.contains("can address at most \(JMDictFTSIndex.ordStride) per entry"))
        #expect(description.contains("corpus"))
        #expect(description.contains("Rebuild the dictionary artifact"))
        #expect(error.localizedDescription == description)
        #expect(!error.localizedDescription.contains("couldn't be completed"))
    }
}
