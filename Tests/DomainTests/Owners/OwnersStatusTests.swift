import XCTest
@testable import Domain

/// Contract tests for an item's state, pills and rank: epic > blocked (any open blocker) > waiting
/// (ball on them) > ready; "your move" is ready with the ball on the viewer.
final class OwnersStatusTests: XCTestCase {

    private func status(_ item: OwnerItem, sessions: [OwnersSessionLink] = []) -> OwnersItemStatus {
        OwnersStatus.status(of: item, viewer: "deckhand", sessions: sessions, now: OwnersClock.now)
    }

    private func pills(_ item: OwnerItem, inRepo repo: String = "acme/api") -> [String] {
        OwnersStatus.pills(for: item, status: status(item)).map { $0.label(inRepo: repo) }
    }

    private let waitingIssue = ownerItem("acme/api#88", author: "mara-o", recentComments: [
        OwnerComment(login: "deckhand", isBot: false, createdAt: OwnersClock.daysAgo(4))
    ])
    private let redPullRequest = ownerItem("acme/api#482", kind: .pullRequest, checks: .failing)
    private let epic = ownerItem("acme/api#305", subIssues: OwnerSubIssueSummary(completed: 2, total: 5))

    // MARK: State

    func testEpicIsAnEpicEvenWhenBlocked() {
        let blockedEpic = ownerItem("acme/api#305", blockedBy: [ref("acme/api#1")],
                                    subIssues: OwnerSubIssueSummary(completed: 0, total: 1))
        XCTAssertEqual(status(blockedEpic).state, .epic)
    }

