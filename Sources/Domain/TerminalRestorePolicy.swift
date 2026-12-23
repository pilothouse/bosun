/// When a pane restored at launch gets its live terminal (#158).
///
/// Every terminal costs about 30 MB (most of it GPU) and a login shell. A restored local shell starts
/// fresh anyway, so in the classic layout it waits until its tab is first shown; a tab the user never
/// visits costs neither, and is still saved again with the rest. A connection pane starts at launch:
/// reconnecting the saved connections is the point of restoring them. In Mission Control every pane
/// is a tile, so every pane starts.
public enum TerminalRestorePolicy {
    /// Whether a restored pane of `kind` waits for its first showing.
    public static func defersSurface(kind: TerminalTabState.Kind, missionControl: Bool) -> Bool {
        kind == .local && !missionControl
    }

    /// The tabs whose waiting panes start now, the ones on screen: the active tab in the classic
    /// layout, every tab in Mission Control.
    public static func tabsToStart<ID: Hashable>(in tabs: TerminalTabs<ID>, missionControl: Bool) -> [ID] {
        if missionControl { return tabs.ids }
        return tabs.activeID.map { [$0] } ?? []
    }
}
