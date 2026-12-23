import Domain
import Foundation

/// GraphQL DTOs for the actor/label fields of an issue/PR node. Split out of `GitHubAPIClient` to
/// keep that file under the line-length cap; `ItemNode` references them through the module.
/// `internal`, not `private`, so the cross-file references resolve.

/// A GitHub actor (author or assignee): login + optional avatar.
struct AuthorDTO: Decodable {
    let login: String
    let avatarUrl: String?
    func toDomain() -> GitHubActor {
        GitHubActor(login: login, avatarURL: avatarUrl.flatMap(URL.init(string:)))
    }
}

/// A connection of actors (e.g. `assignees`) — same node shape as the author, reusing `AuthorDTO`.
struct ActorConnection: Decodable {
    let nodes: [AuthorDTO]
}

struct LabelConnection: Decodable {
    let nodes: [Label]
    /// `color` is GitHub's `Label.color`: a 6-char hex string with no leading `#`. Optional so a
    /// response (or test fixture) that selects only `name` still decodes.
    struct Label: Decodable { let name: String; let color: String? }
}

/// A PR's still-open review requests. `requestedReviewer` is a GraphQL union (User/Team/Mannequin/
/// Bot); we select only the `User` inline fragment, so a team request's node has no `login` — hence
/// the tolerant optional fields (a strict `AuthorDTO` would fail to decode it). Non-user requests
/// map to nil and drop out.
struct ReviewRequestConnection: Decodable {
    let nodes: [Node]
    struct Node: Decodable { let requestedReviewer: ReviewerRef? }
    struct ReviewerRef: Decodable { let login: String?; let avatarUrl: String? }
}

/// A PR's latest review per author (GitHub's `latestReviews`): the author plus the review `state`
/// (`APPROVED`/`CHANGES_REQUESTED`/`COMMENTED`/`DISMISSED`). `author` is optional so a deleted
/// account's review still decodes (and then drops out).
struct LatestReviewConnection: Decodable {
    let nodes: [Node]
    struct Node: Decodable { let author: AuthorDTO?; let state: String }
}

/// One issue/PR node. The list queries fill the lead fields; the detail query also sets
/// `typeName` and the PR's `commits` rollup; the by-id query sets `typeName` and `repository`, since
/// its nodes come from many repos. PR-only fields stay nil for issues. Lives here (not in
/// `GitHubAPIClient`) for the same line-cap reason as the DTOs above; the `commits`/`files`/context
/// connection DTOs it references stay `internal` in `GitHubAPIClient`, so the cross-file refs resolve.
struct ItemNode: Decodable {
    let id: String
    let number: Int
    let title: String
    let body: String
    let createdAt: Date
    let updatedAt: Date?
    let state: String
    let author: AuthorDTO?
    let labels: LabelConnection?
    let isDraft: Bool?
    let additions: Int?
    let deletions: Int?
    let headRefName: String?
    let isCrossRepository: Bool?
    let mergeable: String?
    let mergeStateStatus: String?
    let baseRefName: String?
    let typeName: String?
    let commits: CommitConnection?
    let files: FilesConnection?
    let parent: ParentRef?
    let assignees: ActorConnection?
    let milestone: MilestoneRef?
    let reviewRequests: ReviewRequestConnection?
    let latestReviews: LatestReviewConnection?
    let blockedBy: BlockerConnection?
    let issueDependenciesSummary: DependencySummary?
    let repository: RepositoryRef?

    /// The sub-issue parent, when this issue is one — only its `number` is needed to group locally.
    struct ParentRef: Decodable { let number: Int }
    /// The item's milestone — only its `title` is surfaced.
    struct MilestoneRef: Decodable { let title: String }
    /// A repository named by its `owner/name`.
    struct RepositoryRef: Decodable { let nameWithOwner: String }
    /// GitHub's blocker counts for an issue; only the total (any repo, open or closed) is read.
    struct DependencySummary: Decodable { let totalBlockedBy: Int }
    /// An issue's "blocked by" list: each blocker's number and repo. Issue-only (a PR has no
    /// `blockedBy`). A node is null when the token can't read the blocker (another org's private
    /// repo), so the elements are optional and the nulls drop out.
    struct BlockerConnection: Decodable {
        let nodes: [Blocker?]
        struct Blocker: Decodable { let number: Int; let repository: RepositoryRef }
    }

    enum CodingKeys: String, CodingKey {
        case id, number, title, body, createdAt, updatedAt, state, author, labels
        case isDraft, additions, deletions, headRefName, isCrossRepository, commits, files, parent
        case assignees, milestone, mergeable, mergeStateStatus, baseRefName
        case reviewRequests, latestReviews, blockedBy, issueDependenciesSummary, repository
        case typeName = "__typename"
    }

