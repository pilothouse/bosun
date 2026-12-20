import Application
import Domain
import Foundation

// MARK: - Offline Owners seed for UI-test mode
//
// Inert unless `CompositionRoot.appMode == .uiTest`. Feeds the Owners sidebar through the real
// `LoadOwnersUseCase` with items that show every state: your move (red CI on your PR, a review
// request), blocked with its blocker on the board (also from another repo, for a ghost row), waiting
// and stale, an epic with sub-issues, and plain ready work. Names, titles and the viewer
// (`UITestFixtures.login`) match the classic seed in `UITestSupport.swift`, so a tile and its card
// say the same thing.

/// The seed items. Dates count back from the start of today (like `UITestFixtures`), so "waiting
/// 4d" reads the same all day and the 30-day comment window always holds.
enum UITestOwnersFixtures {
    private static let viewer = UITestFixtures.login
    private static let base = Calendar(identifier: .gregorian).startOfDay(for: Date())
    private static func hoursAgo(_ hours: Double) -> Date { base.addingTimeInterval(-hours * 3_600) }
    private static func daysAgo(_ days: Double) -> Date { hoursAgo(days * 24) }

    private static func ref(_ repo: String, _ number: Int, _ title: String) -> OwnerItemRef {
        OwnerItemRef(nodeID: nodeID(repo, number), repo: repo, number: number, title: title, isOpen: true)
    }

    private static func nodeID(_ repo: String, _ number: Int) -> String {
        "OWN_\(repo.replacingOccurrences(of: "/", with: "_"))_\(number)"
    }

    private static func url(_ repo: String, _ kind: GitHubItemKind, _ number: Int) -> URL {
        URL(string: "https://github.com/\(repo)/\(kind == .pullRequest ? "pull" : "issues")/\(number)")!
    }

    private static let atlasAPI = "harborworks/atlas-api"
    private static let atlasWeb = "harborworks/atlas-web"
    private static let beacon = "lighthouse-labs/beacon"
    private static let dotfiles = "deckhand/dotfiles"

    private static let streamLogsPR = "Stream large dispatch logs instead of buffering them"
    private static let streamLogsIssue = "Stream logs instead of buffering"
    private static let workerOOM = "Worker OOMs on dispatch runs over ~50k log lines"
    private static let quietMode = "Add a quiet mode to the CLI"
    private static let quietFlag = "Parse a --quiet flag"
    private static let logTail = "Show the dispatch log tail on the run page"

