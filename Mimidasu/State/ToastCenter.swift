import Foundation
import Observation

/// Toast keys, one per error surface.
enum ToastKey {
    static let translationRetry = "translation.retry"
    static let translationFallback = "translation.fallback"
    static let translationUnavailable = "translation.unavailable"
    static let retranslate = "translation.retranslate"
    static let captureLost = "capture.lost"
    static let noAudio = "audio.none"
    static let sessionFailed = "session.failed"
    static let asrWarning = "asr.warning"
    static let exportFailed = "export.failed"
    static let dictionaryLookup = "dictionary.lookup"
    /// The installed JMDict database carries no gloss index on this host:
    /// English-meaning (gloss) search is unavailable while headword and
    /// reading search, lookups, and furigana still work.
    static let dictionarySearchDegraded = "dictionary.searchDegraded"
    /// A dictionary artifact could not be installed for a reason that is not
    /// the host's SQLite capability — a corrupt or truncated artifact, a disk
    /// fault, a failed index build. Named as a dictionary fault so the card
    /// never reads as a capture or session failure.
    static let dictionaryFailed = "dictionary.failed"
    static let favorites = "favorites.unavailable"
    /// The archive store could not be opened or written to.
    static let archiveUnavailable = "archive.unavailable"
    /// Post-stop confirmation that the session landed as a Recent.
    static let archiveRecent = "archive.recent"
    /// The bulk archive-translation job: one card that morphs from progress
    /// into the run's summary.
    static let archiveTranslation = "archive.translation"
    /// A downloaded model was deleted, or could not be.
    static let modelDelete = "model.delete"
    /// The Balanced model finished updating to the current Haas artifact.
    static let modelUpdate = "model.update"
    /// An import's sentences saved but its finalize verb failed twice:
    /// the empty-pane card naming the next-launch sweep.
    static let fileImportFinalizeLost = "fileImport.finalizeLost"
    /// An import completed but its transcript could not be auto-opened.
    static let fileImportOpenUnavailable = "fileImport.openUnavailable"
    /// A producer failure that raced a cancellation, surfaced after the
    /// cancel sequence resolved.
    static let fileImportFailure = "fileImport.failure"
    /// A failed-with-landed import opened as interrupted.
    static let fileImportInterrupted = "fileImport.interrupted"
    /// The post-import translation kick could not start: busy slot,
    /// removed key, or an unavailable provider.
    static let fileImportKick = "fileImport.kick"
    /// A file-import entry refused at staging: models still loading, no
    /// model on disk, or a live session in the way.
    static let fileImportEntryRefused = "fileImport.entryRefused"
    /// A manual archive-translation start refused under the import lock.
    static let fileImportManualKick = "fileImport.manualKick"
}

/// State behind the toast stack. Posts are deduped by key — a repeat event
/// replaces the existing card in place and resets its auto-dismiss timer
/// instead of stacking a duplicate (retry progress and ASR warnings fire
/// repeatedly) — and the stack is capped at `maxVisible` cards, dropping the
/// oldest non-standing card; a full stack of standing cards drops a posted
/// transient instead. Owned by `AppModel`; cleared on session stop/teardown,
/// except for standing cards, which state a process-lifetime condition rather
/// than a session outcome.
@Observable
@MainActor
final class ToastCenter {
    /// The toast classes: transient warnings auto-dismiss after 6 s (delay
    /// is per-center); persistent cards stay until dismissed — by their
    /// condition clearing, a fix action, or session teardown. `.info` is the
    /// neutral card (bulk-job progress and its summary): no severity tint,
    /// and whether it auto-dismisses follows its payload, not the style.
    enum Style: Equatable, Sendable {
        case yellowAuto
        case yellowPersistent
        case redPersistent
        case info
    }

    /// A card's progress payload (the bulk job's done/total sentences).
    struct ToastProgress: Equatable, Sendable {
        var done: Int
        var total: Int
    }

    struct Action: Equatable {
        let label: String
        let handler: @MainActor () -> Void

        /// Actions compare by label only; handlers are closures.
        static func == (lhs: Action, rhs: Action) -> Bool {
            lhs.label == rhs.label
        }
    }

    struct Toast: Identifiable, Equatable {
        /// Memberwise-settable so `post`'s dedup path can preserve the
        /// replaced card's identity: with a stable id, SwiftUI updates the
        /// existing card in place instead of playing a remove+insert
        /// transition for what is a content refresh of the same toast.
        var id = UUID()
        let key: String
        let style: Style
        let title: String
        let body: String
        let action: Action?
        /// The card's progress bar payload, when it has one.
        var progress: ToastProgress?
        /// Whether the card renders its × affordance.
        var isClosable = false
        /// Whether the card outlives the session-scoped stack. A standing card
        /// states a condition that a session stop does not change, so
        /// `clearAll()` — the session-teardown sweep — leaves it up.
        var isStanding = false

        /// Whether the card auto-dismisses on the standard delay: a
        /// yellow-auto card always; an info card only as a plain summary
        /// (no progress to finish, no action to take — the all-success
        /// variant); the persistent classes never.
        var autoDismisses: Bool {
            switch style {
            case .yellowAuto: true
            case .yellowPersistent, .redPersistent: false
            case .info: progress == nil && action == nil
            }
        }
    }

    private(set) var toasts: [Toast] = []

