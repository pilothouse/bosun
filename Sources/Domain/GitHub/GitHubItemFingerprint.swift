import Foundation

/// What the cheap list pass reports for one issue/PR: enough to tell whether a cached copy is still
/// current, without its body. `updatedAt` moves on almost every change GitHub records (title, body,
/// state, labels, assignees, milestone, draft, pushes, comments); the sub-issue parent and the
/// blocker count are carried as well because adding a parent or a blocker does *not* move it. Both
/// are nil for pull requests. Pure value type, compared by `GitHubItemFreshness`.
public struct GitHubItemFingerprint: Sendable, Equatable {
    public let id: String
    public let updatedAt: Date
    public let parentNumber: Int?
    public let blockedByTotal: Int?

    public init(id: String, updatedAt: Date, parentNumber: Int? = nil, blockedByTotal: Int? = nil) {
        self.id = id
        self.updatedAt = updatedAt
        self.parentNumber = parentNumber
        self.blockedByTotal = blockedByTotal
    }
}

/// One repo's fingerprint list: its items in GitHub's order, and whether a closed/merged history
/// was cut at `GitHubItemStates.historyCap`. A batch returns one of these per repo that *resolved*
/// — an inaccessible repo is omitted rather than reported empty, so the caller keeps its cache.
public struct GitHubRepoFingerprints: Sendable, Equatable {
    public let repositoryNameWithOwner: String
    public let fingerprints: [GitHubItemFingerprint]
    public let reachedHistoryCap: Bool

    public init(repositoryNameWithOwner: String, fingerprints: [GitHubItemFingerprint],
                reachedHistoryCap: Bool = false) {
        self.repositoryNameWithOwner = repositoryNameWithOwner
        self.fingerprints = fingerprints
        self.reachedHistoryCap = reachedHistoryCap
    }
}
