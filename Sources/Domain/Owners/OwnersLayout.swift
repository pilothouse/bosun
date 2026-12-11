import Foundation

/// One line in a repo group: an item card at a fold `depth` (0 = top level), or a ghost row saying
/// the item sits in another repo's fold under `hostKey`.
public enum OwnersRow: Sendable, Equatable {
    case item(key: String, depth: Int)
    case ghost(key: String, hostKey: String)
}

/// A repo under an owner. `openCount` counts its items except epics, whatever the filter.
public struct OwnersRepoGroup: Sendable, Equatable {
    public let repo: String
    public let openCount: Int
    public let rows: [OwnersRow]
}

/// An owner and its repo groups. `counts` always covers all of the owner's items.
public struct OwnersSection: Sendable, Equatable {
    public let owner: String
    public let counts: OwnersCounts
    public let groups: [OwnersRepoGroup]

    public var ball: OwnersBall { counts.ball }
}

/// Lays the board out as owner sections > repo groups > rows.
///
/// Under All, a repo group's top level is the items with no fold host, in board order, each
/// followed by its fold (recursively). An item's fold host is its parent epic when that is on the
/// board under the same owner; otherwise, for a blocked item, its first open blocker when that is on
/// the board under the same owner. A whole fold shows in the group of its top-level card; an item
/// drawn that way in another repo's group gets a ghost row in its own group, naming the item it sits
/// directly under. Loops can't hide items (`GitHubItemTree` promotes one).
/// Any other filter is a flat, ranked list of matching items per group, with no folds or ghosts.
///
/// Owners sort by ball (you, them, nobody), then by how many items are your move, then by
/// `ownerOrder` (the followed owners; others last by name). Under All every followed owner shows,
/// even with nothing open; otherwise only owners with a matching item. Repo groups sort by name and
/// are left out when they have nothing to show.
public enum OwnersLayout {

    public static func sections(_ board: OwnersBoard, filter: OwnersFilter,
                                ownerOrder: [String]) -> [OwnersSection] {
        let owners = ownerNames(board, ownerOrder: ownerOrder)
        let sections: [OwnersSection] = owners.compactMap { owner in
            let items = board.items.filter { OwnersKeyFormat.same($0.owner, owner) }
            let counts = OwnersCounts(items.compactMap { board.status($0.key) })
            let groups = filter == .all ? foldedGroups(items, board: board)
                                        : flatGroups(items, board: board, filter: filter)
            if filter != .all && groups.isEmpty { return nil }
            return OwnersSection(owner: owner, counts: counts, groups: groups)
        }
        return sorted(sections, ownerOrder: owners)
    }

    /// Where `key` sits under All, or nil when it is top level (see the type's doc).
    static func foldHost(of key: String, board: OwnersBoard) -> String? {
        guard let item = board.item(key), let status = board.status(key) else { return nil }
        if let parent = item.parent, let host = board.item(parent.key), OwnersKeyFormat.same(host.owner, item.owner) {
            return host.key
        }
        guard status.state == .blocked, let first = status.openBlockers.first,
              let host = board.item(first.key), OwnersKeyFormat.same(host.owner, item.owner) else { return nil }
        return host.key
    }

    // MARK: Owners

    /// The followed owners (their spelling), then any other owner on the board by name, each once.
    private static func ownerNames(_ board: OwnersBoard, ownerOrder: [String]) -> [String] {
        let others = board.items.map(\.owner).sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
        var names: [String] = []
        for name in ownerOrder + others where !names.contains(where: { OwnersKeyFormat.same($0, name) }) {
            names.append(name)
        }
        return names
    }

    private static func sorted(_ sections: [OwnersSection], ownerOrder: [String]) -> [OwnersSection] {
        let weight: [OwnersBall: Int] = [.you: 0, .them: 1, .nobody: 2]
        let index = Dictionary(ownerOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return sections.sorted { lhs, rhs in
            if lhs.ball != rhs.ball { return weight[lhs.ball, default: 2] < weight[rhs.ball, default: 2] }
            if lhs.counts.yourMove != rhs.counts.yourMove { return lhs.counts.yourMove > rhs.counts.yourMove }
            return index[lhs.owner, default: .max] < index[rhs.owner, default: .max]
        }
    }

    // MARK: Groups

    private static func repos(of items: [OwnerItem]) -> [String] {
        Array(Set(items.map(\.repo))).sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
    }

    private static func openCount(_ items: [OwnerItem], repo: String) -> Int {
        items.filter { $0.repo == repo && !$0.isEpic }.count
    }

    private static func flatGroups(_ items: [OwnerItem], board: OwnersBoard,
                                   filter: OwnersFilter) -> [OwnersRepoGroup] {
        repos(of: items).compactMap { repo in
            let matching = items.filter { item in
                item.repo == repo && board.status(item.key).map(filter.matches) == true
            }
            guard !matching.isEmpty else { return nil }
            let rows = board.ranked(matching.map(\.key)).map { OwnersRow.item(key: $0, depth: 0) }
            return OwnersRepoGroup(repo: repo, openCount: openCount(items, repo: repo), rows: rows)
        }
    }

    private static func foldedGroups(_ items: [OwnerItem], board: OwnersBoard) -> [OwnersRepoGroup] {
        let order = board.ranked(items.map(\.key))
        var hostOf: [String: String] = [:]
        for key in order { hostOf[key] = foldHost(of: key, board: board) }
        let tree = GitHubItemTree.rows(order: order, parentOf: hostOf)

        // Split the tree into top-level subtrees and note where each item actually landed: the card
        // it sits under and the top-level card of its fold (a loop may have promoted one of its items,
        // so this can differ from `hostOf`).
        var subtrees: [(root: String, rows: [OwnersRow])] = []
        var placedUnder: [String: String] = [:]
        var rootOf: [String: String] = [:]
        var ancestors: [String] = []
        for row in tree {
            ancestors = Array(ancestors.prefix(row.depth))
            if let host = ancestors.last { placedUnder[row.id] = host }
            rootOf[row.id] = ancestors.first ?? row.id
            ancestors.append(row.id)
            if row.depth == 0 { subtrees.append((row.id, [])) }
            subtrees[subtrees.count - 1].rows.append(.item(key: row.id, depth: row.depth))
        }

        return repos(of: items).compactMap { repo in
            let cards = subtrees.filter { board.item($0.root)?.repo == repo }.flatMap(\.rows)
            let ghosts: [OwnersRow] = order.compactMap { key in
                guard board.item(key)?.repo == repo, let host = placedUnder[key], let root = rootOf[key],
                      board.item(root)?.repo != repo else { return nil }
                return .ghost(key: key, hostKey: host)
            }
            guard !cards.isEmpty || !ghosts.isEmpty else { return nil }
            return OwnersRepoGroup(repo: repo, openCount: openCount(items, repo: repo), rows: cards + ghosts)
        }
    }
}
