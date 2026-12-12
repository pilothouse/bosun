import Foundation

/// Another issue/PR an Owners item points at (a blocker, a blocked item, a parent epic, a linked PR).
/// It may not be on the board at all, so it carries what a row needs to show it on its own.
/// `repo` is GitHub's canonical `nameWithOwner`, so `key` matches `MissionItemRef.key`.
public struct OwnerItemRef: Sendable, Equatable, Hashable {
    public let nodeID: String
    public let repo: String
    public let number: Int
    public let title: String
    public let isOpen: Bool

    public init(nodeID: String, repo: String, number: Int, title: String, isOpen: Bool) {
        self.nodeID = nodeID
        self.repo = repo
        self.number = number
        self.title = title
        self.isOpen = isOpen
    }

    /// `owner/repo#n`.
    public var key: String { "\(repo)#\(number)" }
}

/// A pull request's review decision as GitHub reports it; nil on an item means none (issues, or a
/// repo that requires no review).
public enum OwnerReviewDecision: String, Sendable, Equatable {
    case approved
    case changesRequested
    case reviewRequired
}

/// The combined CI result on a pull request's last commit.
public enum OwnerChecks: String, Sendable, Equatable {
    case passing
    case failing
    case pending
    case noChecks
}

/// One recent comment: who wrote it, whether that account is a bot, and when.
public struct OwnerComment: Sendable, Equatable {
    public let login: String
    public let isBot: Bool
    public let createdAt: Date

    public init(login: String, isBot: Bool, createdAt: Date) {
        self.login = login
        self.isBot = isBot
        self.createdAt = createdAt
    }
}

/// GitHub's sub-issue summary: how many sub-issues an issue has and how many are closed.
public struct OwnerSubIssueSummary: Sendable, Equatable {
    public let completed: Int
    public let total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

/// An open issue or pull request on the Owners board, with only the fields the Owners rules read.
/// `closes` holds the issues a PR closes, or the PRs that close an issue. `matches` records which
/// "Mine" searches found it (filled in by `MineSearch.merge`).
public struct OwnerItem: Sendable, Equatable {
    public let nodeID: String
    public let repo: String
    public let number: Int
    public let kind: GitHubItemKind
    public let title: String
    public let url: URL
    public let createdAt: Date
    public let updatedAt: Date
    public let isDraft: Bool
    /// The author's login; nil for a deleted account.
    public let author: String?
    public let authorIsBot: Bool
    /// Users and team slugs a review is requested from.
    public let requestedReviewers: [String]
    public let reviewDecision: OwnerReviewDecision?
    public let checks: OwnerChecks
    public let lastCommitAt: Date?
    public let recentComments: [OwnerComment]
    public let blockedBy: [OwnerItemRef]
    public let blocking: [OwnerItemRef]
    public let parent: OwnerItemRef?
    public let subIssues: OwnerSubIssueSummary?
    public let closes: [OwnerItemRef]
    public internal(set) var matches: Set<MineSearch>
    /// GitHub's count of OPEN blockers and of OPEN items this one blocks (`issueDependenciesSummary`).
    /// The `blockedBy` / `blocking` lists are capped and include closed items, so these counts are what
    /// says an item is still blocked when its open blockers didn't fit. Nil when unknown (pull requests).
    public let openBlockedByCount: Int?
    public let openBlockingCount: Int?

    public init(nodeID: String, repo: String, number: Int, kind: GitHubItemKind, title: String,
                url: URL, createdAt: Date, updatedAt: Date, isDraft: Bool = false,
                author: String? = nil, authorIsBot: Bool = false, requestedReviewers: [String] = [],
                reviewDecision: OwnerReviewDecision? = nil,
                checks: OwnerChecks = .noChecks, lastCommitAt: Date? = nil,
                recentComments: [OwnerComment] = [], blockedBy: [OwnerItemRef] = [],
                blocking: [OwnerItemRef] = [], parent: OwnerItemRef? = nil,
                subIssues: OwnerSubIssueSummary? = nil, closes: [OwnerItemRef] = [],
                matches: Set<MineSearch> = [], openBlockedByCount: Int? = nil, openBlockingCount: Int? = nil) {
        self.nodeID = nodeID
        self.repo = repo
        self.number = number
        self.kind = kind
        self.title = title
        self.url = url
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isDraft = isDraft
        self.author = author
        self.authorIsBot = authorIsBot
        self.requestedReviewers = requestedReviewers
        self.reviewDecision = reviewDecision
        self.checks = checks
        self.lastCommitAt = lastCommitAt
        self.recentComments = recentComments
        self.blockedBy = blockedBy
        self.blocking = blocking
        self.parent = parent
        self.subIssues = subIssues
        self.closes = closes
        self.matches = matches
        self.openBlockedByCount = openBlockedByCount
        self.openBlockingCount = openBlockingCount
    }

    /// `owner/repo#n`, the same key a session link uses.
    public var key: String { "\(repo)#\(number)" }

    /// The owner login: the part of `repo` before the `/`.
    public var owner: String { OwnersKeyFormat.owner(ofRepo: repo) }

    /// An issue with at least one sub-issue. It is tracked through its sub-issues, never on its own.
    public var isEpic: Bool { kind == .issue && (subIssues?.total ?? 0) > 0 }

    /// This item as another item points at it. Open, as every item the "Mine" searches return is.
    public var ref: OwnerItemRef {
        OwnerItemRef(nodeID: nodeID, repo: repo, number: number, title: title, isOpen: true)
    }
}

/// A terminal session linked to an Owners item, and whether it rang the bell for input.
public struct OwnersSessionLink: Sendable, Equatable {
    public let sessionID: String
    public let itemKey: String
    public let needsYou: Bool

    public init(sessionID: String, itemKey: String, needsYou: Bool) {
        self.sessionID = sessionID
        self.itemKey = itemKey
        self.needsYou = needsYou
    }
}