    func testAnyOpenBlockerBlocksEvenWhenItIsYourMove() {
        let item = ownerItem("acme/api#480", checks: .failing,
                             blockedBy: [ref("acme/api#1", isOpen: false), ref("acme/api#468")])
        let result = status(item)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.openBlockers.map(\.key), ["acme/api#468"])
        XCTAssertFalse(result.isYourMove)
    }

    func testClosedBlockersDoNotBlock() {
        XCTAssertEqual(status(ownerItem("acme/api#480", blockedBy: [ref("acme/api#1", isOpen: false)])).state, .ready)
    }

    func testBallOnThemIsWaiting() {
        XCTAssertEqual(status(waitingIssue).state, .waiting)
    }

    func testBallOnYouIsReadyAndYourMove() {
        let result = status(redPullRequest)
        XCTAssertEqual(result.state, .ready)
        XCTAssertTrue(result.isYourMove)
    }

    func testNobodysBallIsReadyButNotYourMove() {
        let result = status(ownerItem("acme/api#455"))
        XCTAssertEqual(result.state, .ready)
        XCTAssertFalse(result.isYourMove)
    }

    func testFreesCountsOpenItemsItBlocks() {
        let item = ownerItem("acme/api#468", blocking: [ref("acme/api#480"), ref("acme/web#91"),
                                                        ref("acme/api#2", isOpen: false)])
        XCTAssertEqual(status(item).frees, 2)
    }

    func testAgeIsSinceTheBallMovedElseSinceTheLastUpdate() {
        XCTAssertEqual(status(waitingIssue).age, 4 * 86_400, accuracy: 1)
        XCTAssertEqual(status(ownerItem("acme/api#1", updatedAt: OwnersClock.hoursAgo(5))).age, 5 * 3_600, accuracy: 1)
    }

    // MARK: Blockers GitHub counts but didn't list

    func testOpenBlockersPastTheLoadedListStillBlock() {
        let item = ownerItem("acme/api#480", blockedBy: [ref("acme/api#1", isOpen: false)], openBlockedByCount: 2)
        let result = status(item)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.openBlockerCount, 2)
        XCTAssertEqual(pills(item), ["blocked by 2 issues"])
    }

    func testPillNamesTheLoadedBlockersAndCountsTheRest() {
        let item = ownerItem("acme/api#480", blockedBy: [ref("acme/api#1")], openBlockedByCount: 3)
        XCTAssertEqual(OwnersStatus.pills(for: item, status: status(item)), [.blockedBy(["acme/api#1"], more: 2)])
        XCTAssertEqual(pills(item), ["blocked by #1 and 2 more"])
    }

    func testFreesUsesGitHubsOpenCountWhenTheListIsCutShort() {
        let item = ownerItem("acme/api#468", blocking: [ref("acme/api#480")], openBlockingCount: 25)
        XCTAssertEqual(status(item).frees, 25)
    }

    func testAnOlderCountNeverHidesListedBlockers() {
        let item = ownerItem("acme/api#480", blockedBy: [ref("acme/api#1"), ref("acme/api#2")],
                             blocking: [ref("acme/api#9")], openBlockedByCount: 0, openBlockingCount: 0)
        XCTAssertEqual(status(item).openBlockerCount, 2)
        XCTAssertEqual(status(item).frees, 1)
        XCTAssertEqual(pills(item), ["blocked by #1, #2", "frees 1"])
    }

    // MARK: Pills

    func testBlockedPillListsOpenBlockersRelativeToTheGroup() {
        let item = ownerItem("acme/web#91", blockedBy: [ref("acme/api#468"), ref("acme/web#90")])
        XCTAssertEqual(pills(item, inRepo: "acme/api"), ["blocked by #468, web#90"])
        XCTAssertEqual(pills(item, inRepo: "acme/web"), ["blocked by api#468, #90"])
    }

    func testYourMovePill() {
        XCTAssertEqual(pills(redPullRequest), ["your move"])
    }

    func testWaitingPillShowsAgeAndGoesStaleAtThreeDays() {
        XCTAssertEqual(OwnersStatus.pills(for: waitingIssue, status: status(waitingIssue)),
                       [.waiting(age: 4 * 86_400, isStale: true)])
        XCTAssertEqual(pills(waitingIssue), ["waiting 4d"])
        let fresh = ownerItem("acme/api#9", author: "mara-o", recentComments: [
            OwnerComment(login: "deckhand", isBot: false, createdAt: OwnersClock.daysAgo(2))
        ])
        XCTAssertEqual(OwnersStatus.pills(for: fresh, status: status(fresh)),
                       [.waiting(age: 2 * 86_400, isStale: false)])
    }

    func testEpicPillShowsSubIssueProgress() {
        XCTAssertEqual(pills(epic), ["2/5 done"])
    }

    func testDraftPillWhenNothingElseApplies() {
        XCTAssertEqual(pills(ownerItem("acme/portal#57", kind: .pullRequest, isDraft: true)), ["draft"])
    }

    func testReadyPillOtherwise() {
        XCTAssertEqual(pills(ownerItem("acme/api#455")), ["ready"])
    }

    func testFreesPillFollowsTheStatePill() {
        let item = ownerItem("acme/api#312", blocking: [ref("acme/api#308")])
        let needsYou = OwnersSessionLink(sessionID: "s1", itemKey: "acme/api#312", needsYou: true)
        let labels = OwnersStatus.pills(for: item, status: status(item, sessions: [needsYou]))
            .map { $0.label(inRepo: "acme/api") }
        XCTAssertEqual(labels, ["your move", "frees 1"])
    }

    // MARK: Rank

    func testRankOrdersYourMoveReadyEpicWaitingBlocked() {
        let blocked = ownerItem("acme/api#480", blockedBy: [ref("acme/api#468")])
        let ready = ownerItem("acme/api#455")
        let order = [blocked, waitingIssue, epic, ready, redPullRequest]
            .map { status($0) }.sorted(by: OwnersStatus.ranksBefore).map(\.key)
        XCTAssertEqual(order, ["acme/api#482", "acme/api#455", "acme/api#305", "acme/api#88", "acme/api#480"])
    }

    func testTiesGoToWhatFreesMoreThenToTheOlderThenByKey() {
        let freesTwo = ownerItem("acme/api#468", updatedAt: OwnersClock.hoursAgo(1),
                                 blocking: [ref("acme/api#1"), ref("acme/api#2")])
        let older = ownerItem("acme/api#455", updatedAt: OwnersClock.daysAgo(9))
        let newer = ownerItem("acme/api#456", updatedAt: OwnersClock.daysAgo(2))
        let twinA = ownerItem("acme/api#10", updatedAt: OwnersClock.daysAgo(2))
        let order = [newer, twinA, older, freesTwo]
            .map { status($0) }.sorted(by: OwnersStatus.ranksBefore).map(\.key)
        XCTAssertEqual(order, ["acme/api#468", "acme/api#455", "acme/api#10", "acme/api#456"])
    }
}