    static let items: [OwnerItem] = [
        // Your move: your PR with red CI, which closes #468.
        OwnerItem(nodeID: nodeID(atlasAPI, 482), repo: atlasAPI, number: 482, kind: .pullRequest,
                  title: streamLogsPR, url: url(atlasAPI, .pullRequest, 482),
                  createdAt: hoursAgo(48), updatedAt: hoursAgo(4), author: viewer,
                  requestedReviewers: ["ravi-n"], reviewDecision: .reviewRequired, checks: .failing,
                  lastCommitAt: hoursAgo(4), closes: [ref(atlasAPI, 468, streamLogsIssue)],
                  matches: [.authoredPRs]),
        // Your move: someone asked for your review.
        OwnerItem(nodeID: nodeID(atlasAPI, 479), repo: atlasAPI, number: 479, kind: .pullRequest,
                  title: "Add retry budget to the SSH agent runner", url: url(atlasAPI, .pullRequest, 479),
                  createdAt: hoursAgo(66), updatedAt: hoursAgo(26), author: "ravi-n",
                  requestedReviewers: [viewer], checks: .passing, lastCommitAt: hoursAgo(30),
                  matches: [.reviewRequests]),
        // Blocked: the tracking issue waits on the repro in #480 (as the classic list's #468 `blockedBy`).
        OwnerItem(nodeID: nodeID(atlasAPI, 468), repo: atlasAPI, number: 468, kind: .issue,
                  title: streamLogsIssue, url: url(atlasAPI, .issue, 468),
                  createdAt: hoursAgo(240), updatedAt: hoursAgo(20), author: viewer,
                  blockedBy: [ref(atlasAPI, 480, workerOOM)], blocking: [ref(atlasWeb, 91, logTail)],
                  closes: [ref(atlasAPI, 482, streamLogsPR)], matches: [.authoredIssues]),
        // Ready, and closing it frees #468.
        OwnerItem(nodeID: nodeID(atlasAPI, 480), repo: atlasAPI, number: 480, kind: .issue,
                  title: workerOOM, url: url(atlasAPI, .issue, 480),
                  createdAt: hoursAgo(72), updatedAt: hoursAgo(30), author: "ravi-n",
                  blocking: [ref(atlasAPI, 468, streamLogsIssue)], matches: [.assignedIssues]),
        // Blocked from another repo: the run page waits on the log streaming in atlas-api#468, so it
        // folds under #468 there and its own repo shows a ghost row ("#91 sits under atlas-api#468").
        OwnerItem(nodeID: nodeID(atlasWeb, 91), repo: atlasWeb, number: 91, kind: .issue,
                  title: logTail, url: url(atlasWeb, .issue, 91),
                  createdAt: hoursAgo(50), updatedAt: hoursAgo(22), author: viewer,
                  blockedBy: [ref(atlasAPI, 468, streamLogsIssue)], matches: [.authoredIssues]),
        // Waiting (stale): you replied last four days ago, after mira-q asked.
        OwnerItem(nodeID: nodeID(atlasWeb, 88), repo: atlasWeb, number: 88, kind: .issue,
                  title: "Billing page copy", url: url(atlasWeb, .issue, 88),
                  createdAt: daysAgo(9), updatedAt: daysAgo(4), author: "mira-q",
                  recentComments: [OwnerComment(login: "mira-q", isBot: false, createdAt: daysAgo(6)),
                                   OwnerComment(login: viewer, isBot: false, createdAt: daysAgo(4))],
                  matches: [.assignedIssues]),
        // An epic, one sub-issue done off the board; #307 waits on #306 inside the epic.
        OwnerItem(nodeID: nodeID(beacon, 305), repo: beacon, number: 305, kind: .issue,
                  title: quietMode, url: url(beacon, .issue, 305),
                  createdAt: hoursAgo(90), updatedAt: hoursAgo(10), author: viewer,
                  subIssues: OwnerSubIssueSummary(completed: 1, total: 3), matches: [.authoredIssues]),
        OwnerItem(nodeID: nodeID(beacon, 306), repo: beacon, number: 306, kind: .issue,
                  title: quietFlag, url: url(beacon, .issue, 306),
                  createdAt: hoursAgo(88), updatedAt: hoursAgo(12), author: viewer,
                  blocking: [ref(beacon, 307, "Only print on failure in quiet mode")],
                  parent: ref(beacon, 305, quietMode), matches: [.authoredIssues]),
        OwnerItem(nodeID: nodeID(beacon, 307), repo: beacon, number: 307, kind: .issue,
                  title: "Only print on failure in quiet mode", url: url(beacon, .issue, 307),
                  createdAt: hoursAgo(88), updatedAt: hoursAgo(12), author: viewer,
                  blockedBy: [ref(beacon, 306, quietFlag)], parent: ref(beacon, 305, quietMode),
                  matches: [.authoredIssues]),
        // Ready: nothing blocks it and nobody waits.
        OwnerItem(nodeID: nodeID(dotfiles, 3), repo: dotfiles, number: 3, kind: .issue,
                  title: "zsh prompt is slow over mosh", url: url(dotfiles, .issue, 3),
                  createdAt: hoursAgo(100), updatedAt: hoursAgo(100), author: viewer,
                  matches: [.authoredIssues, .assignedIssues])
    ]
}

/// The Owners ports in UI-test mode: each search answers, in one page, the items that list it in
/// `matches`; `items(ids:)` answers from the same items; blocker edits change them (both sides, as
/// GitHub does), so the next read shows the edit. Never touches the network.
actor FakeOwnersAPI: GitHubMineSearch, GitHubBlockerEditing {
    private var items: [OwnerItem]

    init(items: [OwnerItem] = UITestOwnersFixtures.items) {
        self.items = items
    }

    func search(_ search: MineSearch, after cursor: String?) async throws -> MineSearchPage {
        let hits = items.filter { $0.matches.contains(search) }
        return MineSearchPage(items: hits, hasNextPage: false, endCursor: nil, total: hits.count,
                              rateLimit: nil, cost: 0, viewer: UITestFixtures.login)
    }

    func items(ids: [String]) async throws -> [OwnerItem] {
        let wanted = Set(ids)
        return items.filter { wanted.contains($0.nodeID) }
    }

    func addBlockedBy(issueID: String, blockingIssueID: String) async throws {
        guard let target = item(issueID), let blocker = item(blockingIssueID) else { throw GitHubAPIError.notFound }
        items = BlockerEditPolicy.applying(BlockerEdit(action: .add, target: target.ref, blocker: blocker.ref),
                                           to: items)
    }

    func removeBlockedBy(issueID: String, blockingIssueID: String) async throws {
        guard let target = item(issueID) else { throw GitHubAPIError.notFound }
        guard let blocker = target.blockedBy.first(where: { $0.nodeID == blockingIssueID }) else {
            throw GitHubAPIError.graphQL("The issue is not blocked by that issue.")
        }
        items = BlockerEditPolicy.applying(BlockerEdit(action: .remove, target: target.ref, blocker: blocker),
                                           to: items)
    }

    private func item(_ nodeID: String) -> OwnerItem? {
        items.first { $0.nodeID == nodeID }
    }
}
