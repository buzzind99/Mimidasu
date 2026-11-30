import Foundation
import Synchronization

/// Manages the local dictionary files the annotation and lookup layers read.
/// Both artifacts ship compressed in the app bundle and are decompressed once
/// through the runtime's prepare FFI on first launch — no network, no build
/// step. The tokenizer dictionary (`system.dic.zst` → `ipadic.dic`) is
/// unversioned; the JMDict lookup database (`jmdict-<tag>.<rev>.sqlite.zst` →
/// `jmdict-<tag>.<rev>.sqlite`) carries the pin tag + build revision in its
/// filename, which is the
/// staleness key: an app update shipping a new pin stages a *new* file and
/// stale ones are removed after the next successful promote.
///
/// Sendable by construction: the mutable state is two `Mutex`ed fields —
/// `phases` and `jmdictIndexDegradation` — and store operations run on the
/// serial `queue` (see the `Phase` comment below: the queue is the coalescing
/// point, the mutexes make the store compiler-checked Sendable). The
/// degradation field is written on the store queue and read from the main
/// actor, so its mutex is also what makes that cross-actor read safe.
final class DictionaryStore: Sendable {
    static let shared = DictionaryStore()

    enum DictionaryStoreError: LocalizedError, Equatable {
        case libraryUnavailable
        case bundledDictionaryMissing
        case bundledJMDictMissing
        case prepareFailed(returnCode: Int32)
        case smokeTestFailed(reason: String)
        /// The derived gloss index could not be built on a host whose SQLite
        /// can create it — a truncated artifact, a full disk mid-insert, an
        /// I/O error. Its own case rather than the smoke query's, because the
        /// failure is detected before the smoke check runs and is not that
        /// check's to report; both are the same user-facing outcome, a failed
        /// prepare that retries next launch. The reason names the host's macOS
        /// and SQLite versions, so an old system SQLite reads differently from
        /// a disk fault.
        case indexBuildFailed(reason: String)

        var errorDescription: String? {
            switch self {
            case .libraryUnavailable:
                "Dictionary runtime library not found; the dictionary cannot be installed."
            case .bundledDictionaryMissing:
                "Bundled system.dic.zst not found in the app bundle."
            case .bundledJMDictMissing:
                "Bundled \(JMDictPin.bundledFileName) not found in the app bundle."
            case let .prepareFailed(returnCode):
                "Dictionary decompression failed (return code \(returnCode))."
            case let .smokeTestFailed(reason):
                "Dictionary failed its smoke query: \(reason)."
            case let .indexBuildFailed(reason):
                "Dictionary index could not be built: \(reason)."
            }
        }
    }

    // MARK: - Locations

    static let dictionaryFileName = "ipadic.dic"

    #if DEBUG
        /// Anchors the scripts' checkout-relative artifacts (`local/`,
        /// `build/`, `models/`) to the repo root. The process working
        /// directory is not the checkout under `xcodebuild test`, so plain
        /// CWD-relative fallbacks silently miss there; `#filePath` is the
        /// compiled source path, which for a debug checkout lives inside the
        /// repo. Release never consults this — it sees app-bundle paths only.
        private static let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Dictionary/
            .deletingLastPathComponent() // Mimidasu/
            .deletingLastPathComponent() // checkout root

        static func debugRepoURL(_ checkoutRelativePath: String) -> URL {
            repoRoot.appendingPathComponent(checkoutRelativePath)
        }
    #endif

    /// Where prepared artifacts land. Debug checkouts keep everything inside
    /// the repo's gitignored `build/` — tests and dev runs never write to the
    /// user's home directory; release builds use the per-user Application
    /// Support location.
    static var defaultDestinationDirectory: URL {
        #if DEBUG
            debugRepoURL("build/prepared/dictionaries")
        #else
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return base.appendingPathComponent("Mimidasu/dictionaries", isDirectory: true)
        #endif
    }

    static var defaultDictionaryURL: URL {
        defaultDestinationDirectory.appendingPathComponent(dictionaryFileName)
    }

    /// The prepared JMDict database. The versioned filename comes straight
    /// from the pin constants (`JMDictPin.preparedFileName`) — the same
    /// constants `scripts/build_dictionary.sh` asserts against, so the two can
    /// never silently drift.
    static var defaultJMDictURL: URL {
        defaultDestinationDirectory.appendingPathComponent(JMDictPin.preparedFileName)
    }

