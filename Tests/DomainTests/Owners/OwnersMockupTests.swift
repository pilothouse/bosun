import XCTest
@testable import Domain

/// The demo's GitHub items (its Jira project left out), rebuilt as GitHub would report them, so the
/// Owners rules can be checked against what the demo shows. The viewer is `deckhand`.
enum OwnersMockup {
    static let owners = ["harborworks", "lighthouse-labs", "northwind-io", "deckhand"]

    static let items: [OwnerItem] = [
        ownerItem("harborworks/atlas-api#482", kind: .pullRequest,
                  title: "Stream large dispatch logs instead of buffering",
                  updatedAt: OwnersClock.minutesAgo(40), checks: .failing,
                  lastCommitAt: OwnersClock.minutesAgo(45), closes: [ref("harborworks/atlas-api#468")],
                  matches: [.authoredPRs]),
        ownerItem("harborworks/atlas-api#479", kind: .pullRequest, title: "Add a retry budget to the SSH agent runner",
                  updatedAt: OwnersClock.daysAgo(1), author: "mara-o", requestedReviewers: ["deckhand"],
                  matches: [.reviewRequests]),
        ownerItem("harborworks/atlas-api#468", title: "Stream logs instead of buffering",
                  updatedAt: OwnersClock.hoursAgo(3),
                  blocking: [ref("harborworks/atlas-api#480"), ref("harborworks/atlas-web#91")],
                  closes: [ref("harborworks/atlas-api#482")], matches: [.assignedIssues]),
        ownerItem("harborworks/atlas-api#480", title: "Worker OOMs on dispatch runs over ~50k lines",
                  updatedAt: OwnersClock.daysAgo(2), blockedBy: [ref("harborworks/atlas-api#468")]),
        ownerItem("harborworks/atlas-api#455", title: "Flaky integration test: DispatchPolicyTests"),
        ownerItem("harborworks/atlas-web#91", title: "Show the dispatch log tail on the run page",
                  updatedAt: OwnersClock.hoursAgo(6), blockedBy: [ref("harborworks/atlas-api#468")]),
        ownerItem("harborworks/atlas-web#88", title: "Billing page copy", recentComments: [
            OwnerComment(login: "mara-o", isBot: false, createdAt: OwnersClock.daysAgo(6)),
            OwnerComment(login: "deckhand", isBot: false, createdAt: OwnersClock.daysAgo(4))
        ]),
        ownerItem("lighthouse-labs/beacon#312", title: "Coalesce reconnect heartbeats",
                  blocking: [ref("lighthouse-labs/beacon#308")]),
        ownerItem("lighthouse-labs/beacon#305", title: "Offline mode",
                  subIssues: OwnerSubIssueSummary(completed: 2, total: 5)),
        ownerItem("lighthouse-labs/beacon#306", title: "Cache the last session snapshot",
                  parent: ref("lighthouse-labs/beacon#305")),
        ownerItem("lighthouse-labs/beacon#308", title: "Queue writes while offline",
                  blockedBy: [ref("lighthouse-labs/beacon#312")], parent: ref("lighthouse-labs/beacon#305")),
        ownerItem("lighthouse-labs/beacon#309", title: "Wording for the merge prompt", author: "mara-o",
                  recentComments: [
            OwnerComment(login: "deckhand", isBot: false, createdAt: OwnersClock.daysAgo(2))
        ], parent: ref("lighthouse-labs/beacon#305")),
        ownerItem("northwind-io/portal#57", kind: .pullRequest, title: "Partner SSO callback", isDraft: true),
        ownerItem("northwind-io/portal#54", kind: .pullRequest, title: "Fix the time zone on invoice dates",
                  requestedReviewers: ["dana-k"], reviewDecision: .reviewRequired,
                  lastCommitAt: OwnersClock.daysAgo(2)),
        ownerItem("deckhand/dotfiles#4", title: "Move the zsh prompt to starship"),
        ownerItem("deckhand/scratchpad#2", title: "Try forge-agnostic dispatch against Gitea")
    ]

    static let sessions = [
        OwnersSessionLink(sessionID: "s1", itemKey: "lighthouse-labs/beacon#312", needsYou: true),
        OwnersSessionLink(sessionID: "s2", itemKey: "harborworks/atlas-api#482", needsYou: false),
        OwnersSessionLink(sessionID: "s3", itemKey: "harborworks/atlas-api#480", needsYou: false),
        OwnersSessionLink(sessionID: "s4", itemKey: "harborworks/atlas-api#479", needsYou: false)
    ]

    static let board = OwnersBoard(items: items, viewer: "deckhand", sessions: sessions, now: OwnersClock.now)
}

