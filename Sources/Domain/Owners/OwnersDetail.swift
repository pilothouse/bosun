import Foundation

/// How a card or row badges an item: a pull request, an issue, or an epic (an issue with sub-issues).
public enum OwnersItemBadge: String, Sendable, Equatable {
    case pullRequest
    case issue
    case epic
}

extension OwnerItem {
    public var badge: OwnersItemBadge {
        if isEpic { return .epic }
        return kind == .pullRequest ? .pullRequest : .issue
    }
}

extension OwnersItemStatus {
    /// Blocked items read quieter on their card.
    public var isBlocked: Bool { state == .blocked }
}

/// What a related item's row shows about where it stands: on the board, its card's state pill (the
/// first pill); off the board only whether it is closed, since nothing else is known.
public enum OwnersRelatedState: Sendable, Equatable {
    case onBoard(OwnersPill)
    case openElsewhere
    case closed
}

/// A related item as a detail row shows it. On the board a click selects its card; off it, the row
/// points at GitHub.
public struct OwnersRelatedItem: Sendable, Equatable {
    public let key: String
    public let title: String
    public let badge: OwnersItemBadge
    public let isOnBoard: Bool
    public let state: OwnersRelatedState

    public init(key: String, title: String, badge: OwnersItemBadge, isOnBoard: Bool, state: OwnersRelatedState) {
        self.key = key
        self.title = title
        self.badge = badge
        self.isOnBoard = isOnBoard
        self.state = state
    }

    /// From the board when the item is on it; else from the ref, badged as `kind`.
    static func of(_ ref: OwnerItemRef, kind: GitHubItemKind, board: OwnersBoard) -> OwnersRelatedItem {
        if let item = board.item(ref.key) { return of(item, board: board) }
        return OwnersRelatedItem(key: ref.key, title: ref.title, badge: kind == .pullRequest ? .pullRequest : .issue,
                                 isOnBoard: false, state: ref.isOpen ? .openElsewhere : .closed)
    }

    static func of(_ item: OwnerItem, board: OwnersBoard) -> OwnersRelatedItem {
        let state: OwnersRelatedState = board.pills(for: item.key).first.map { .onBoard($0) } ?? .openElsewhere
        return OwnersRelatedItem(key: item.key, title: item.title, badge: item.badge, isOnBoard: true, state: state)
    }
}

/// An epic's sub-issues: how many are done, the open ones on the board (board order), and how many open
/// ones aren't ("N more on GitHub").
public struct OwnersSubIssues: Sendable, Equatable {
    public let done: Int
    public let total: Int
    public let onBoard: [OwnersRelatedItem]
    public let moreOnGitHub: Int
}

/// What the selected item's detail lists. An epic is tracked through its sub-issues, so it lists those
/// and no blocker sections; any other item lists its open blockers and the open items it blocks (what
/// closing it frees). Their counts are GitHub's open counts, which can exceed the loaded rows when
/// GitHub cut a list short; the difference shows as "N more on GitHub". Every item lists its epic and
/// the items it's linked with — a pull request's issues, an issue's pull requests. Blockers, blocked
/// items and epics are issues (GitHub's dependencies and sub-issues are issue-only), which badges the
/// ones that aren't on the board.
public struct OwnersDetail: Sendable, Equatable {
    /// Nil for an epic.
    public let blockedBy: [OwnersRelatedItem]?
    /// Nil for an epic.
    public let blocks: [OwnersRelatedItem]?
    /// Open blockers GitHub counts (`OwnersItemStatus.openBlockerCount`), and how many of them aren't
    /// in `blockedBy`. Zero for an epic.
    public let blockerCount: Int
    public let unlistedBlockers: Int
    /// Open items it blocks (`OwnersItemStatus.frees`), and how many of them aren't in `blocks`.
    public let blocksCount: Int
    public let unlistedBlocked: Int
    /// Epics only.
    public let subIssues: OwnersSubIssues?
    public let partOf: OwnersRelatedItem?
    public let linked: [OwnersRelatedItem]

    /// The detail of `key`, or nil when it isn't on the board.
    public static func of(_ key: String, board: OwnersBoard) -> OwnersDetail? {
        guard let item = board.item(key), let status = board.status(key) else { return nil }
        let partOf = item.parent.map { OwnersRelatedItem.of($0, kind: .issue, board: board) }
        let linked = item.closes.map { OwnersRelatedItem.of($0, kind: item.closesKind, board: board) }
        if item.isEpic, let summary = item.subIssues {
            let onBoard = board.subIssues(of: key).compactMap(board.item).map { OwnersRelatedItem.of($0, board: board) }
            let subIssues = OwnersSubIssues(done: summary.completed, total: summary.total, onBoard: onBoard,
                                            moreOnGitHub: board.openSubIssuesOffBoard(of: key))
            return OwnersDetail(blockedBy: nil, blocks: nil, blockerCount: 0, unlistedBlockers: 0, blocksCount: 0,
                                unlistedBlocked: 0, subIssues: subIssues, partOf: partOf, linked: linked)
        }
        let blocks = item.openBlocking.map { OwnersRelatedItem.of($0, kind: .issue, board: board) }
        return OwnersDetail(blockedBy: status.openBlockers.map { OwnersRelatedItem.of($0, kind: .issue, board: board) },
                            blocks: blocks, blockerCount: status.openBlockerCount,
                            unlistedBlockers: status.unlistedBlockers, blocksCount: status.frees,
                            unlistedBlocked: max(0, status.frees - blocks.count),
                            subIssues: nil, partOf: partOf, linked: linked)
    }
}
