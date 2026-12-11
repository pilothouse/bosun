import XCTest
@testable import Domain

/// What the selected item's detail lists: an epic's sub-issues (and no blocker sections), any other
/// item's open blockers and the open items it blocks; its epic; its linked items. Related items carry
/// the badge, whether they're on the board, and the state their row shows.
final class OwnersDetailTests: XCTestCase {

    private func board(_ items: [OwnerItem]) -> OwnersBoard {
        OwnersBoard(items: items, viewer: "deckhand", sessions: [], now: OwnersClock.now)
    }

    // MARK: Epics

    func testAnEpicListsItsSubIssuesAndNoBlockerSections() {
        let epic = ownerItem("lighthouse-labs/beacon#305", subIssues: OwnerSubIssueSummary(completed: 1, total: 4))
        let ready = ownerItem("lighthouse-labs/beacon#306", parent: ref("lighthouse-labs/beacon#305"))
        let blocked = ownerItem("lighthouse-labs/beacon#307", blockedBy: [ref("lighthouse-labs/beacon#306")],
                                parent: ref("lighthouse-labs/beacon#305"))
        let detail = OwnersDetail.of("lighthouse-labs/beacon#305", board: board([epic, blocked, ready]))
        XCTAssertNil(detail?.blockedBy)
        XCTAssertNil(detail?.blocks)
        XCTAssertEqual(detail?.subIssues?.done, 1)
        XCTAssertEqual(detail?.subIssues?.total, 4)
        XCTAssertEqual(detail?.subIssues?.onBoard.map(\.key),
                       ["lighthouse-labs/beacon#306", "lighthouse-labs/beacon#307"], "board order: ready first")
        XCTAssertEqual(detail?.subIssues?.moreOnGitHub, 1, "3 open, 2 on the board")
    }

    // MARK: Blockers

    func testAnIssueListsItsOpenBlockersAndTheOpenItemsItBlocks() {
        let item = ownerItem("harborworks/atlas-api#468",
                             blockedBy: [ref("harborworks/atlas-api#480"),
                                         ref("harborworks/atlas-api#401", isOpen: false)],
                             blocking: [ref("harborworks/atlas-web#91"),
                                        ref("harborworks/atlas-web#90", isOpen: false)])
        let detail = OwnersDetail.of("harborworks/atlas-api#468", board: board([item]))
        XCTAssertEqual(detail?.blockedBy?.map(\.key), ["harborworks/atlas-api#480"])
        XCTAssertEqual(detail?.blocks?.map(\.key), ["harborworks/atlas-web#91"])
        XCTAssertNil(detail?.subIssues)
    }

    func testCountsFollowGitHubsOpenCountsWhenTheListsWereCutShort() {
        let item = ownerItem("harborworks/atlas-api#468", blockedBy: [ref("harborworks/atlas-api#480")],
                             blocking: [ref("harborworks/atlas-web#91")],
                             openBlockedByCount: 3, openBlockingCount: 2)
        let detail = OwnersDetail.of("harborworks/atlas-api#468", board: board([item]))
        XCTAssertEqual(detail?.blockerCount, 3)
        XCTAssertEqual(detail?.unlistedBlockers, 2)
        XCTAssertEqual(detail?.blocksCount, 2)
        XCTAssertEqual(detail?.unlistedBlocked, 1)
    }

    func testCountsMatchTheRowsWhenNothingIsMissing() {
        let item = ownerItem("harborworks/atlas-api#468", blockedBy: [ref("harborworks/atlas-api#480")])
        let detail = OwnersDetail.of("harborworks/atlas-api#468", board: board([item]))
        XCTAssertEqual(detail?.blockerCount, 1)
        XCTAssertEqual(detail?.unlistedBlockers, 0)
        XCTAssertEqual(detail?.blocksCount, 0)
        XCTAssertEqual(detail?.unlistedBlocked, 0)
    }

    func testARelatedItemOnTheBoardShowsItsCardsStatePill() {
        let blocker = ownerItem("harborworks/atlas-api#480", blocking: [ref("harborworks/atlas-api#468")])
        let item = ownerItem("harborworks/atlas-api#468", blockedBy: [ref("harborworks/atlas-api#480")])
        let row = OwnersDetail.of("harborworks/atlas-api#468", board: board([item, blocker]))?.blockedBy?.first
        XCTAssertEqual(row?.isOnBoard, true)
        XCTAssertEqual(row?.state, .onBoard(.ready))
        XCTAssertEqual(row?.badge, .issue)
    }

    func testARelatedItemOffTheBoardIsAnIssueAndOpenElsewhere() {
        let item = ownerItem("harborworks/atlas-api#468", blockedBy: [ref("harborworks/atlas-api#480", title: "OOM")])
        let row = OwnersDetail.of("harborworks/atlas-api#468", board: board([item]))?.blockedBy?.first
        XCTAssertEqual(row, OwnersRelatedItem(key: "harborworks/atlas-api#480", title: "OOM", badge: .issue,
                                              isOnBoard: false, state: .openElsewhere))
    }

    // MARK: Epic and links

    func testItsEpicAndAClosedLinkShow() {
        let item = ownerItem("lighthouse-labs/beacon#306", parent: ref("lighthouse-labs/beacon#305"),
                             closes: [ref("lighthouse-labs/beacon#310", isOpen: false)])
        let detail = OwnersDetail.of("lighthouse-labs/beacon#306", board: board([item]))
        XCTAssertEqual(detail?.partOf?.key, "lighthouse-labs/beacon#305")
        XCTAssertEqual(detail?.linked.first?.state, .closed)
        XCTAssertEqual(detail?.linked.first?.badge, .pullRequest, "an issue is closed by pull requests")
    }

    func testAPullRequestsLinksAreIssues() {
        let pr = ownerItem("harborworks/atlas-api#482", kind: .pullRequest, closes: [ref("harborworks/atlas-api#468")])
        XCTAssertEqual(OwnersDetail.of("harborworks/atlas-api#482", board: board([pr]))?.linked.first?.badge, .issue)
    }

    func testAnItemOffTheBoardHasNoDetail() {
        XCTAssertNil(OwnersDetail.of("harborworks/atlas-api#1", board: board([])))
    }

    // MARK: Card reading

    func testBadges() {
        XCTAssertEqual(ownerItem("a/b#1", kind: .pullRequest).badge, .pullRequest)
        XCTAssertEqual(ownerItem("a/b#2").badge, .issue)
        XCTAssertEqual(ownerItem("a/b#3", subIssues: OwnerSubIssueSummary(completed: 0, total: 2)).badge, .epic)
    }

    func testABlockedItemReadsBlocked() {
        let blocked = ownerItem("a/b#1", blockedBy: [ref("a/b#2")])
        let ready = ownerItem("a/b#2")
        let board = board([blocked, ready])
        XCTAssertEqual(board.status("a/b#1")?.isBlocked, true)
        XCTAssertEqual(board.status("a/b#2")?.isBlocked, false)
    }
}
