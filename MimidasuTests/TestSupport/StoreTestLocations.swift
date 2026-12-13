import Foundation

/// A store file's location inside a fresh `TemporaryDirectory`, with the
/// cleanup that removes the directory — the `(location, cleanup)` shape
/// the store suites hand around. The directory is created up front (the
/// stores create their parents on open regardless) and is kept alive by
/// the cleanup closure, so callers hold the closure for as long as the
/// files are needed. Creation failure falls back to the same path
/// uncreated: the store under test creates its parent directories itself.
func makeStoreLocation(
    prefix: String, filename: String
) -> (URL, () -> Void) {
    if let directory = try? TemporaryDirectory(prefix: prefix) {
        let location = directory.fileURL(filename)
        return (
            location,
            { try? FileManager.default.removeItem(at: directory.url) }
        )
    }
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    return (
        root.appendingPathComponent(filename),
        { try? FileManager.default.removeItem(at: root) }
    )
}
