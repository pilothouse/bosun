import Domain
import Foundation

/// Refreshes issue/PR lists without re-downloading what didn't change. One collaborator (the
/// `GitHubAPI` port). Two passes: `itemFingerprints` lists every repo's items as id + `updatedAt`
/// (no bodies), then one `itemsByID` pass fetches in full only the items `GitHubItemFreshness` calls
/// new or changed, across all repos. Each resolved repo's list is rebuilt in GitHub's order from the
/// fresh copies and the still-current cached ones; an unchanged refresh costs the fingerprint pass
/// alone. `refetchAll` fetches every listed item — the user's explicit refresh, which also picks up
/// what doesn't move `updatedAt` (a renamed label, a swapped blocker).
public struct SyncGitHubItemsUseCase: Sendable {
    private let api: GitHubAPI

    public init(api: GitHubAPI) {
        self.api = api
    }

    /// The fresh list of `kind` in `states` per repo, keyed by `owner/name`. `cached` holds each
    /// repo's last-known items under the same key. A repo that didn't resolve (inaccessible) has no
    /// entry, so the caller keeps its cache.
    public func callAsFunction(repos: [(owner: String, name: String)], kind: GitHubItemKind,
                               states: Set<GitHubItemState>, cached: [String: [GitHubItem]],
                               refetchAll: Bool = false) async throws -> [String: GitHubItemList] {
        guard !repos.isEmpty else { return [:] }
        let lists = try await api.itemFingerprints(repos: repos, kind: kind, states: states)
        let toFetch = lists.flatMap { list in
            let key = list.repositoryNameWithOwner
            return GitHubItemFreshness.idsToFetch(list.fingerprints, cached: cached[key] ?? [], refetchAll: refetchAll)
                .map { (id: $0, repository: key) }
        }
        let fetched = toFetch.isEmpty ? [] : try await api.itemsByID(toFetch)
        let requested = GitHubItemStates.requested(for: kind, selected: states)
        var result: [String: GitHubItemList] = [:]
        for list in lists {
            let key = list.repositoryNameWithOwner
            let items = GitHubItemFreshness.assemble(list.fingerprints, cached: cached[key] ?? [],
                                                     fetched: fetched, states: requested)
            result[key] = GitHubItemList(items: items, reachedHistoryCap: list.reachedHistoryCap)
        }
        return result
    }
}
