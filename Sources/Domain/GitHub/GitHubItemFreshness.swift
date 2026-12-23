import Foundation

/// The rule behind a fingerprint refresh: list each item's `GitHubItemFingerprint`, fetch in full
/// only the items whose cached copy no longer matches, and rebuild the list from fresh + cached
/// copies. An unchanged refresh then downloads ids and timestamps instead of every body.
///
/// A cached copy is current when it carries the same `updatedAt`, sub-issue parent and blocker count
/// as its fingerprint. A copy without `updatedAt` (an older cache, or one the detail/REST paths
/// wrote) never is. Fields GitHub changes without moving `updatedAt` and without a cheap signal —
/// a label renamed or recolored repo-wide, a milestone renamed, a new avatar, a blocker swapped for
/// another — reach the list when the item next changes, or on a `refetchAll` refresh.
public enum GitHubItemFreshness {
    public static func isCurrent(_ cached: GitHubItem, for fingerprint: GitHubItemFingerprint) -> Bool {
        guard let updatedAt = cached.updatedAt else { return false }
        return updatedAt == fingerprint.updatedAt
            && cached.parentNumber == fingerprint.parentNumber
            && cached.blockedByTotal == fingerprint.blockedByTotal
    }

    /// The ids to fetch in full, in fingerprint order: every new or changed item, or every listed item
    /// when `refetchAll`. An id that vanished from the list is never fetched.
    public static func idsToFetch(_ fingerprints: [GitHubItemFingerprint], cached: [GitHubItem],
                                  refetchAll: Bool) -> [String] {
        guard !refetchAll else { return fingerprints.map(\.id) }
        let cachedByID = byID(cached)
        return fingerprints.compactMap { fingerprint in
            guard let copy = cachedByID[fingerprint.id], isCurrent(copy, for: fingerprint) else {
                return fingerprint.id
            }
            return nil
        }
    }

    /// The list in fingerprint order: the fetched copy of each item when there is one, else its cached
    /// copy while that is still current. An item that vanished from the list is dropped, and so is a
    /// changed item the full fetch didn't return (deleted or hidden in between) — its cached copy is
    /// known to be out of date. A fetched copy whose state left the requested `states` between the two
    /// passes (a PR closed in between, under an open-only filter) is dropped too.
    public static func assemble(_ fingerprints: [GitHubItemFingerprint], cached: [GitHubItem],
                                fetched: [GitHubItem], states: Set<GitHubItemState>) -> [GitHubItem] {
        let cachedByID = byID(cached)
        let fetchedByID = byID(fetched)
        return fingerprints.compactMap { fingerprint in
            if let fresh = fetchedByID[fingerprint.id] { return states.contains(fresh.state) ? fresh : nil }
            guard let copy = cachedByID[fingerprint.id], isCurrent(copy, for: fingerprint) else { return nil }
            return copy
        }
    }

    private static func byID(_ items: [GitHubItem]) -> [String: GitHubItem] {
        Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
