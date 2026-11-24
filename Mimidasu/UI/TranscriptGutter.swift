import SwiftUI

/// The transcript gutter's layout policy: one column width for every row.
///
/// The transcript feeds every row the same template, so the column is measured
/// once, in the row's own mono face, and the sentence column cannot drift
/// between rows. Under the hour the template is `MM:SS` and the column keeps
/// its legacy width; once a row holds `HH:MM:SS`, or an hour count that gains a
/// digit, the column widens and every row's sentence column moves with it.
enum TranscriptGutter {
    /// The column width a transcript keeps while no row has reached the hour.
    static let legacyWidth: CGFloat = 40

    /// The widest timestamp form a transcript can start with.
    static let shortestTemplate = "00:00"

    /// The transcript's widest timestamp: the string every row measures.
    static func template(for entries: [SessionEntry]) -> String {
        entries.max { lhs, rhs in
            lhs.startTimestamp.count < rhs.startTimestamp.count
        }?.startTimestamp ?? shortestTemplate
    }
}
