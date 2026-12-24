import CryptoKit
import Foundation
import Synchronization

/// Pinned-digest verification for the ASR GGUFs. Positive verdicts are cached
/// at two tiers so the multi-hundred-MB re-hash only runs when a file actually
/// changes (first resolve, re-download, or a dropped-in replacement): an
/// in-process hot set, and a store persisted to disk (`VerdictStore`) so
/// relaunches skip re-hashing too. Both key on (pin, path, size, modification
/// date), so every choice and every artifact pin coexists and a verdict can
/// never approve a different pin's bytes. A size or mtime change invalidates
/// the verdict and forces a re-hash.
///
/// Digest mismatches are also remembered in memory for the lifetime of the
/// store, keyed by the same (pin, path, size, mtime) tuple, so a foreign or
/// corrupt candidate is hashed once instead of on every refresh. Only a
/// cryptographic mismatch is remembered: read/I/O failures are never cached,
/// so a transient failure cannot poison a good file. Rejections are never
/// persisted and are dropped by `forget(path:)` or when a verdict for the
/// same key is recorded.
///
/// Residual risk (accepted): a file replaced at the same path with the
/// same size and modification date is trusted without re-hashing — the
/// same trust model as `ModelDownloader`, which trusts the file at the
/// well-known path after download-time verification.
enum ModelVerifier {
    /// User-facing copy for a file whose digest does not match the pin.
    static let checksumMismatchMessage =
        "model file does not match Mimidasu's pinned checksum — "
            + "delete it and re-download, or replace it with an authentic copy"

    struct VerificationError: LocalizedError {
        let message: String
        /// True only when the bytes were read and hashed to a different
        /// digest; read/I/O failures carry false so they are never cached as
        /// negative verdicts.
        let isDigestMismatch: Bool

        init(message: String, isDigestMismatch: Bool = false) {
            self.message = message
            self.isDigestMismatch = isDigestMismatch
        }

        var errorDescription: String? {
            message
        }
    }

    /// Cache key for a positive or negative verdict. `modified` is rounded to
    /// whole microseconds so the persisted form (a JSON Double) round-trips
    /// exactly: microsecond-scale integers stay below 2^53, making the
    /// encoded value bit-stable across save/load — a raw nanosecond timestamp
    /// would risk a spurious mismatch on every relaunch.
    struct CacheKey: Hashable, Sendable {
        let pin: String
        let path: String
        let size: Int64
        let modified: Date

        init(pin: String, path: String, size: Int64, modified: Date) {
            self.pin = pin
            self.path = path
            self.size = size
            let microseconds = (modified.timeIntervalSinceReferenceDate * 1_000_000).rounded()
            self.modified = Date(timeIntervalSinceReferenceDate: microseconds / 1_000_000)
        }

        /// The key for the file currently at `file`, read from its live
        /// attributes. Nil when they cannot be read.
        init?(pin: String, file: URL) {
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  let size = attrs[.size] as? Int64,
                  let modified = attrs[.modificationDate] as? Date
            else { return nil }
            self.init(pin: pin, path: file.path, size: size, modified: modified)
        }
    }

    /// One persisted positive verdict: the expected pin plus the file
    /// attributes whose exact match allows trusting the digest without a
    /// re-hash.
    private struct VerdictStoreEntry: Codable {
        let pin: String
        let path: String
        let size: Int64
        let mtime: Date
    }

    /// Versioned on-disk schema. Entries written by the old pin-blind format
    /// fail to decode and are ignored, so those files are re-hashed once and
    /// re-recorded with their pin.
    private struct PersistedStore: Codable {
        let version: Int
        let entries: [VerdictStoreEntry]
    }

    /// Per-store mutable state, guarded by the store's `Mutex`.
    private struct VerdictStoreState {
        var persisted: Set<CacheKey> = []
        var loaded = false
        /// In-process hot positives — checked before the (lazily loaded)
        /// persisted entries.
        var hot: Set<CacheKey> = []
        /// In-process digest-mismatch rejections — checked before hashing.
        var rejected: Set<CacheKey> = []
    }

    /// Persisted positive-verdict store: a versioned JSON payload at a
    /// well-known Application Support location. Owns both cache tiers for its
    /// location — the in-process hot set and the persisted entries — so one
    /// shared instance serves production and a fresh instance on the same URL
    /// cleanly simulates a relaunch. Loaded lazily on first use and rewritten
    /// atomically on each record (records are rare — once per model-file
    /// lifetime). A missing, corrupt, or older-schema store degrades to
    /// "nothing persisted" (fail-soft); in-memory caching is unaffected.
    final class VerdictStore: Sendable {
        /// Production location: `~/Library/Application Support/Mimidasu/
        /// verification-cache.json` (sibling of the models directory).
        static let sharedURL: URL =
            AppSupport.mimidasuDirectory.appendingPathComponent("verification-cache.json")

        /// Production store: reads persisted verdicts and records new ones.
        static let shared = VerdictStore(url: sharedURL)

        /// Read-only view of the production location: reads persisted verdicts
        /// but never writes to the store (neither records nor forgets). Used by
        /// probes that must not mutate user state (test gating).
        static let sharedReadOnly = VerdictStore(url: sharedURL, recordsVerdicts: false)

        private static let schemaVersion = 1

        let url: URL
        private let recordsVerdicts: Bool
        private let state = Mutex(VerdictStoreState())

