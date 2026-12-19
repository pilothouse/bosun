import AppKit
import Domain

// The issue/PR board along the bottom of Mission Control (`missionTracker == .board`). The list style
// on the right is the Owners sidebar (`OwnersSidebarView`).

/// Items in the repo scope as tracker entries. An item "needs you" when a session linked to it rang.
func missionTrackerEntries(_ snap: MissionSnapshot, repoKey: String?) -> [TrackerEntry] {
    let ringing = Set(snap.tiles.filter { $0.activity == .attention }.compactMap(\.linkedItemKey))
    return snap.items
        .filter { item in repoKey.map { item.repo == $0 } ?? true }
        .map { item in
            TrackerEntry(key: item.missionKey, isPullRequest: item.kind == .pr, isDraft: item.isDraft,
                         isAgent: item.isAgent, needsYou: ringing.contains(item.missionKey))
        }
}

/// One rendered item row's inputs — what a rebuild depends on.
private func rowSignature(_ item: Item, sessions: Int, selectedKey: String?) -> String {
    "\(item.missionKey)|\(item.title)|\(item.statusLabel)|\(sessions)|\(selectedKey == item.missionKey)"
}

/// How many sessions link to each item key, counted once per update (#154) rather than once per row.
private func sessionCounts(_ snap: MissionSnapshot) -> [String: Int] {
    snap.links.values.reduce(into: [:]) { counts, key in counts[key, default: 0] += 1 }
}

/// Board mode's four-column issue/PR board (`TrackerGrouping.board`). Rebuilt only when its inputs change.
final class MissionBoardView: FlippedView {
    var onSelect: ((Item) -> Void)?
    private var signature: [String] = []

    func update(snap: MissionSnapshot, selectedKey: String?, repoKey: String?, theme t: Theme) {
        let itemsByKey = Dictionary(snap.items.map { ($0.missionKey, $0) }, uniquingKeysWith: { first, _ in first })
        let columns = TrackerGrouping.board(missionTrackerEntries(snap, repoKey: repoKey))
        let counts = sessionCounts(snap)
        var next = columns.flatMap { column in
            ["#\(column.column.rawValue)"] + column.entries.compactMap { itemsByKey[$0.key] }
                .map { rowSignature($0, sessions: counts[$0.missionKey] ?? 0, selectedKey: selectedKey) }
        }
        next += [t.key, "\(uiScale)", "\(bounds.size)"]
        guard next != signature else { return }
        signature = next

        subviews.forEach { $0.removeFromSuperview() }
        wantsLayer = true
        layer?.backgroundColor = t.panel.cgColor
        addSubview(missionLine(NSRect(x: 0, y: 0, width: bounds.width, height: 1), theme: t))
        let head = missionSectionTitle("ISSUE & PR BOARD", width: bounds.width, theme: t)
        head.frame.origin.y = z(9)
        addSubview(head)
        let gap = z(7), top = z(28)
        let colW = (bounds.width - gap * CGFloat(columns.count + 1)) / CGFloat(columns.count)
        let colH = bounds.height - top - gap
        for (i, column) in columns.enumerated() {
            let col = BoxView(bg: t.card, radius: z(8), border: t.cardbr)
            col.frame = NSRect(x: gap + CGFloat(i) * (colW + gap), y: top, width: colW, height: colH)
            let title = label("\(Self.title(column.column))  \(column.entries.count)", mono(9.5, .bold), t.txt)
            title.frame = NSRect(x: z(10), y: z(7), width: colW - z(20), height: z(14))
            col.addSubview(title)
            let cardH = z(44)
            let list = MissionListView(frame: NSRect(x: 0, y: z(26), width: colW, height: colH - z(26)))
            list.reset(contentHeight: CGFloat(column.entries.count) * (cardH + z(5)) + z(6))
            for (j, entry) in column.entries.enumerated() {
                guard let item = itemsByKey[entry.key] else { continue }
                let row = missionItemRow(item, sessions: counts[entry.key] ?? 0, selected: entry.key == selectedKey,
                                         width: colW - z(14), height: cardH, theme: t) { [weak self] in
                    self?.onSelect?(item)
                }
                row.frame.origin = NSPoint(x: z(7), y: CGFloat(j) * (cardH + z(5)))
                list.doc.addSubview(row)
            }
            col.addSubview(list)
            addSubview(col)
        }
    }

    private static func title(_ column: TrackerBoardColumn) -> String {
        switch column {
        case .issues: return "Issues"
        case .drafts: return "Draft PRs"
        case .ready: return "Ready PRs"
        case .agent: return "Agent PRs"
        }
    }
}
