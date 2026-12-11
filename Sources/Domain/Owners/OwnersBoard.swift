import Foundation

/// The Owners board at one moment: the items, each one's status, and the lookups the sidebar and
/// the layout share. Built once per refresh or session change; a plain value with no hidden clock.
public struct OwnersBoard: Sendable {
    public let viewer: String
    public let now: Date
    /// The items in their incoming order, each key once (the first copy wins).
    public let items: [OwnerItem]
    private let itemByKey: [String: OwnerItem]
    private let statusByKey: [String: OwnersItemStatus]

    public init(items: [OwnerItem], viewer: String, sessions: [OwnersSessionLink], now: Date) {
        var unique: [OwnerItem] = []
        var byKey: [String: OwnerItem] = [:]
        for item in items where byKey[item.key] == nil {
            byKey[item.key] = item
            unique.append(item)
        }
        self.viewer = viewer
        self.now = now
        self.items = unique
        self.itemByKey = byKey
        self.statusByKey = byKey.mapValues {
            OwnersStatus.status(of: $0, viewer: viewer, sessions: sessions, now: now)
        }
    }

    public func item(_ key: String) -> OwnerItem? { itemByKey[key] }

    public func status(_ key: String) -> OwnersItemStatus? { statusByKey[key] }

    /// The chip counts over the whole board.
    public var counts: OwnersCounts { OwnersCounts(items.compactMap { statusByKey[$0.key] }) }

    /// The card's pills, or none for a key that isn't on the board.
    public func pills(for key: String) -> [OwnersPill] {
        guard let item = itemByKey[key], let status = statusByKey[key] else { return [] }
        return OwnersStatus.pills(for: item, status: status)
    }

    /// `keys` that are on the board, in board order (`OwnersStatus.ranksBefore`).
    public func ranked(_ keys: [String]) -> [String] {
        keys.compactMap { statusByKey[$0] }.sorted(by: OwnersStatus.ranksBefore).map(\.key)
    }

    /// The epic's sub-issues that are on the board, in board order.
    public func subIssues(of epicKey: String) -> [String] {
        ranked(items.filter { $0.parent?.key == epicKey }.map(\.key))
    }

    /// The epic's open sub-issues that aren't on the board ("N more on GitHub").
    public func openSubIssuesOffBoard(of epicKey: String) -> Int {
        guard let summary = itemByKey[epicKey]?.subIssues else { return 0 }
        return max(0, summary.total - summary.completed - subIssues(of: epicKey).count)
    }
}
