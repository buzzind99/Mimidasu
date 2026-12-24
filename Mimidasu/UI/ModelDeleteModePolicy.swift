import Foundation

/// Pure eligibility and lifetime rules for the Settings speech-model delete
/// mode. The mode lives only while its hosted window is open and its predicate
/// holds; every condition comes from observed app state, never from a
/// particular button's tap handler.
enum ModelDeleteModePolicy {
    /// Fewer downloaded models than this make deletion meaningless.
    static let minimumInstalledModels = 2

    /// The header toggle's action name, used as its tooltip while enabled.
    static let enabledHelp = "Delete downloaded models"

    /// Whether the delete-mode toggle can be pressed right now: at least two
    /// app-owned models installed, no live or stopping session, no import
    /// holding the pane, and no download or update transfer in flight.
    static func canEnter(
        installedCount: Int,
        isLiveOrStopping: Bool,
        importLocked: Bool,
        hasActiveTransfer: Bool
    ) -> Bool {
        installedCount >= minimumInstalledModels
            && !isLiveOrStopping
            && !importLocked
            && !hasActiveTransfer
    }

    /// The tooltip reason the toggle is unavailable, or nil when it can be
    /// pressed. The first blocking condition wins.
    static func reason(
        installedCount: Int,
        isLiveOrStopping: Bool,
        importLocked: Bool,
        hasActiveTransfer: Bool
    ) -> String? {
        if installedCount < minimumInstalledModels {
            return "Download at least two models to delete one"
        }
        if isLiveOrStopping {
            return "End the session first"
        }
        if importLocked {
            return "Unavailable while importing"
        }
        if hasActiveTransfer {
            return "Wait for the current download or update to finish"
        }
        return nil
    }

    /// The tooltip for the header toggle: the blocking reason when disabled,
    /// otherwise the action's name.
    static func toggleHelp(
        installedCount: Int,
        isLiveOrStopping: Bool,
        importLocked: Bool,
        hasActiveTransfer: Bool
    ) -> String {
        reason(
            installedCount: installedCount,
            isLiveOrStopping: isLiveOrStopping,
            importLocked: importLocked,
            hasActiveTransfer: hasActiveTransfer
        ) ?? enabledHelp
    }

    /// The mode the window keeps when eligibility changes: on only while the
    /// predicate still holds. A transfer that starts while the mode is on
    /// (a fresh Download or Retry included), a session start, an import, or
    /// dropping below two installed models turns it off.
    static func retainsMode(_ isOn: Bool, canEnter: Bool) -> Bool {
        isOn && canEnter
    }

    /// The mode after the toggle is pressed: a disabled toggle leaves it as is.
    static func toggled(_ isOn: Bool, canEnter: Bool) -> Bool {
        guard canEnter else { return isOn }
        return !isOn
    }

    /// The mode after the cached Settings window becomes key. Only a real
    /// reopen (flagged while the window closed) clears it once; a sheet or
    /// confirmation alert re-keying the same window leaves it on.
    static func modeAfterBecomeKey(_ isOn: Bool, resetPending: inout Bool) -> Bool {
        guard resetPending else { return isOn }
        resetPending = false
        return false
    }
}
