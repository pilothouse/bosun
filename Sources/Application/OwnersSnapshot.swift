import Domain
import Foundation

/// What the Owners sidebar shows: the merged "Mine" items of every owner (the caller filters to the
/// followed ones, so following or unfollowing needs no refetch), when they were last fetched, which
/// searches hit the page cap and their totals, what the last refresh cost, the last refresh's
/// failure (the previous items stay), and the signed-in login the searches ran as (`viewer`, so the
/// sidebar doesn't wait for the classic profile load to tell your items from others').
///
/// `version` grows with every change `LoadOwnersUseCase` makes to the list (a load, a failed load, a
/// recorded edit, a reset) and never goes back, so a caller holding several snapshots, such as a
/// refresh that returns after an edit landed, keeps the one with the highest version.
public struct OwnersSnapshot: Sendable, Equatable {
    public let items: [OwnerItem]
    public let fetchedAt: Date?
    public let truncated: Set<MineSearch>
    public let totals: [MineSearch: Int]
    /// GraphQL points the last successful refresh spent.
    public let cost: Int
    public let failure: GitHubAPIError?
    public let version: Int
    public let viewer: String?

    public init(items: [OwnerItem], fetchedAt: Date?, truncated: Set<MineSearch>, totals: [MineSearch: Int],
                cost: Int, failure: GitHubAPIError?, version: Int = 0, viewer: String? = nil) {
        self.items = items
        self.fetchedAt = fetchedAt
        self.truncated = truncated
        self.totals = totals
        self.cost = cost
        self.failure = failure
        self.version = version
        self.viewer = viewer
    }

    public static let empty = OwnersSnapshot(items: [], fetchedAt: nil, truncated: [], totals: [:],
                                             cost: 0, failure: nil)

    /// Whether this snapshot shows the same as `other`: the same items, truncation, totals, failure and
    /// viewer, and both loaded (or neither). What every refresh moves — when it fetched, what it cost,
    /// the version — doesn't count, so a refresh that found nothing new shows the same list and the App
    /// layer stores it without relaying the window out (#160).
    public func showsSameList(as other: OwnersSnapshot) -> Bool {
        items == other.items && truncated == other.truncated && totals == other.totals
            && failure == other.failure && viewer == other.viewer
            && (fetchedAt == nil) == (other.fetchedAt == nil)
    }

    func failing(_ error: GitHubAPIError) -> OwnersSnapshot {
        OwnersSnapshot(items: items, fetchedAt: fetchedAt, truncated: truncated, totals: totals,
                       cost: cost, failure: error, version: version, viewer: viewer)
    }

    func with(items: [OwnerItem]) -> OwnersSnapshot {
        OwnersSnapshot(items: items, fetchedAt: fetchedAt, truncated: truncated, totals: totals,
                       cost: cost, failure: failure, version: version, viewer: viewer)
    }

    func stamped(_ version: Int) -> OwnersSnapshot {
        OwnersSnapshot(items: items, fetchedAt: fetchedAt, truncated: truncated, totals: totals,
                       cost: cost, failure: failure, version: version, viewer: viewer)
    }
}
