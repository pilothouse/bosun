import Domain
import Foundation

/// Wire shapes for `GitHubMineQueries` and their mapping into `OwnerItem`. Node lists decode as
/// optionals because GitHub nulls a node the token can't read instead of leaving it out; nulls are
/// dropped. Every item field is optional so a node of another type (`nodes(ids:)` with a repo id)
/// still decodes, then maps to nil.

/// `{ rateLimit, viewer { login }, search { issueCount pageInfo nodes } }`.
struct MineSearchResponse: Decodable {
    let rateLimit: MineRateLimit?
    let viewer: Viewer?
    let search: Search

    struct Viewer: Decodable { let login: String }

    struct Search: Decodable {
        let issueCount: Int
        let pageInfo: PageInfo
        let nodes: [MineNode?]
    }
}

/// `{ rateLimit, nodes }` for the by-id read.
struct MineNodesResponse: Decodable {
    let rateLimit: MineRateLimit?
    let nodes: [MineNode?]
}

/// GraphQL's own budget report; `limit` is optional so a response without it still decodes.
struct MineRateLimit: Decodable {
    let cost: Int
    let limit: Int?
    let remaining: Int
    let resetAt: Date

    func toDomain() -> RateLimit {
        RateLimit(limit: limit ?? 5_000, remaining: remaining, resetAt: resetAt)
    }
}

/// An item another item points at (blocker, blocked, parent, closing PR / closed issue).
struct MineRef: Decodable {
    let id: String
    let number: Int
    let title: String
    let state: String
    let repository: MineRepository

    func toDomain() -> OwnerItemRef {
        OwnerItemRef(nodeID: id, repo: repository.nameWithOwner, number: number, title: title,
                     isOpen: state == "OPEN")
    }
}

struct MineRepository: Decodable {
    let nameWithOwner: String
}

/// `{ __typename login }` of an author; GitHub nulls it for a deleted account.
struct MineActor: Decodable {
    let typename: String?
    let login: String

    private enum CodingKeys: String, CodingKey {
        case typename = "__typename"
        case login
    }

    /// A GitHub App (`Bot`) or an account named like one (`dependabot[bot]`).
    var isBot: Bool { typename == "Bot" || login.hasSuffix("[bot]") }
}

struct MineNodes<Node: Decodable>: Decodable {
    let nodes: [Node?]
    var present: [Node] { nodes.compactMap { $0 } }
}

struct MineComment: Decodable {
    let createdAt: Date
    let author: MineActor?

    /// GitHub shows a deleted account as "ghost".
    func toDomain() -> OwnerComment {
        OwnerComment(login: author?.login ?? "ghost", isBot: author?.isBot ?? false, createdAt: createdAt)
    }
}

/// A requested reviewer: a user's login or a team's slug.
struct MineReviewRequest: Decodable {
    let requestedReviewer: Reviewer?
    struct Reviewer: Decodable { let login: String?; let slug: String? }
    var name: String? { requestedReviewer.flatMap { $0.login ?? $0.slug } }
}

struct MineCommitNode: Decodable {
    let commit: Commit
    struct Commit: Decodable {
        let committedDate: Date?
        let statusCheckRollup: Rollup?
    }
    struct Rollup: Decodable { let state: String }
}

struct MineSubIssuesSummary: Decodable {
    let total: Int
    let completed: Int
}

/// GitHub's OPEN dependency counts for an issue.
struct MineDependenciesSummary: Decodable {
    let blockedBy: Int
    let blocking: Int
}

/// One Issue or PullRequest node from the `MineIssue` / `MinePull` fragments.
struct MineNode: Decodable {
    let typename: String
    let id: String?
    let number: Int?
    let title: String?
    let url: URL?
    let createdAt: Date?
    let updatedAt: Date?
    let repository: MineRepository?
    let author: MineActor?
    let comments: MineNodes<MineComment>?
    // Issue only
    let parent: MineRef?
    let subIssuesSummary: MineSubIssuesSummary?
    let issueDependenciesSummary: MineDependenciesSummary?
    let blockedBy: MineNodes<MineRef>?
    let blocking: MineNodes<MineRef>?
    let closedByPullRequestsReferences: MineNodes<MineRef>?
    // Pull request only
    let isDraft: Bool?
    let reviewDecision: String?
    let reviewRequests: MineNodes<MineReviewRequest>?
    let commits: MineNodes<MineCommitNode>?
    let closingIssuesReferences: MineNodes<MineRef>?

    private enum CodingKeys: String, CodingKey {
        case typename = "__typename"
        case id, number, title, url, createdAt, updatedAt, repository, author, comments
        case parent, subIssuesSummary, issueDependenciesSummary, blockedBy, blocking
        case closedByPullRequestsReferences
        case isDraft, reviewDecision, reviewRequests, commits, closingIssuesReferences
    }

    /// The item, or nil for a node that isn't an Issue/PullRequest or lacks its identity fields.
    func toDomain() -> OwnerItem? {
        let kind: GitHubItemKind
        switch typename {
        case "Issue": kind = .issue
        case "PullRequest": kind = .pullRequest
        default: return nil
        }
        guard let id, let number, let title, let url, let createdAt, let updatedAt,
              let repo = repository?.nameWithOwner else { return nil }
        let lastCommit = commits?.present.last?.commit
        let closes = kind == .issue ? closedByPullRequestsReferences : closingIssuesReferences
        return OwnerItem(
            nodeID: id, repo: repo, number: number, kind: kind, title: title, url: url,
            createdAt: createdAt, updatedAt: updatedAt, isDraft: isDraft ?? false,
            author: author?.login, authorIsBot: author?.isBot ?? false,
            requestedReviewers: reviewRequests?.present.compactMap(\.name) ?? [],
            reviewDecision: Self.reviewDecision(reviewDecision),
            checks: Self.checks(lastCommit?.statusCheckRollup?.state),
            lastCommitAt: lastCommit?.committedDate,
            recentComments: comments?.present.map { $0.toDomain() } ?? [],
            blockedBy: blockedBy?.present.map { $0.toDomain() } ?? [],
            blocking: blocking?.present.map { $0.toDomain() } ?? [],
            parent: parent?.toDomain(),
            subIssues: subIssuesSummary.map { OwnerSubIssueSummary(completed: $0.completed, total: $0.total) },
            closes: closes?.present.map { $0.toDomain() } ?? [],
            openBlockedByCount: issueDependenciesSummary?.blockedBy,
            openBlockingCount: issueDependenciesSummary?.blocking)
    }

    /// GitHub's `PullRequestReviewDecision`; anything else (or null) is no decision.
    static func reviewDecision(_ value: String?) -> OwnerReviewDecision? {
        switch value {
        case "APPROVED": return .approved
        case "CHANGES_REQUESTED": return .changesRequested
        case "REVIEW_REQUIRED": return .reviewRequired
        default: return nil
        }
    }

    /// GitHub's `StatusState` for the last commit's rollup; null means the commit has no checks.
    static func checks(_ state: String?) -> OwnerChecks {
        switch state {
        case "SUCCESS": return .passing
        case "FAILURE", "ERROR": return .failing
        case "PENDING", "EXPECTED": return .pending
        default: return .noChecks
        }
    }
}