    /// The bundled compressed tokenizer dictionary. Release builds look in
    /// the app bundle only; debug checkouts fall back to the copy fetched by
    /// `scripts/build_tokenizer.sh` under `local/dictionaries/` (anchored to
    /// the checkout root) so first-launch can be exercised before bundling
    /// lands.
    static var defaultBundledSource: URL? {
        bundledOrDebug(
            resource: "system", ext: "dic.zst",
            debugPath: "local/dictionaries/ipadic-mecab-2_7_0/system.dic.zst"
        )
    }

    /// The bundled compressed JMDict artifact, same split as
    /// `defaultBundledSource` but from `scripts/build_dictionary.sh`'s output.
    static var defaultBundledJMDictSource: URL? {
        bundledOrDebug(
            resource: JMDictPin.preparedFileName, ext: "zst",
            debugPath: "local/dictionaries/\(JMDictPin.bundledFileName)"
        )
    }

    /// Bundled-resource lookup with the shared debug-checkout fallback:
    /// release builds see the app bundle only, debug checkouts fall back to
    /// the copy the build scripts leave under `local/dictionaries/`, anchored
    /// to the checkout root (see `repoRoot`).
    private static func bundledOrDebug(
        resource: String, ext: String, debugPath: String
    ) -> URL? {
        if let bundled = Bundle.main.url(forResource: resource, withExtension: ext) {
            return bundled
        }
        #if DEBUG
            return debugRepoURL(debugPath)
        #else
            return nil
        #endif
    }

    /// The prepared dictionary, or nil when it still needs preparing.
    /// Resolution order: `MIMIDASU_DICT` env override (debug), the Application
    /// Support location, the dev-checkout `models/ipadic.dic` (debug —
    /// `models/` is gitignored). An existing dictionary always wins so
    /// prepare() never re-prepares.
    static func resolve() -> URL? {
        resolve(
            environment: ProcessInfo.processInfo.environment,
            fileExists: { url in FileManager.default.fileExists(atPath: url.path) }
        )
    }

    /// Injectable core of `resolve()`: first candidate whose existence check
    /// passes; nil when none exist.
    static func resolve(environment: [String: String], fileExists: (URL) -> Bool) -> URL? {
        resolve(
            environmentKey: "MIMIDASU_DICT", defaultURL: defaultDictionaryURL,
            debugCheckoutPath: "models/\(dictionaryFileName)",
            environment: environment, fileExists: fileExists
        )
    }

    /// The prepared JMDict database, or nil when it still needs preparing.
    /// Resolution lives in `PreparedJMDict`; this facade keeps the existing
    /// test call sites on one entry point.
    static func resolveJMDict() -> URL? {
        PreparedJMDict.resolve()?.url
    }

    /// Injectable core of `resolveJMDict()`; the resolution order lives in
    /// `PreparedJMDict`.
    static func resolveJMDict(environment: [String: String], fileExists: (URL) -> Bool) -> URL? {
        PreparedJMDict.resolve(environment: environment, fileExists: fileExists)?.url
    }

    private static func resolve(
        environmentKey: String, defaultURL: URL, debugCheckoutPath: String,
        environment: [String: String], fileExists: (URL) -> Bool
    ) -> URL? {
        var candidates: [URL] = []
        #if DEBUG
            if let override = environment[environmentKey], !override.isEmpty {
                candidates.append(URL(fileURLWithPath: override))
            }
        #endif
        candidates.append(defaultURL)
        #if DEBUG
            candidates.append(debugRepoURL(debugCheckoutPath))
        #endif
        return candidates.first(where: fileExists)
    }

    // MARK: - Prepare

    /// Word certain to tokenize with a reading in any IPADIC build and carry
    /// a JMDict entry in any pin; both smoke queries require it to answer.
    private static let smokeWord = "学生"

    /// Queue-confined lifecycle, one phase per artifact. There is no
    /// `.preparing` state: every access happens on the serial queue, so
    /// concurrent prepare() calls simply line up behind the in-flight
    /// decompression and observe its outcome — that *is* the coalescing.
    private enum Phase {
        case idle
        case done(URL)
    }

    private struct Phases {
        var ipadic: Phase = .idle
        var jmDict: Phase = .idle
    }