    /// Auto-dismiss delay for auto-dismissing cards — yellow-auto and plain
    /// info summaries (timer resets when the same key re-fires).
    static let autoDismissDelay: Duration = .seconds(6)
    /// Stack cap; the oldest non-standing card is dropped beyond this. A
    /// standing card states a process-lifetime condition the cap must not
    /// forget, so when every card on the stack is standing the posted
    /// non-standing newcomer is dropped instead; a posted standing card still
    /// displaces the oldest standing one, so the stack stays hard-capped.
    static let maxVisible = 3

    private let autoDismissAfter: Duration
    private let scheduler: AutoDismissScheduler
    /// Live auto-dismiss timers by toast key (cancel closures).
    private var timers: [String: @Sendable () -> Void] = [:]

    init(
        autoDismissAfter: Duration = ToastCenter.autoDismissDelay,
        scheduler: @escaping AutoDismissScheduler = AutoDismiss.timerScheduler
    ) {
        self.autoDismissAfter = autoDismissAfter
        self.scheduler = scheduler
    }

    /// Adds a toast (newest first), deduping by `key`: an existing card with
    /// the same key is replaced in place — keeping its `id` so SwiftUI treats
    /// it as a content update rather than a remove+insert — and its
    /// auto-dismiss timer reset. `isClosable` nil resolves per style and
    /// payload (`defaultIsClosable`). `isStanding` marks a condition the
    /// session-teardown sweep must leave up and that must never auto-dismiss.
    func post(
        key: String, style: Style, title: String, body: String, action: Action? = nil,
        progress: ToastProgress? = nil, isClosable: Bool? = nil, isStanding: Bool = false
    ) {
        let closable = isClosable ?? Self.defaultIsClosable(style: style, progress: progress)
        let toast: Toast
        if let at = toasts.firstIndex(where: { toast in toast.key == key }) {
            toast = Toast(
                id: toasts[at].id, key: key, style: style,
                title: title, body: body, action: action,
                progress: progress, isClosable: closable, isStanding: isStanding
            )
            toasts[at] = toast
        } else {
            toast = Toast(
                key: key, style: style, title: title, body: body, action: action,
                progress: progress, isClosable: closable, isStanding: isStanding
            )
            toasts.insert(toast, at: 0)
        }
        if toasts.count > Self.maxVisible {
            // Standing cards state a condition the session did not change, so
            // the cap evicts the oldest non-standing card first. A full stack
            // of standing cards wins over a non-standing newcomer: that
            // newcomer is the only non-standing card, so it is the one dropped
            // (and it must not get a timer below). A posted standing card on
            // such a stack still displaces the oldest standing one — the hard
            // cap always holds.
            while toasts.count > Self.maxVisible,
                  let index = toasts.lastIndex(where: { toast in !toast.isStanding })
            {
                timers.removeValue(forKey: toasts[index].key)?()
                toasts.remove(at: index)
            }
            if toasts.count > Self.maxVisible {
                for overflow in toasts[Self.maxVisible...] {
                    timers.removeValue(forKey: overflow.key)?()
                }
                toasts.removeSubrange(Self.maxVisible...)
            }
        }
        // The hard cap can drop the card just posted (a non-standing newcomer
        // on a full standing stack). Only a card still on the stack gets a
        // timer: arming one for a dropped card would leave a stale entry whose
        // card the stack no longer shows.
        guard toasts.contains(where: { candidate in candidate.id == toast.id }) else { return }
        scheduleAutoDismiss(of: toast)
    }

    /// The × affordance's default: transient cards carry one; a persistent
    /// warning does not; an info card carries one except while it reports
    /// progress (its Cancel action is the exit there).
    static func defaultIsClosable(style: Style, progress: ToastProgress?) -> Bool {
        switch style {
        case .yellowAuto: true
        case .yellowPersistent, .redPersistent: false
        case .info: progress == nil
        }
    }

    /// Removes the card with the given key (condition cleared).
    func dismiss(key: String) {
        timers.removeValue(forKey: key)?()
        toasts.removeAll { toast in toast.key == key }
    }

    /// Clears the session-scoped stack (session stop/teardown). Standing
    /// cards stay: they describe a condition the session did not change, and
    /// sweeping them would make the app forget a limitation it still has
    /// between sessions.
    func clearAll() {
        for toast in toasts where !toast.isStanding {
            timers.removeValue(forKey: toast.key)?()
        }
        toasts.removeAll { toast in !toast.isStanding }
    }

    /// Arms the auto-dismiss timer for transient cards. Dismissal is keyed
    /// on the toast's `id`; the guard is defense-in-depth — the timer is
    /// always cancelled before a replacement is scheduled, so a stale firing
    /// should not occur, and with the replaced card's id preserved a late
    /// fire would simply be a correct dismissal. A standing card never arms
    /// one: the session-teardown sweep leaves it alone, so an expiry would
    /// be the one path that could silently forget a standing condition.
    private func scheduleAutoDismiss(of toast: Toast) {
        timers.removeValue(forKey: toast.key)?()
        guard toast.autoDismisses, !toast.isStanding else { return }
        timers[toast.key] = scheduler(autoDismissAfter) { [weak self] in
            self?.dismiss(id: toast.id)
        }
    }

    private func dismiss(id: UUID) {
        guard let toast = toasts.first(where: { candidate in candidate.id == id }) else { return }
        dismiss(key: toast.key)
    }
}
