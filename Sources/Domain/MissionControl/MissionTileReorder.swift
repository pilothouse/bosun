import Foundation

/// Reordering Mission Control tiles by drag. A tile is one terminal pane, and panes belong to tabs;
/// the tile order *is* the tab order (each tab's panes stay together), so a drop moves the dragged
/// pane's whole tab into the target pane's tab slot. That keeps the classic tab strip in the same
/// order and reuses its persistence.
public enum MissionTileReorder {

    /// The tab move (`TerminalTabs.reorder(from:to:)` indices) for dropping a pane of `draggedTab` on
    /// a pane of `targetTab`, or nil when there's nothing to move (same tab, or a tab not in `tabOrder`).
    /// The dragged tab takes the target's slot: dropping later in the order lands after the target,
    /// dropping earlier lands before it.
    public static func tabMove<ID: Equatable>(tabOrder: [ID], draggedTab: ID, targetTab: ID) -> (from: Int, to: Int)? {
        guard draggedTab != targetTab,
              let from = tabOrder.firstIndex(of: draggedTab),
              let to = tabOrder.firstIndex(of: targetTab) else { return nil }
        return (from, to)
    }

    /// The tab move that carries a dragged pane to page `page` (#111): it lands in the page's last slot,
    /// or in the first empty slot of a page that isn't full (the last one). `visibleTabs` is the tab of
    /// each visible pane in display order, and `draggedIndex` the dragged pane's index in it. Tabs move
    /// whole, so a drop that would fall between another tab's panes lands before that tab — or after it,
    /// if before would leave the requested page. Tabs hidden by a filter keep their place. Nil when the
    /// move changes nothing or the input doesn't add up.
    public static func tabMoveToPage<ID: Equatable>(tabOrder: [ID], visibleTabs: [ID], draggedIndex: Int,
                                                    page: Int, perPage: Int) -> (from: Int, to: Int)? {
        guard perPage > 0, page >= 0, visibleTabs.indices.contains(draggedIndex),
              let from = tabOrder.firstIndex(of: visibleTabs[draggedIndex]) else { return nil }
        let dragged = visibleTabs[draggedIndex]
        // The dragged pane's place inside its own tab, and the panes it moves among.
        let offset = visibleTabs[..<draggedIndex].filter { $0 == dragged }.count
        let others = visibleTabs.filter { $0 != dragged }
        let pageStart = page * perPage
        var slot = min(max(0, pageStart + perPage - 1 - offset), others.count)
        if slot > 0, slot < others.count, others[slot - 1] == others[slot] {
            let split = others[slot]
            var back = slot
            while back > 0, others[back - 1] == split { back -= 1 }
            var forward = slot
            while forward < others.count, others[forward] == split { forward += 1 }
            slot = back + offset >= pageStart ? back : forward
        }
        var rest = tabOrder
        rest.remove(at: from)
        let to: Int
        if slot < others.count {
            guard let next = rest.firstIndex(of: others[slot]) else { return nil }
            to = next
        } else {
            guard let last = others.last, let anchor = rest.firstIndex(of: last) else { return nil }
            to = anchor + 1
        }
        return to == from ? nil : (from, to)
    }
}
