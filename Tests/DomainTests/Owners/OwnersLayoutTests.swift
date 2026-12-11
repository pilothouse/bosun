import XCTest
@testable import Domain

/// Contract tests for the Owners list layout: owner sections in ball order, repo groups, and under
/// All the folds (sub-issues under their epic, blocked items under their first open blocker) with a
/// ghost row where a fold crosses repos. Other filters are flat.
final class OwnersLayoutTests: XCTestCase {

    private func board(_ items: [OwnerItem], sessions: [OwnersSessionLink] = []) -> OwnersBoard {
        OwnersBoard(items: items, viewer: "deckhand", sessions: sessions, now: OwnersClock.now)
    }

    private func rows(_ items: [OwnerItem], filter: OwnersFilter = .all, owners: [String] = ["acme"])
        -> [String: [OwnersRow]] {
        let sections = OwnersLayout.sections(board(items), filter: filter, ownerOrder: owners)
        var byRepo: [String: [OwnersRow]] = [:]
        for group in sections.flatMap(\.groups) { byRepo[group.repo] = group.rows }
        return byRepo
    }

    private func needsYou(_ key: String) -> OwnersSessionLink {
        OwnersSessionLink(sessionID: "s-\(key)", itemKey: key, needsYou: true)
    }

    // MARK: Folds under All

    func testBlockedItemFoldsUnderItsBlockerInTheSameRepo() {
        let host = ownerItem("acme/api#468")
        let blocked = ownerItem("acme/api#480", blockedBy: [ref("acme/api#468")])
        XCTAssertEqual(rows([blocked, host])["acme/api"],
                       [.item(key: "acme/api#468", depth: 0), .item(key: "acme/api#480", depth: 1)])
    }

    func testFoldAcrossReposLeavesAGhostRowInTheItemsOwnRepo() {
        let host = ownerItem("acme/api#468")
        let blocked = ownerItem("acme/web#91", blockedBy: [ref("acme/api#468")])
        let layout = rows([host, blocked])
        XCTAssertEqual(layout["acme/api"], [.item(key: "acme/api#468", depth: 0), .item(key: "acme/web#91", depth: 1)])
        XCTAssertEqual(layout["acme/web"], [.ghost(key: "acme/web#91", hostKey: "acme/api#468")])
    }

    func testItemDrawnInItsOwnRepoThroughAnotherRepoGetsNoGhost() {
        // G (repo a) blocks H (repo b) blocks X (repo a): the whole chain draws in a, under G.
        let root = ownerItem("acme/a#1")
        let middle = ownerItem("acme/b#2", blockedBy: [ref("acme/a#1")])
        let leaf = ownerItem("acme/a#3", blockedBy: [ref("acme/b#2")])
        let layout = rows([root, middle, leaf])
        XCTAssertEqual(layout["acme/a"], [.item(key: "acme/a#1", depth: 0), .item(key: "acme/b#2", depth: 1),
                                          .item(key: "acme/a#3", depth: 2)])
        XCTAssertEqual(layout["acme/b"], [.ghost(key: "acme/b#2", hostKey: "acme/a#1")])
    }

    func testGhostNamesTheImmediateHostWhenTheFoldRootIsElsewhere() {
        // Y (repo b) sits under H (repo b), which sits under G in repo a: Y draws in a, so b gets a ghost.
        let root = ownerItem("acme/a#1")
        let middle = ownerItem("acme/b#2", blockedBy: [ref("acme/a#1")])
        let leaf = ownerItem("acme/b#4", blockedBy: [ref("acme/b#2")])
        XCTAssertEqual(rows([root, middle, leaf])["acme/b"], [
            .ghost(key: "acme/b#2", hostKey: "acme/a#1"), .ghost(key: "acme/b#4", hostKey: "acme/b#2")
        ])
    }

    func testBlockerOfAnotherOwnerDoesNotHostAFold() {
        let host = ownerItem("other/api#1")
        let blocked = ownerItem("acme/api#2", blockedBy: [ref("other/api#1")])
        XCTAssertEqual(rows([host, blocked], owners: ["acme", "other"])["acme/api"],
                       [.item(key: "acme/api#2", depth: 0)])
    }

