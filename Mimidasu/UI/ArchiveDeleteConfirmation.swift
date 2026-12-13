import SwiftUI

extension Binding where Value == Bool {
    /// The presented binding for an optional pending-question slot: true
    /// while the slot is non-nil, and writing false (dismissal — Escape,
    /// or the window going away) clears the slot.
    static func isPresented(clearing source: Binding<(some Any)?>) -> Binding<Bool> {
        Binding(
            get: { source.wrappedValue != nil },
            set: { isPresented in
                if !isPresented {
                    source.wrappedValue = nil
                }
            }
        )
    }
}

/// The delete-session question, attached once to the archive window —
/// its `ArchiveWindowState` single slot is what the rows share — so the
/// wording and buttons cannot drift from the window's other questions.
struct ArchiveDeleteConfirmation: ViewModifier {
    let model: AppModel
    /// The session awaiting deletion, or nil.
    @Binding var pendingDelete: ArchivedSessionSummary?

    func body(content: Content) -> some View {
        content.alert(
            "Delete this session?",
            isPresented: .isPresented(clearing: $pendingDelete),
            presenting: pendingDelete
        ) { summary in
            Button("Cancel", role: .cancel) { pendingDelete = nil }
            Button("Delete", role: .destructive) {
                pendingDelete = nil
                model.deleteArchive(id: summary.id)
            }
        } message: { _ in
            Text("The transcript and its translations will be deleted permanently.")
        }
    }
}

extension View {
    /// Attaches the archive window's delete-session question.
    func archiveDeleteConfirmation(
        _ model: AppModel,
        pendingDelete: Binding<ArchivedSessionSummary?>
    ) -> some View {
        modifier(ArchiveDeleteConfirmation(model: model, pendingDelete: pendingDelete))
    }
}