    private let queue = DispatchQueue(label: "mimidasu.DictionaryStore", qos: .utility)
    private let bundledSource: URL?
    private let bundledJMDictSource: URL?
    private let destinationDirectory: URL
    private let ffi: DictionaryFFI?
    /// Whether this host's SQLite can create the gloss index. Resolved once
    /// per process from the declaration the build would run; injectable so
    /// both the build degradation and the adoption verdict are exercisable on
    /// a host that can create one.
    private let glossIndexAvailable: Bool
    /// Whether a database this store just prepared carries a gloss index this
    /// process can query. Injectable so the post-prepare verdict can be driven
    /// to either answer — the transient re-probe failure it has to classify is
    /// otherwise unreachable on a host whose promotion built a good index —
    /// while the default is the real probe.
    private let indexUsable: @Sendable (URL) -> Bool
    private let phases = Mutex(Phases())
    /// Why the adopted JMDict database has no queryable gloss index, or nil
    /// when the last successful prepare (or adoption) found one. The search
    /// advisory reads it, at launch and at session start: the store is the one
    /// place that knows both the verdict and the host capability that explains
    /// it.
    private let jmdictIndexDegradation = Mutex<String?>(nil)

    /// `ffi`, the locations, and the two index verdicts are injectable for
    /// tests; defaults resolve the real runtime, locations, capability, and
    /// post-prepare probe. Loading the library at init is cheap (dlopen
    /// refcounts) and keeps prepare() free of lazy-binding races.
    init(
        bundledSource: URL? = DictionaryStore.defaultBundledSource,
        bundledJMDictSource: URL? = DictionaryStore.defaultBundledJMDictSource,
        destinationDirectory: URL = DictionaryStore.defaultDestinationDirectory,
        ffi: DictionaryFFI? = DictionaryFFI.load(),
        glossIndexAvailable: Bool = JMDictFTSIndex.isAvailable,
        indexUsable: @escaping @Sendable (URL) -> Bool = { url in
            JMDictFTSIndex.isUsable(at: url)
        }
    ) {
        self.bundledSource = bundledSource
        self.bundledJMDictSource = bundledJMDictSource
        self.destinationDirectory = destinationDirectory
        self.ffi = ffi
        self.glossIndexAvailable = glossIndexAvailable
        self.indexUsable = indexUsable
    }

    /// Decompresses the bundled model if the dictionary does not exist yet;
    /// no-op afterwards. Concurrent callers coalesce on the single
    /// decompression — later callers suspend behind the in-flight work on the
    /// store's serial queue and observe its outcome. Throws when the artifact
    /// is missing, the runtime library is unavailable, or the decompress
    /// fails — callers silently degrade to plain text and may retry (next
    /// launch or a later call).
    func prepare() async throws -> URL {
        try await run(.tokenizer)
    }

    /// JMDict counterpart of `prepare()`: decompresses the bundled
    /// `jmdict-<tag>.<rev>.sqlite.zst` into the versioned destination, smoke-queries
    /// it through the JMDict lookup engine, and promotes it into place. The
    /// versioned filename is the staleness key — a new pin stages a new file
    /// and stale `jmdict-*.sqlite` artifacts from earlier pins are removed
    /// after a successful promote. Same coalescing: concurrent callers line
    /// up on the store's serial queue.
    func prepareJMDict() async throws -> URL {
        try await run(.jmDict)
    }

    /// Whether the JMDict database installed for this process has no
    /// **queryable** gloss index — ordinarily because this host's SQLite
    /// cannot create one. Stable for the process: the capability is fixed, so
    /// a retry cannot add the index, and the dictionary stays usable without
    /// it.
    ///
    /// Convenience over `jmdictIndexDegradationReason`: the advisory surface
    /// publishes that reason so the card can name the host, and this flag is
    /// the boolean shape of the same state for callers that only branch on it.
    var isJMDictSearchDegraded: Bool {
        jmdictIndexDegradation.withLock { reason in reason != nil }
    }

    /// Why the installed JMDict database has no queryable gloss index, or nil
    /// when it has one. Names the host versions, so an advisory or a log line
    /// can say which Mac cannot search.
    var jmdictIndexDegradationReason: String? {
        jmdictIndexDegradation.withLock { reason in reason }
    }

    /// One prepared artifact: its phase slot, destination filename, bundled
    /// source, and smoke check. Drives the shared prepare pipeline so the two
    /// artifacts differ only in these values.
    private enum Artifact: Equatable {
        case tokenizer
        case jmDict

        var destinationFileName: String {
            switch self {
            case .tokenizer: DictionaryStore.dictionaryFileName
            case .jmDict: JMDictPin.preparedFileName
            }
        }