    func testOnlyTheFirstOpenBlockerCanHostTheFold() {
        let second = ownerItem("acme/api#2")
        let blocked = ownerItem("acme/api#3", blockedBy: [ref("acme/api#9", isOpen: false), ref("acme/api#1"),
                                                         ref("acme/api#2")])
        XCTAssertEqual(rows([second, blocked])["acme/api"],
                       [.item(key: "acme/api#2", depth: 0), .item(key: "acme/api#3", depth: 0)])
    }

    func testSubIssuesFoldUnderTheirEpicInRankOrder() {
        let epic = ownerItem("acme/api#305", subIssues: OwnerSubIssueSummary(completed: 2, total: 5))
        let blockedChild = ownerItem("acme/api#308", blockedBy: [ref("acme/api#312")], parent: ref("acme/api#305"))
        let readyChild = ownerItem("acme/api#306", parent: ref("acme/api#305"))
        let blocker = ownerItem("acme/api#312")
        XCTAssertEqual(rows([epic, blockedChild, readyChild, blocker])["acme/api"], [
            .item(key: "acme/api#312", depth: 0),
            .item(key: "acme/api#305", depth: 0),
            .item(key: "acme/api#306", depth: 1),
            .item(key: "acme/api#308", depth: 1)
        ])
    }

    func testSubIssueOfAnEpicOffTheBoardStandsOnItsOwnOrFoldsUnderItsBlocker() {
        let blocker = ownerItem("acme/api#1")
        let orphan = ownerItem("acme/api#2", blockedBy: [ref("acme/api#1")], parent: ref("acme/api#99"))
        XCTAssertEqual(rows([blocker, orphan])["acme/api"],
                       [.item(key: "acme/api#1", depth: 0), .item(key: "acme/api#2", depth: 1)])
    }

    func testFoldsNestAsDeepAsTheChainGoes() {
        let root = ownerItem("acme/api#1")
        let middle = ownerItem("acme/api#2", blockedBy: [ref("acme/api#1")])
        let leaf = ownerItem("acme/api#3", blockedBy: [ref("acme/api#2")])
        XCTAssertEqual(rows([leaf, middle, root])["acme/api"], [
            .item(key: "acme/api#1", depth: 0), .item(key: "acme/api#2", depth: 1), .item(key: "acme/api#3", depth: 2)
        ])
    }

    func testBlockerLoopStillShowsEveryItem() {
        let first = ownerItem("acme/api#1", updatedAt: OwnersClock.daysAgo(5), blockedBy: [ref("acme/api#2")])
        let second = ownerItem("acme/api#2", updatedAt: OwnersClock.daysAgo(1), blockedBy: [ref("acme/api#1")])
        XCTAssertEqual(rows([first, second])["acme/api"],
                       [.item(key: "acme/api#1", depth: 0), .item(key: "acme/api#2", depth: 1)])
    }

    func testGroupWithNoMatchingItemIsLeftOut() {
        let blocked = ownerItem("acme/api#1", blockedBy: [ref("acme/api#2")])
        let items = [blocked, ownerItem("acme/api#2"), ownerItem("acme/web#3")]
        let groups = OwnersLayout.sections(board(items), filter: .blocked, ownerOrder: ["acme"]).first?.groups
        XCTAssertEqual(groups?.map(\.repo), ["acme/api"])
    }

    // MARK: Other filters

    func testOtherFiltersShowAFlatRankedListWithoutGhosts() {
        let host = ownerItem("acme/api#468")
        let blockedHere = ownerItem("acme/api#480", updatedAt: OwnersClock.daysAgo(3), blockedBy: [ref("acme/api#468")])
        let blockedThere = ownerItem("acme/web#91", blockedBy: [ref("acme/api#468")])
        let layout = rows([host, blockedHere, blockedThere], filter: .blocked)
        XCTAssertEqual(layout["acme/api"], [.item(key: "acme/api#480", depth: 0)])
        XCTAssertEqual(layout["acme/web"], [.item(key: "acme/web#91", depth: 0)])
    }