/// Checks the Owners rules against what the demo shows: chip counts, owner order and counts lines,
/// folds and ghost rows, pills, filters, relations, tile emphasis and the explanation sentences.
final class OwnersMockupTests: XCTestCase {
    private let board = OwnersMockup.board

    private func sections(_ filter: OwnersFilter = .all) -> [OwnersSection] {
        OwnersLayout.sections(board, filter: filter, ownerOrder: OwnersMockup.owners)
    }

    /// Each group's rows as the sidebar writes them: short keys, fold depth as indent, ghost text.
    private func lines(_ filter: OwnersFilter = .all) -> [String: [String]] {
        var byRepo: [String: [String]] = [:]
        for group in sections(filter).flatMap(\.groups) {
            byRepo[group.repo] = group.rows.map { row in
                switch row {
                case .item(let key, let depth):
                    return String(repeating: "  ", count: depth) + OwnersKeyFormat.short(key, inRepo: group.repo)
                case .ghost(let key, let host):
                    return "\(OwnersKeyFormat.short(key, inRepo: group.repo)) sits under "
                        + OwnersKeyFormat.short(host, inRepo: group.repo)
                }
            }
        }
        return byRepo
    }

    private func pills(_ key: String, inRepo repo: String) -> [String] {
        board.pills(for: key).map { $0.label(inRepo: repo) }
    }

    func testChipCounts() {
        XCTAssertEqual(OwnersFilter.allCases.map { board.counts.count(for: $0) }, [15, 3, 9, 3, 3])
        XCTAssertEqual(board.counts.summary, "9 ready · 3 blocked · 3 waiting")
    }

    func testOwnersInBallOrderWithTheirCountsLines() {
        let all = sections()
        XCTAssertEqual(all.map(\.owner), ["harborworks", "lighthouse-labs", "northwind-io", "deckhand"])
        XCTAssertEqual(all.map(\.ball), [.you, .you, .them, .nobody])
        XCTAssertEqual(all.map(\.counts.summary), ["4 ready · 2 blocked · 1 waiting", "2 ready · 1 blocked · 1 waiting",
                                                   "1 ready · 1 waiting", "2 ready"])
    }

    func testAllFilterFoldsAndGhosts() {
        XCTAssertEqual(lines(), [
            "harborworks/atlas-api": ["#479", "#482", "#468", "  #480", "  atlas-web#91", "#455"],
            "harborworks/atlas-web": ["#88", "#91 sits under atlas-api#468"],
            "lighthouse-labs/beacon": ["#312", "#305", "  #306", "  #309", "  #308"],
            "northwind-io/portal": ["#57", "#54"],
            "deckhand/dotfiles": ["#4"],
            "deckhand/scratchpad": ["#2"]
        ])
    }

    func testGroupCountsLeaveEpicsOut() {
        XCTAssertEqual(sections().flatMap(\.groups).map(\.openCount), [5, 2, 4, 2, 1, 1])
    }

    func testPillsAsTheCardsShowThem() {
        let api = "harborworks/atlas-api"
        XCTAssertEqual(pills("\(api)#482", inRepo: api), ["your move"])
        XCTAssertEqual(pills("\(api)#479", inRepo: api), ["your move"])
        XCTAssertEqual(pills("\(api)#468", inRepo: api), ["ready", "frees 2"])
        XCTAssertEqual(pills("\(api)#480", inRepo: api), ["blocked by #468"])
        XCTAssertEqual(pills("harborworks/atlas-web#91", inRepo: api), ["blocked by #468"])
        XCTAssertEqual(pills("\(api)#455", inRepo: api), ["ready"])
        XCTAssertEqual(pills("harborworks/atlas-web#88", inRepo: "harborworks/atlas-web"), ["waiting 4d"])
        let beacon = "lighthouse-labs/beacon"
        XCTAssertEqual(pills("\(beacon)#312", inRepo: beacon), ["your move", "frees 1"])
        XCTAssertEqual(pills("\(beacon)#305", inRepo: beacon), ["2/5 done"])
        XCTAssertEqual(pills("\(beacon)#306", inRepo: beacon), ["ready"])
        XCTAssertEqual(pills("\(beacon)#309", inRepo: beacon), ["waiting 2d"])
        XCTAssertEqual(pills("\(beacon)#308", inRepo: beacon), ["blocked by #312"])
        XCTAssertEqual(pills("northwind-io/portal#57", inRepo: "northwind-io/portal"), ["draft"])
        XCTAssertEqual(pills("northwind-io/portal#54", inRepo: "northwind-io/portal"), ["waiting 2d"])
    }

