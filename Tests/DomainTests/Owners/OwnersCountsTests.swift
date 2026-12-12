import XCTest
@testable import Domain

/// Contract tests for the filter chips and counts: Ready includes your move, epics only show under
/// All and never count, and an owner's ball is you > them > nobody.
final class OwnersCountsTests: XCTestCase {

    private func status(_ item: OwnerItem, needsYou: Bool = false) -> OwnersItemStatus {
        let sessions = needsYou ? [OwnersSessionLink(sessionID: "s", itemKey: item.key, needsYou: true)] : []
        return OwnersStatus.status(of: item, viewer: "deckhand", sessions: sessions, now: OwnersClock.now)
    }

    private lazy var yourMove = status(ownerItem("a/b#1"), needsYou: true)
    private lazy var ready = status(ownerItem("a/b#2"))
    private lazy var blocked = status(ownerItem("a/b#3", blockedBy: [ref("a/b#2")]))
    private lazy var waiting = status(ownerItem("a/b#4", author: "mara-o", recentComments: [
        OwnerComment(login: "deckhand", isBot: false, createdAt: OwnersClock.daysAgo(1))
    ]))
    private lazy var epic = status(ownerItem("a/b#5", subIssues: OwnerSubIssueSummary(completed: 1, total: 2)))

    // MARK: Filters

    func testReadyIncludesYourMove() {
        XCTAssertTrue(OwnersFilter.ready.matches(yourMove))
        XCTAssertTrue(OwnersFilter.ready.matches(ready))
        XCTAssertFalse(OwnersFilter.yourMove.matches(ready))
    }

    func testBlockedAndWaitingMatchTheirState() {
        XCTAssertTrue(OwnersFilter.blocked.matches(blocked))
        XCTAssertFalse(OwnersFilter.blocked.matches(waiting))
        XCTAssertTrue(OwnersFilter.waiting.matches(waiting))
    }

    func testEpicsOnlyShowUnderAll() {
        XCTAssertTrue(OwnersFilter.all.matches(epic))
        for filter in OwnersFilter.allCases where filter != .all {
            XCTAssertFalse(filter.matches(epic), filter.rawValue)
        }
    }

    func testChipLabelsInOrder() {
        XCTAssertEqual(OwnersFilter.allCases.map(\.label), ["All", "Your move", "Ready", "Blocked", "Waiting"])
    }

    // MARK: Counts

    func testCountsLeaveEpicsOut() {
        let counts = OwnersCounts([yourMove, ready, blocked, waiting, epic])
        XCTAssertEqual(OwnersFilter.allCases.map { counts.count(for: $0) }, [4, 1, 2, 1, 1])
    }

    func testSummaryShowsNonZeroPartsInOrder() {
        XCTAssertEqual(OwnersCounts([ready, yourMove, waiting]).summary, "2 ready · 1 waiting")
        XCTAssertEqual(OwnersCounts([blocked]).summaryParts, [OwnersCountPart(count: 1, word: "blocked")])
    }

    func testSummaryOfNothingIsNothingOpen() {
        XCTAssertEqual(OwnersCounts([epic]).summary, "nothing open")
        XCTAssertEqual(OwnersCounts([]).summaryParts, [])
    }

    // MARK: Owner ball

    func testOwnerBallIsYouWhenAnyItemIsYourMove() {
        XCTAssertEqual(OwnersCounts([waiting, yourMove]).ball, .you)
    }

    func testOwnerBallIsThemWhenSomethingWaits() {
        XCTAssertEqual(OwnersCounts([waiting, ready, blocked]).ball, .them)
    }

    func testOwnerBallIsNobodyOtherwise() {
        XCTAssertEqual(OwnersCounts([ready, blocked, epic]).ball, .nobody)
    }
}