    /// CI checks pulled from the PR's status-check rollup (empty for issues / no checks).
    var rollupChecks: [GitHubCheck] {
        commits?.nodes.first?.commit.statusCheckRollup?.contexts.nodes.compactMap { $0.toDomain() } ?? []
    }

    /// The files a PR changed (empty for issues, or a PR whose `files` GraphQL field is absent).
    var changedFiles: [GitHubFile] {
        files?.nodes.map { $0.toDomain() } ?? []
    }

    /// The PR's reviewers, merging the still-pending `reviewRequests` (users only) with the
    /// per-author `latestReviews` via the Domain rule. Nil when there are none — keeps issues (and
    /// the cache) from gaining an empty array.
    var reviewers: [GitHubReviewer]? {
        let requested: [GitHubActor] = reviewRequests?.nodes.compactMap { node in
            guard let login = node.requestedReviewer?.login else { return nil }
            return GitHubActor(login: login, avatarURL: node.requestedReviewer?.avatarUrl.flatMap(URL.init(string:)))
        } ?? []
        let reviews: [(GitHubActor, GitHubReviewState)] = latestReviews?.nodes.compactMap { node in
            guard let author = node.author?.toDomain() else { return nil }
            return (author, GitHubReviewState(graphQL: node.state))
        } ?? []
        let merged = GitHubReviewer.merge(requested: requested, reviews: reviews)
        return merged.isEmpty ? nil : merged
    }

    func toDomain(kind: GitHubItemKind, repoNameWithOwner: String,
                  comments: [GitHubComment] = [], checks: [GitHubCheck] = [],
                  files: [GitHubFile]? = nil) -> GitHubItem {
        GitHubItem(
            id: id, number: number, kind: kind, title: title,
            state: GitHubItem.state(fromGraphQL: state),
            author: author?.toDomain() ?? .ghost,
            createdAt: createdAt, body: body, repositoryNameWithOwner: repoNameWithOwner,
            labels: labels?.nodes.map(\.name) ?? [], isDraft: isDraft ?? false,
            branch: headRefName, additions: additions, deletions: deletions,
            comments: comments, checks: checks, files: files,
            tasks: GitHubTask.parse(markdownBody: body), parentNumber: parent?.number,
            assignees: assignees?.nodes.map { $0.toDomain() },
            milestone: milestone?.title,
            labelColors: labelColorMap,
            mergeable: mergeableBool, mergeStateStatus: mergeStateStatus, baseRefName: baseRefName,
            reviewers: reviewers, isCrossRepository: isCrossRepository,
            // A by-id node names its own repo as GitHub spells it, the surest match for its blockers'.
            blockedBy: sameRepoBlockers(in: repository?.nameWithOwner ?? repoNameWithOwner),
            updatedAt: updatedAt, blockedByTotal: issueDependenciesSummary?.totalBlockedBy)
    }

    /// A node read by id: its kind comes from the node (`__typename`), its repo name from the request
    /// (`repository`, the `owner/name` the list pass listed it under).
    func toDomainByID(repository: String) -> GitHubItem {
        let kind: GitHubItemKind = typeName == "PullRequest" ? .pullRequest : .issue
        return toDomain(kind: kind, repoNameWithOwner: repository)
    }

    /// The numbers of this issue's blockers in its own repo, or nil when there are none — keeps PRs,
    /// unblocked issues and the cache from gaining an empty array. A blocker in another repo is
    /// dropped, as the REST `dependencies/blocked_by` path did (its number could collide with a
    /// local one). GitHub names are case-insensitive, so the repo match is too.
    private func sameRepoBlockers(in repoNameWithOwner: String) -> [Int]? {
        let numbers = (blockedBy?.nodes ?? []).compactMap { node -> Int? in
            guard let node,
                  node.repository.nameWithOwner.caseInsensitiveCompare(repoNameWithOwner) == .orderedSame
            else { return nil }
            return node.number
        }
        return numbers.isEmpty ? nil : numbers
    }

    /// GitHub's `MergeableState` enum (MERGEABLE/CONFLICTING/UNKNOWN) flattened to the Domain's
    /// tri-state `Bool?`: known-good → true, known-conflicting → false, not-yet-computed → nil.
    private var mergeableBool: Bool? {
        switch mergeable?.uppercased() {
        case "MERGEABLE":   return true
        case "CONFLICTING": return false
        default:            return nil
        }
    }

    /// Label name → hex color for the labels that carry one. Nil when none does — keeps items
    /// (and the cache) from gaining an empty dictionary. Both the list and detail queries select
    /// `color`, so a lead row carries it too.
    private var labelColorMap: [String: String]? {
        let pairs = labels?.nodes.compactMap { node in node.color.map { (node.name, $0) } } ?? []
        return pairs.isEmpty ? nil : Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }
}