    func testOnlyTheFourDayWaitIsStale() {
        XCTAssertEqual(board.pills(for: "harborworks/atlas-web#88"), [.waiting(age: 4 * 86_400, isStale: true)])
        XCTAssertEqual(board.pills(for: "lighthouse-labs/beacon#309"), [.waiting(age: 2 * 86_400, isStale: false)])
    }

    func testOtherFiltersAreFlat() {
        XCTAssertEqual(sections(.yourMove).map(\.owner), ["harborworks", "lighthouse-labs"])
        XCTAssertEqual(lines(.yourMove), ["harborworks/atlas-api": ["#479", "#482"],
                                          "lighthouse-labs/beacon": ["#312"]])
        XCTAssertEqual(lines(.blocked), ["harborworks/atlas-api": ["#480"], "harborworks/atlas-web": ["#91"],
                                         "lighthouse-labs/beacon": ["#308"]])
        XCTAssertEqual(sections(.waiting).map(\.owner), ["harborworks", "lighthouse-labs", "northwind-io"])
    }

    func testRelationsToTheDefaultSelection() {
        let selected = board.item("harborworks/atlas-api#468")!
        let relation = { (key: String) in OwnersRelation.of(key, toSelected: selected, board: self.board) }
        XCTAssertEqual(relation("harborworks/atlas-api#482"), .linked)
        XCTAssertEqual(relation("harborworks/atlas-api#480"), .blockedByThis)
        XCTAssertEqual(relation("harborworks/atlas-web#91"), .blockedByThis)
        XCTAssertNil(relation("harborworks/atlas-api#479"))
    }

    func testRelationsAroundTheEpic() {
        let child = board.item("lighthouse-labs/beacon#308")!
        XCTAssertEqual(OwnersRelation.of("lighthouse-labs/beacon#312", toSelected: child, board: board), .blocksThis)
        XCTAssertEqual(OwnersRelation.of("lighthouse-labs/beacon#305", toSelected: child, board: board), .itsEpic)
        let epic = board.item("lighthouse-labs/beacon#305")!
        XCTAssertEqual(OwnersRelation.of("lighthouse-labs/beacon#306", toSelected: epic, board: board), .subIssue)
    }

    func testTileEmphasisFollowsTheSelection() {
        let emphasis = { (key: String) -> [OwnersTileEmphasis] in
            let map = OwnersRelation.tileEmphasis(selected: self.board.item(key), sessions: OwnersMockup.sessions,
                                                  board: self.board)
            return ["s1", "s2", "s3", "s4"].map(map.emphasis(forSession:))
        }
        XCTAssertEqual(emphasis("harborworks/atlas-api#468"), [.dimmed, .related, .related, .dimmed])
        XCTAssertEqual(emphasis("harborworks/atlas-api#482"), [.dimmed, .highlighted, .dimmed, .dimmed])
        XCTAssertEqual(emphasis("lighthouse-labs/beacon#312"), [.highlighted, .dimmed, .dimmed, .dimmed])
        XCTAssertEqual(emphasis("deckhand/dotfiles#4"), [.plain, .plain, .plain, .plain])
    }

    func testExplanationSentences() {
        let text = { (key: String) in
            OwnersExplanation.explain(key, board: self.board)?.text(inRepo: ref(key).repo)
        }
        XCTAssertEqual(text("harborworks/atlas-api#468"),
                       "Nobody waits on anyone and nothing blocks it, so it's ready to pick up. "
                       + "Closing it frees 2 items.")
        XCTAssertEqual(text("harborworks/atlas-api#480"), "Held by #468. #468 is ready, so start there.")
        XCTAssertEqual(text("lighthouse-labs/beacon#308"), "Held by #312. #312 is your move, so start there.")
        XCTAssertEqual(text("lighthouse-labs/beacon#305"),
                       "An epic isn't counted on its own. It's done when its sub-issues are: 2 of 5 so far.")
        XCTAssertEqual(text("harborworks/atlas-web#88"),
                       "harborworks's: you replied last, 4 days ago. Past three days, so it shows as stale.")
        XCTAssertEqual(text("northwind-io/portal#57"),
                       "A draft pull request. Nothing blocks it and nobody waits on it.")
    }

    func testEpicDetailListsItsSubIssuesAndWhatIsLeftOnGitHub() {
        XCTAssertEqual(board.subIssues(of: "lighthouse-labs/beacon#305"),
                       ["lighthouse-labs/beacon#306", "lighthouse-labs/beacon#309", "lighthouse-labs/beacon#308"])
        XCTAssertEqual(board.openSubIssuesOffBoard(of: "lighthouse-labs/beacon#305"), 0)
    }
}