        init(url: URL, recordsVerdicts: Bool = true) {
            self.url = url
            self.recordsVerdicts = recordsVerdicts
        }

        /// True iff the file matches the choice's current target pin,
        /// consulting the hot set, the persisted entries, and remembered
        /// digest-mismatch rejections before hashing.
        func isVerified(_ file: URL, for choice: ASRModelChoice) -> Bool {
            isVerified(file, for: choice.currentArtifact)
        }

        /// True iff the file matches the artifact's pinned SHA-256, consulting
        /// the hot set, the persisted entries, and remembered digest-mismatch
        /// rejections before hashing.
        func isVerified(_ file: URL, for artifact: ASRModelArtifact) -> Bool {
            guard let key = CacheKey(pin: artifact.pinnedSHA256, file: file) else { return false }
            if state.withLock({ state in state.hot.contains(key) }) {
                return true
            }
            if contains(key) {
                // Persisted hit: promote to the hot set.
                state.withLock { state in _ = state.hot.insert(key) }
                return true
            }
            if state.withLock({ state in state.rejected.contains(key) }) {
                return false
            }
            do {
                try ModelVerifier.verify(file, for: artifact)
            } catch {
                if error.isDigestMismatch {
                    state.withLock { state in
                        // A path has one live attribute set; prune stale
                        // rejections for this pin and path so memory stays
                        // bounded.
                        state.rejected = state.rejected.filter { entry in
                            !(entry.pin == key.pin && entry.path == key.path)
                        }
                        _ = state.rejected.insert(key)
                    }
                }
                return false
            }
            state.withLock { state in _ = state.hot.insert(key) }
            record(key)
            return true
        }

        /// True when the store holds a persisted verdict for exactly this key
        /// (pin, path, size, and modification date all match).
        func contains(_ key: CacheKey) -> Bool {
            state.withLock { state in
                loadIfNeeded(&state)
                return state.persisted.contains(key)
            }
        }

        /// Drops every verdict and rejection for this path across all pins,
        /// from both memory tiers and (when recording) the persisted store.
        /// Idempotent; a path with no verdict changes nothing on disk.
        func forget(path: String) {
            state.withLock { state in
                state.hot = state.hot.filter { key in key.path != path }
                state.rejected = state.rejected.filter { key in key.path != path }
                loadIfNeeded(&state)
                let before = state.persisted.count
                state.persisted = state.persisted.filter { key in key.path != path }
                guard recordsVerdicts, state.persisted.count != before else { return }
                save(&state)
            }
        }

        /// Records a positive verdict from the file's live attributes without
        /// hashing, and clears any remembered rejection for that key. Does
        /// nothing when the attributes cannot be read.
        func recordVerified(_ file: URL, for choice: ASRModelChoice) {
            recordVerified(file, for: choice.currentArtifact)
        }

        func recordVerified(_ file: URL, for artifact: ASRModelArtifact) {
            guard let key = CacheKey(pin: artifact.pinnedSHA256, file: file) else { return }
            state.withLock { state in
                state.rejected.remove(key)
                state.hot.insert(key)
            }
            record(key)
        }

        /// Records a positive verdict keyed by `key`, dropping any rejection
        /// for the same key and persisting the store. A read-only store
        /// records nothing.
        func record(_ key: CacheKey) {
            guard recordsVerdicts else { return }
            state.withLock { state in
                state.rejected.remove(key)
                loadIfNeeded(&state)
                state.persisted.insert(key)
                save(&state)
            }
        }

        private func loadIfNeeded(_ state: inout VerdictStoreState) {
            guard !state.loaded else { return }
            state.loaded = true
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(PersistedStore.self, from: data),
                  decoded.version == Self.schemaVersion
            else { return }
            state.persisted = Set(decoded.entries.map { entry in
                CacheKey(pin: entry.pin, path: entry.path, size: entry.size, modified: entry.mtime)
            })
        }

        private func save(_ state: inout VerdictStoreState) {
            let entries = state.persisted
                .map { key in
                    VerdictStoreEntry(pin: key.pin, path: key.path, size: key.size, mtime: key.modified)
                }
                .sorted { lhs, rhs in
                    if lhs.path != rhs.path {
                        return lhs.path < rhs.path
                    }
                    return lhs.pin < rhs.pin
                }
            let payload = PersistedStore(version: Self.schemaVersion, entries: entries)
            guard let data = try? JSONEncoder().encode(payload) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }

    static func verify(_ file: URL, for choice: ASRModelChoice) throws(VerificationError) {
        try verify(file, for: choice.currentArtifact)
    }

    static func verify(_ file: URL, for artifact: ASRModelArtifact) throws(VerificationError) {
        let digest: SHA256Digest
        do {
            digest = try SHA256.digest(file: file)
        } catch {
            // The digest helper's failures are plain file-I/O errors; they
            // surface here as verification failures with the cause attached.
            throw VerificationError(
                message: "model file could not be read for verification: \(error.localizedDescription)"
            )
        }
        let hex = digest.map { byte in String(format: "%02x", byte) }.joined()
        if hex != artifact.pinnedSHA256.lowercased() {
            throw VerificationError(message: checksumMismatchMessage, isDigestMismatch: true)
        }
    }
}

private extension SHA256 {
    static func digest(file: URL) throws -> SHA256Digest {
        var hasher = SHA256()
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize()
    }
}
