import Foundation
@testable import Mimidasu

/// Installs the repo's prepared JMDict database into the debug destination
/// `DictionaryStore` promotes into (`build/prepared/dictionaries`), once,
/// when it is missing.
///
/// The test host's working directory is not the repo root, but the store's
/// debug fallbacks anchor on `#filePath`, so they still find the repo's
/// artifacts. Without this install, any code path taking
/// `ensureDictionaryReady`'s real default closures (the session-flow suite's
/// `start()`) would attempt a bundled-decompress of an app-bundle resource the
/// test build does not ship and fail the start. nil when the repo artifact is
/// unavailable — consumers disable themselves.
///
/// The install is the same promote the store performs (plain copy into the
/// default destination), so the debug destination only ever gains the exact
/// file a first launch would produce.
///
/// It copies the **dev artifact**, which carries the gloss and case-headword
/// indexes, rather than the raw ingestion output. The gloss stage has no
/// `LIKE` fallback, so an index-less database answers every Latin query with
/// zero rows — and that looks exactly like a database with no English
/// glosses, which is the kind of failure a test suite reports as a pass.
/// (The case-headword index rides inside both files, shipped by the
/// ingestion build.) When only the raw artifact exists the gloss index is
/// built onto the copy, since building it is what a first launch does anyway.
///
/// "Adoptable" is the app's own verdict: `PreparedJMDict.isAdoptable`, which
/// accepts a database with a usable gloss index, or — on a host whose SQLite
/// cannot build one — a database carrying the base JMDict schema. A
/// destination left behind by an older index schema (or whose index is present
/// but cannot answer) is therefore re-staged here exactly as a first launch
/// would re-stage it, and the guard after the copy/build re-applies the same
/// verdict. Returning nil instead would disable every live-gated suite
/// silently — a gate that passes without executing is worse than a red one.
enum InstalledJMDict {
    static let url: URL? = {
        let destination = DictionaryStore.defaultJMDictURL
        if FileManager.default.fileExists(atPath: destination.path),
           PreparedJMDict.isAdoptable(at: destination)
        {
            return destination
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dev = repoRoot.appendingPathComponent(JMDictPin.debugCheckoutPath)
        let raw = repoRoot.appendingPathComponent("build/\(JMDictPin.preparedFileName)")
        guard FileManager.default.fileExists(atPath: dev.path)
            || FileManager.default.fileExists(atPath: raw.path)
        else { return nil }
        // Stage beside the destination under a per-process name, then
        // replace atomically: parallel test clones installing at the
        // same moment must never observe a half-copied or missing file
        // at the shared destination.
        let staging = destination
            .deletingLastPathComponent()
            .appendingPathComponent(
                "\(destination.lastPathComponent).install-\(ProcessInfo.processInfo.processIdentifier)"
            )
        do {
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.copyItem(
                at: FileManager.default.fileExists(atPath: dev.path) ? dev : raw,
                to: staging
            )
            if !PreparedJMDict.isAdoptable(at: staging) {
                try JMDictFTSIndex.build(at: staging)
            }
            guard PreparedJMDict.isAdoptable(at: staging) else {
                try? FileManager.default.removeItem(at: staging)
                return nil
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(
                    destination, withItemAt: staging, backupItemName: nil, options: []
                )
            } else {
                do {
                    try FileManager.default.moveItem(at: staging, to: destination)
                } catch {
                    // A racing clone installed between the existence check
                    // and the move; fall back to the atomic replace so this
                    // clone adopts the shared destination instead of
                    // disabling its live suites.
                    _ = try FileManager.default.replaceItemAt(
                        destination, withItemAt: staging, backupItemName: nil, options: []
                    )
                }
            }
            guard PreparedJMDict.isAdoptable(at: destination) else { return nil }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
        return destination
    }()
}
