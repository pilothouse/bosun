import Foundation
@testable import Domain

/// Builds `OwnerItem`s for the Owners tests with only the fields a test cares about. Keys read as
/// GitHub's `owner/repo#n`; every date is relative to `OwnersClock.now`.
enum OwnersClock {
    /// A fixed "now" so ages and the 30-day comment window are deterministic.
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func minutesAgo(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
    static func hoursAgo(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3_600) }
    static func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
}

func ref(_ key: String, title: String = "", isOpen: Bool = true) -> OwnerItemRef {
    let hash = key.lastIndex(of: "#")!
    return OwnerItemRef(nodeID: "node-\(key)", repo: String(key[..<hash]),
                        number: Int(key[key.index(after: hash)...])!, title: title, isOpen: isOpen)
}

func ownerItem(_ key: String, kind: GitHubItemKind = .issue, title: String = "",
               isDraft: Bool = false, updatedAt: Date = OwnersClock.daysAgo(1),
               author: String? = "deckhand", authorIsBot: Bool = false,
               requestedReviewers: [String] = [],
               reviewDecision: OwnerReviewDecision? = nil, checks: OwnerChecks = .noChecks,
               lastCommitAt: Date? = nil, recentComments: [OwnerComment] = [],
               blockedBy: [OwnerItemRef] = [], blocking: [OwnerItemRef] = [],
               parent: OwnerItemRef? = nil, subIssues: OwnerSubIssueSummary? = nil,
               closes: [OwnerItemRef] = [], matches: Set<MineSearch> = [],
               openBlockedByCount: Int? = nil, openBlockingCount: Int? = nil) -> OwnerItem {
    let base = ref(key)
    let path = kind == .pullRequest ? "pull" : "issues"
    return OwnerItem(nodeID: "node-\(key)", repo: base.repo, number: base.number, kind: kind,
                     title: title.isEmpty ? key : title,
                     url: URL(string: "https://github.com/\(base.repo)/\(path)/\(base.number)")!,
                     createdAt: OwnersClock.daysAgo(30), updatedAt: updatedAt, isDraft: isDraft,
                     author: author, authorIsBot: authorIsBot,
                     requestedReviewers: requestedReviewers, reviewDecision: reviewDecision,
                     checks: checks, lastCommitAt: lastCommitAt, recentComments: recentComments,
                     blockedBy: blockedBy, blocking: blocking, parent: parent, subIssues: subIssues,
                     closes: closes, matches: matches, openBlockedByCount: openBlockedByCount,
                     openBlockingCount: openBlockingCount)
}
