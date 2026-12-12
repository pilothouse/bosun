import Foundation

/// The five GitHub searches whose union is "Mine": open issues and PRs the viewer authored, is
/// assigned, or has a review request on. Every query names `is:issue` or `is:pr` because GitHub's
/// search returns nothing without one (verified live).
public enum MineSearch: String, Sendable, Equatable, Hashable, CaseIterable {
    case authoredIssues
    case assignedIssues
    case authoredPRs
    case assignedPRs
    case reviewRequests

    /// Results per page.
    public static let pageSize = 50
    /// Pages per search, so a refresh stays at about ten requests; more shows as truncated.
    public static let maxPages = 2

    /// The GitHub search query, newest-updated first.
    public var query: String {
        "is:open \(type) archived:false \(qualifier) sort:updated-desc"
    }

    private var type: String {
        switch self {
        case .authoredIssues, .assignedIssues: return "is:issue"
        case .authoredPRs, .assignedPRs, .reviewRequests: return "is:pr"
        }
    }

    private var qualifier: String {
        switch self {
        case .authoredIssues, .authoredPRs: return "author:@me"
        case .assignedIssues, .assignedPRs: return "assignee:@me"
        case .reviewRequests: return "review-requested:@me"
        }
    }

    /// Whether to ask for another page after `pagesFetched` pages.
    public static func shouldFetchNextPage(pagesFetched: Int, hasNextPage: Bool) -> Bool {
        hasNextPage && pagesFetched < maxPages
    }

    /// Whether the page cap left results behind (the list shows a "truncated" note).
    public static func isTruncated(pagesFetched: Int, hasNextPage: Bool) -> Bool {
        hasNextPage && pagesFetched >= maxPages
    }

    /// One list from all searches: each item once (by node id, so a renamed repo can't double it),
    /// with every search that found it in `matches`. Order follows `allCases`, then each search's
    /// result order, so the outcome never depends on dictionary order.
    public static func merge(_ results: [MineSearch: [OwnerItem]]) -> [OwnerItem] {
        var merged: [OwnerItem] = []
        var indexByNode: [String: Int] = [:]
        for search in allCases {
            for item in results[search] ?? [] {
                if let index = indexByNode[item.nodeID] {
                    merged[index].matches.formUnion(item.matches.union([search]))
                } else {
                    var found = item
                    found.matches.insert(search)
                    indexByNode[item.nodeID] = merged.count
                    merged.append(found)
                }
            }
        }
        return merged
    }

    /// `cached` with each item that `updates` re-read (by node id, e.g. after a write) swapped in,
    /// keeping which searches found it, since a by-id read doesn't know. Updates for items that
    /// weren't loaded are left out: they aren't "Mine" (an off-board blocker).
    public static func replacing(_ cached: [OwnerItem], with updates: [OwnerItem]) -> [OwnerItem] {
        let updateByNode = Dictionary(updates.map { ($0.nodeID, $0) }, uniquingKeysWith: { _, last in last })
        return cached.map { item in
            guard var update = updateByNode[item.nodeID] else { return item }
            update.matches = item.matches
            return update
        }
    }
}

/// Keeps the Owners board to the owners the viewer follows (followed orgs plus the personal account).
public enum OwnersScope {
    /// The items whose owner login is in `followedOwners`, ignoring case, in their incoming order.
    public static func filter(_ items: [OwnerItem], followedOwners: [String]) -> [OwnerItem] {
        let followed = Set(followedOwners.map { $0.lowercased() })
        return items.filter { followed.contains($0.owner.lowercased()) }
    }
}