    func testOwnersWithNothingMatchingAreHiddenUnderOtherFilters() {
        let sections = OwnersLayout.sections(board([ownerItem("acme/api#1"), ownerItem("other/web#2")]),
                                             filter: .ready, ownerOrder: ["acme", "other", "quiet"])
        XCTAssertEqual(sections.map(\.owner), ["acme", "other"])
    }

    // MARK: Owners and groups

    func testAllShowsEveryFollowedOwnerEvenWithNothingOpen() {
        let sections = OwnersLayout.sections(board([ownerItem("acme/api#1")]), filter: .all,
                                             ownerOrder: ["quiet", "acme"])
        XCTAssertEqual(sections.map(\.owner), ["quiet", "acme"])
        XCTAssertEqual(sections.first?.groups, [])
        XCTAssertEqual(sections.first?.counts.summary, "nothing open")
    }

    func testOwnersSortByBallThenYourMoveCountThenFollowedOrder() {
        let items = [
            ownerItem("idle/a#1"),
            ownerItem("waits/a#1", author: "mara-o", recentComments: [OwnerComment(login: "deckhand", isBot: false,
                                                                createdAt: OwnersClock.daysAgo(1))]),
            ownerItem("one/a#1"), ownerItem("two/a#1"), ownerItem("two/a#2"),
            ownerItem("zed/a#1"), ownerItem("late/a#1")
        ]
        let sessions = ["one/a#1", "two/a#1", "two/a#2"].map(needsYou)
        let sections = OwnersLayout.sections(board(items, sessions: sessions), filter: .all,
                                             ownerOrder: ["idle", "waits", "one", "two"])
        XCTAssertEqual(sections.map(\.owner), ["two", "one", "waits", "idle", "late", "zed"])
        XCTAssertEqual(sections.map(\.ball), [.you, .you, .them, .nobody, .nobody, .nobody])
    }

    func testFollowedOwnerOrderMatchesIgnoringCaseAndKeepsTheFollowedSpelling() {
        let sections = OwnersLayout.sections(board([ownerItem("acme/api#1"), ownerItem("beta/web#1")]),
                                             filter: .all, ownerOrder: ["Beta", "ACME"])
        XCTAssertEqual(sections.map(\.owner), ["Beta", "ACME"])
    }

    func testGroupsSortByRepoNameAndCountOpenItemsWithoutEpics() {
        let items = [
            ownerItem("acme/web#1"),
            ownerItem("acme/api#305", subIssues: OwnerSubIssueSummary(completed: 0, total: 2)),
            ownerItem("acme/api#306", parent: ref("acme/api#305")),
            ownerItem("acme/api#307", parent: ref("acme/api#305"))
        ]
        let groups = OwnersLayout.sections(board(items), filter: .all, ownerOrder: ["acme"]).first?.groups
        XCTAssertEqual(groups?.map(\.repo), ["acme/api", "acme/web"])
        XCTAssertEqual(groups?.map(\.openCount), [2, 1])
    }

    // MARK: Board lookups

    func testEpicListsItsSubIssuesOnTheBoardAndCountsTheRest() {
        let epic = ownerItem("acme/api#305", subIssues: OwnerSubIssueSummary(completed: 2, total: 5))
        let items = [epic, ownerItem("acme/api#308", blockedBy: [ref("acme/api#1")], parent: ref("acme/api#305")),
                     ownerItem("acme/api#306", parent: ref("acme/api#305"))]
        let board = board(items)
        XCTAssertEqual(board.subIssues(of: "acme/api#305"), ["acme/api#306", "acme/api#308"])
        XCTAssertEqual(board.openSubIssuesOffBoard(of: "acme/api#305"), 1)
    }

    func testBoardKeepsTheFirstCopyOfARepeatedKey() {
        let board = board([ownerItem("acme/api#1", title: "first"), ownerItem("acme/api#1", title: "second")])
        XCTAssertEqual(board.items.map(\.title), ["first"])
        XCTAssertEqual(board.item("acme/api#1")?.title, "first")
    }
}
