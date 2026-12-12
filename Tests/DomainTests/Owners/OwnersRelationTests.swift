import XCTest
@testable import Domain

/// Contract tests for how another item relates to the selected one (first hit wins), read from both
/// items' refs so it works when the other item isn't on the board, and for the tile emphasis that
/// follows from it.
final class OwnersRelationTests: XCTestCase {

    private func board(_ items: [OwnerItem]) -> OwnersBoard {
        OwnersBoard(items: items, viewer: "deckhand", sessions: [], now: OwnersClock.now)
    }

    private func relation(of other: String, to selected: OwnerItem,
                          onBoard items: [OwnerItem] = []) -> OwnersRelation? {
        OwnersRelation.of(other, toSelected: selected, board: board([selected] + items))
    }

    // MARK: Relation

    func testItemBlockedByTheSelectedOneIsBlockedByThis() {
        let selected = ownerItem("acme/api#468")
        let blocked = ownerItem("acme/api#480", blockedBy: [ref("acme/api#468")])
        XCTAssertEqual(relation(of: "acme/api#480", to: selected, onBoard: [blocked]), .blockedByThis)
    }

    func testBlockedByThisAlsoReadsFromTheSelectedItemsBlockingList() {
        let selected = ownerItem("acme/api#468", blocking: [ref("other/web#9")])
        XCTAssertEqual(relation(of: "other/web#9", to: selected), .blockedByThis)
    }

    func testTheSelectedItemsBlockerBlocksThisEvenOffTheBoard() {
        let selected = ownerItem("acme/api#480", blockedBy: [ref("acme/api#468", isOpen: false)])
        XCTAssertEqual(relation(of: "acme/api#468", to: selected), .blocksThis)
    }

    func testBlocksThisAlsoReadsFromTheOtherItemsBlockingList() {
        let blocker = ownerItem("acme/api#468", blocking: [ref("acme/api#480")])
        XCTAssertEqual(relation(of: "acme/api#468", to: ownerItem("acme/api#480"), onBoard: [blocker]), .blocksThis)
    }

    func testChildOfTheSelectedEpicIsASubIssue() {
        let epic = ownerItem("acme/api#305", subIssues: OwnerSubIssueSummary(completed: 0, total: 1))
        let child = ownerItem("acme/api#306", parent: ref("acme/api#305"))
        XCTAssertEqual(relation(of: "acme/api#306", to: epic, onBoard: [child]), .subIssue)
    }

    func testParentOfTheSelectedItemIsItsEpicEvenOffTheBoard() {
        let child = ownerItem("acme/api#306", parent: ref("acme/api#305"))
        XCTAssertEqual(relation(of: "acme/api#305", to: child), .itsEpic)
    }

    func testPullRequestClosingTheSelectedIssueIsLinkedEitherWay() {
        let issue = ownerItem("acme/api#468", closes: [ref("acme/api#482")])
        XCTAssertEqual(relation(of: "acme/api#482", to: issue), .linked)
        let pull = ownerItem("acme/api#482", kind: .pullRequest, closes: [ref("acme/api#468")])
        XCTAssertEqual(relation(of: "acme/api#482", to: ownerItem("acme/api#468"), onBoard: [pull]), .linked)
    }

    func testBlockingWinsOverLinked() {
        let selected = ownerItem("acme/api#1", blocking: [ref("acme/api#2")], closes: [ref("acme/api#2")])
        XCTAssertEqual(relation(of: "acme/api#2", to: selected), .blockedByThis)
    }

    func testUnrelatedOrSelfIsNoRelation() {
        let selected = ownerItem("acme/api#1", blocking: [ref("acme/api#2")])
        XCTAssertNil(relation(of: "acme/api#3", to: selected, onBoard: [ownerItem("acme/api#3")]))
        XCTAssertNil(relation(of: "acme/api#1", to: selected))
    }

    func testLabelsReadAsTheSidebarWritesThem() {
        XCTAssertEqual([OwnersRelation.blockedByThis, .blocksThis, .subIssue, .itsEpic, .linked].map(\.label),
                       ["blocked by this", "blocks this", "sub-issue", "its epic", "linked"])
    }

    // MARK: Tile emphasis

    private let sessions = [
        OwnersSessionLink(sessionID: "own", itemKey: "acme/api#482", needsYou: false),
        OwnersSessionLink(sessionID: "related", itemKey: "acme/api#468", needsYou: false),
        OwnersSessionLink(sessionID: "other", itemKey: "acme/api#479", needsYou: false)
    ]

    func testSelectedItemsSessionsHighlightRelatedOnesShowAndTheRestDim() {
        let selected = ownerItem("acme/api#482", kind: .pullRequest, closes: [ref("acme/api#468")])
        let map = OwnersRelation.tileEmphasis(selected: selected, sessions: sessions, board: board([selected]))
        XCTAssertEqual(map.emphasis(forSession: "own"), .highlighted)
        XCTAssertEqual(map.emphasis(forSession: "related"), .related)
        XCTAssertEqual(map.emphasis(forSession: "other"), .dimmed)
        XCTAssertEqual(map.emphasis(forSession: "unlinked-shell"), .dimmed)
    }

    func testNoEmphasisWhenTheSelectedItemHasNoOwnOrRelatedSession() {
        let selected = ownerItem("deckhand/dotfiles#4")
        let map = OwnersRelation.tileEmphasis(selected: selected, sessions: sessions, board: board([selected]))
        XCTAssertEqual(map.emphasis(forSession: "own"), .plain)
        XCTAssertEqual(map.emphasis(forSession: "unlinked-shell"), .plain)
    }

    func testNoEmphasisWithoutASelection() {
        let map = OwnersRelation.tileEmphasis(selected: nil, sessions: sessions, board: board([]))
        XCTAssertEqual(map.emphasis(forSession: "own"), .plain)
    }
}