        var missingSourceError: DictionaryStoreError {
            switch self {
            case .tokenizer: .bundledDictionaryMissing
            case .jmDict: .bundledJMDictMissing
            }
        }

        var phaseKeyPath: WritableKeyPath<Phases, Phase> {
            switch self {
            case .tokenizer: \.ipadic
            case .jmDict: \.jmDict
            }
        }

        var sourceKeyPath: KeyPath<DictionaryStore, URL?> {
            switch self {
            case .tokenizer: \.bundledSource
            case .jmDict: \.bundledJMDictSource
            }
        }
    }

    /// Dispatches onto the serial queue and awaits the outcome. Coalesces
    /// concurrent callers behind the phase check: a prepared artifact (done
    /// phase, or an earlier launch's file) is adopted; otherwise it is staged
    /// and promoted. A failed prepare resets the phase so a later call
    /// retries.
    private func run(_ artifact: Artifact) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let phase = self.phases.withLock { current in
                    current[keyPath: artifact.phaseKeyPath]
                }
                if case let .done(url) = phase {
                    continuation.resume(returning: url)
                    return
                }
                let destination = self.destinationDirectory
                    .appendingPathComponent(artifact.destinationFileName)
                if FileManager.default.fileExists(atPath: destination.path), self.isAdoptable(artifact, at: destination) {
                    // Prepared by an earlier launch: adopt it, don't re-decompress.
                    self.setPhase(artifact, to: .done(destination))
                    self.afterPrepare(artifact, promoted: destination)
                    continuation.resume(returning: destination)
                    return
                }
                do {
                    let url = try self.prepareArtifact(artifact, destination: destination)
                    self.afterPrepare(artifact, promoted: url)
                    self.setPhase(artifact, to: .done(url))
                    continuation.resume(returning: url)
                } catch {
                    // Retryable: a later prepare (or next launch) starts over.
                    self.setPhase(artifact, to: .idle)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Serial-queue runs only (the queue is the coalescing point — see
    /// `Phase`); the mutex keeps `phases` compiler-checked Sendable.
    private func setPhase(_ artifact: Artifact, to phase: Phase) {
        phases.withLock { current in
            current[keyPath: artifact.phaseKeyPath] = phase
        }
    }

    /// Whether a file already at the destination can be adopted as-is: the
    /// tokenizer needs only to exist, and the JMDict verdict is
    /// `PreparedJMDict`'s. The host capability is this store's injected
    /// verdict, not the process-wide probe, so a store built for a host that
    /// cannot create the index takes the adopt branch on an index-less
    /// database.
    private func isAdoptable(_ artifact: Artifact, at url: URL) -> Bool {
        switch artifact {
        case .tokenizer: true
        case .jmDict: PreparedJMDict.isAdoptable(at: url, available: glossIndexAvailable)
        }
    }

    /// Post-promote hook: the JMDict artifact's versioned filename is its
    /// staleness key, so stale artifacts from earlier pins are swept after
    /// each successful promote or adoption. The tokenizer artifact has no
    /// version to sweep.
    private func afterPrepare(_ artifact: Artifact, promoted url: URL) {
        guard artifact == .jmDict else { return }
        recordJMDictIndexState(at: url)
        removeLegacyJMDictArtifacts(keeping: url)
    }

    /// Records whether the database this process just adopted or promoted
    /// carries a gloss index **this process can query**, and why not when it
    /// does not — but only names the host as the cause when the injected
    /// `glossIndexAvailable` says this Mac cannot create the index in the
    /// first place. `isUsable` rather than `isPresent`: an index can be
    /// present under the current stamp and still fail every query (one built
    /// by a different SQLite tier), and the search stage will see exactly
    /// that, so the degradation record has to agree with the stage. On a host
    /// that *can* create the index, adoption required a usable one and
    /// promotion built and verified one, so a false re-probe here is a
    /// transient failure of the probe and records no host-blaming reason. Both
    /// verdicts are injected, so this classification is exercisable whatever
    /// the host's SQLite can build. The written
    /// `jmdictIndexDegradationReason` is what the advisory surface publishes —
    /// after a session start's preparation and after the launch-time
    /// preparation — because the store is the one place that knows both the
    /// verdict and the host capability behind it.
    private func recordJMDictIndexState(at url: URL) {
        let degradation = Self.recordedDegradation(
            usable: indexUsable(url),
            hostCanBuildIndex: glossIndexAvailable
        )
        jmdictIndexDegradation.withLock { stored in stored = degradation }
    }

    /// The reason to record for a prepare's post-hoc verdict, or nil when there
    /// is none. Only the capability class names the host: on a host that *can*
    /// create the index, adoption required a usable one and promotion built and
    /// verified one, so an unusable re-probe is a transient failure of the
    /// probe — recording `indexUnavailableReason` would pin a host-capability
    /// verdict on a Mac that just created the index. Pure so the verdict table
    /// is testable without a transient I/O failure; the caller runs it on the
    /// store queue.
    static func recordedDegradation(usable: Bool, hostCanBuildIndex: Bool) -> String? {
        if usable {
            return nil
        }
        guard !hostCanBuildIndex else {
            print(
                "[dictionary-store] gloss index re-probe failed after a verified prepare; not recording host degradation"
            )
            return nil
        }
        return indexUnavailableReason
    }

    /// Runs on the serial queue. Stages a private copy of the artifact's zst
    /// and decompresses it into a private temp directory, smoke-checks the
    /// result, and only then promotes it into place — a failure at any stage
    /// leaves no partial file at the destination.
    private func prepareArtifact(_ artifact: Artifact, destination: URL) throws -> URL {
        guard let source = self[keyPath: artifact.sourceKeyPath] else {
            throw artifact.missingSourceError
        }
        guard let ffi else {
            throw DictionaryStoreError.libraryUnavailable
        }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("mimidasu-dictionary-prepare-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        // The FFI reads the zst from disk; stage a private copy so the
        // decompress neither touches the bundle nor aliases the caller's file.
        let stagedZst = staging.appendingPathComponent("artifact.zst")
        try fm.copyItem(at: source, to: stagedZst)
        let stagedArtifact = staging.appendingPathComponent(artifact.destinationFileName)

        let returnCode = ffi.prepare(stagedZst.path, stagedArtifact.path)
        guard returnCode == 0 else {
            throw DictionaryStoreError.prepareFailed(returnCode: returnCode)
        }
        // The gloss index is derived here, on the staged copy, before the smoke
        // check — so the smoke check exercises the path the app will actually
        // run and a silently-empty index fails the promote instead of shipping.
        // Only the JMDict artifact has one: the tokenizer dictionary is not a
        // SQLite database at all, and handing it to the index builder is a
        // guaranteed `file is not a database`.
        let indexed = artifact == .jmDict ? try indexJMDict(stagedArtifact) : false
        try smoke(artifact, stagedArtifact, indexed: indexed, ffi: ffi)

        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: stagedArtifact, to: destination)
        return destination
    }

    /// The artifact-specific smoke check. The tokenizer opens the staged
    /// dictionary through the FFI; the JMDict database goes through the
    /// lookup engine (`学生` must hit ≥1 entry in both).
    private func smoke(
        _ artifact: Artifact, _ stagedArtifact: URL,
        indexed: Bool, ffi: DictionaryFFI
    ) throws {
        switch artifact {
        case .tokenizer: try smokeQuery(stagedArtifact, ffi: ffi)
        case .jmDict: try smokeQueryJMDict(stagedArtifact, indexed: indexed)
        }
    }

    /// Builds the gloss index over a staged JMDict database, and reports
    /// success only after confirming the index is there.
    ///
    /// Two failure classes, deliberately not treated alike.
    ///
    /// A host whose SQLite cannot create the resolved index declaration is an
    /// environmental degradation: the dictionary is perfectly usable and the
    /// only casualty is Latin gloss search, so it is logged, recorded as a
    /// degradation, and promoted without one rather than costing the user their
    /// dictionary. `glossIndexAvailable` carries that verdict — it executes the
    /// same declaration the build would run, so it cannot be fooled by a
    /// library that merely has FTS5. That is also why `smokeQueryJMDict` only
    /// asserts an index when one was built.
    ///
    /// A corpus that does not fit the `rowid` pack is not a degradation, it is
    /// a schema violation: promoting it would alias rowids and hand the stage
    /// another entry's gloss, silently and on every query. That fails the
    /// prepare, discards the staging directory, and retries next launch — the
    /// correct outcome, because there is no degraded-but-useful version of it.
    ///
    /// It is also the only index built here: the case-headword index ships
    /// inside the artifact (`JMDictCaseIndex`), and its absence would be a
    /// latency-only degradation the promote tolerates.
    ///
    /// Every *other* failure is transient — a full disk mid-insert of the
    /// ~140 MB index, an I/O error — and is rethrown rather than degraded.
    /// Swallowing it would promote an index-less database that `isAdoptable`
    /// then rejects on every later launch (the host can create the index, so
    /// it is not optional), so the store would decompress, fail, and promote
    /// again forever, silently. Failing the prepare is loud, retryable, and
    /// leaves the destination untouched.
    ///
    /// So is a return that leaves no current index. `build` writes the stamp
    /// last, so this should be unreachable; if it ever happens, promotion must
    /// fail loudly for the same reason and never record the host-capability
    /// degradation — that would tell every later launch this Mac cannot create
    /// an index it just created.
    private func indexJMDict(_ stagedArtifact: URL) throws -> Bool {
        guard glossIndexAvailable else {
            // The derived index is not part of the install: the database still
            // answers lookups and furigana, and only the gloss stage is gone.
            print("[dictionary-store] gloss index unavailable: \(Self.indexUnavailableReason)")
            return false
        }
        do {
            try JMDictFTSIndex.build(at: stagedArtifact)
        } catch let error as JMDictFTSIndex.IndexError {
            throw error
        } catch {
            throw DictionaryStoreError.indexBuildFailed(
                reason: Self.indexBuildFailureReason(error)
            )
        }
        guard JMDictFTSIndex.isPresent(at: stagedArtifact) else {
            throw DictionaryStoreError.indexBuildFailed(
                reason: "gloss index missing after build (\(Self.hostDescription))"
            )
        }
        return true
    }

    /// Proves the freshly decompressed dictionary is openable and actually
    /// answers queries: the smoke word must tokenize with a non-null reading
    /// (an open-but-corrupt dictionary would not be caught by open alone).
    private func smokeQuery(_ dicURL: URL, ffi: DictionaryFFI) throws {
        guard let handle = ffi.open(dicURL.path) else {
            throw DictionaryStoreError.smokeTestFailed(reason: "open returned null")
        }
        defer { ffi.free(handle) }
        guard let tokens = ffi.tokenize(handle, Self.smokeWord) else {
            throw DictionaryStoreError.smokeTestFailed(reason: "tokenize returned null")
        }
        guard tokens.contains(where: { token in token.reading != nil }) else {
            throw DictionaryStoreError.smokeTestFailed(
                reason: "no reading for \(Self.smokeWord)"
            )
        }
    }

    /// JMDict smoke check, delegated to the JMDict lookup engine: the smoke
    /// word must hit at least one entry in the staged database. A corrupt or
    /// truncated database surfaces here as the lookup's SQLite error, not as
    /// a silent pass (the shared open probes the file before any query runs).
    ///
    /// When an index was built it must also *answer* — a present-but-empty
    /// `gloss_fts` passes every schema probe and then returns nothing for every
    /// query, which is indistinguishable from a word that has no gloss.
    /// `indexed` is false only where this host's SQLite cannot create the
    /// index, which `indexJMDict` has already logged and recorded.
    private func smokeQueryJMDict(_ databaseURL: URL, indexed: Bool) throws {
        let lookup = JMDictLookup(resolveDatabase: { databaseURL })
        do {
            guard try lookup.lookup(LookupCandidate(text: Self.smokeWord)) != nil else {
                throw DictionaryStoreError.smokeTestFailed(
                    reason: "no entry for \(Self.smokeWord)"
                )
            }
        } catch let error as DictionaryError {
            throw DictionaryStoreError.smokeTestFailed(reason: error.localizedDescription)
        }
        guard indexed else { return }
        guard JMDictFTSIndex.answers(at: databaseURL) else {
            throw DictionaryStoreError.smokeTestFailed(reason: "gloss index answers nothing")
        }
    }

    /// The versioned filename is the staleness key: after a successful
    /// promote (or adoption), any other prepared `jmdict-*.sqlite` in the
    /// destination directory is a stale artifact from an earlier pin and is
    /// removed — best-effort, a failed cleanup must never fail the prepare.
    private func removeLegacyJMDictArtifacts(keeping current: URL) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: destinationDirectory, includingPropertiesForKeys: nil
        ) else { return }
        for url in contents
            where url.lastPathComponent.hasPrefix(JMDictPin.artifactPrefix)
            && url.lastPathComponent.hasSuffix("." + JMDictPin.artifactExtension)
            && url.standardizedFileURL != current.standardizedFileURL
        {
            try? fm.removeItem(at: url)
        }
    }
}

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
        case let .sqlite(code, message): "SQLite error \(code): \(message)"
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
