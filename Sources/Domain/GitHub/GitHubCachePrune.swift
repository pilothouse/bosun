import Foundation

/// Which per-repo item lists the local GitHub cache keeps. The cache keys each list
/// `owner/name#kind`; a list whose repo is no longer one of the viewer's org repos or own repos (the
/// viewer left the org, the repo was deleted, renamed or fell out of the org listing) can't be
/// opened from the panel any more, so keeping it only grows the file every save rewrites.
///
/// Repos match on the exact `owner/name` (`GitHubRepo.nameWithOwner`) — the same string the data
/// layer builds every cache key from, so a kept repo's lists can't be dropped by a format mismatch.
/// The key format lives here, next to the parse that reads it back, so the two can't drift.
public enum GitHubCachePrune {
    /// The cache key for one repo's list of `kind` items: `owner/name#kind`.
    public static func itemsKey(repoKey: String, kind: GitHubItemKind) -> String {
        "\(repoKey)#\(kind.rawValue)"
    }

    /// The `owner/name` part of an items key: everything before the last `#` (GitHub owner and repo
    /// names never contain `#`). A key without one is all repo.
    static func repoKey(ofItemsKey key: String) -> String {
        guard let hash = key.lastIndex(of: "#") else { return key }
        return String(key[..<hash])
    }

    /// `items` without the lists whose repo is outside `orgs`' repositories ∪ `viewerRepos`.
    public static func pruned<Value>(_ items: [String: Value], orgs: [GitHubOrg],
                                     viewerRepos: [GitHubRepo]) -> [String: Value] {
        let inScope = Set((orgs.flatMap(\.repositories) + viewerRepos).map(\.nameWithOwner))
        return items.filter { inScope.contains(repoKey(ofItemsKey: $0.key)) }
    }
}
