import XCTest
@testable import Domain

/// Contract tests for whose move an Owners item is. First hit wins: a session asking for input, a
/// review requested from the viewer, the viewer's own PR state, then the last human comment.
final class OwnersBallTests: XCTestCase {
    private let viewer = "deckhand"

    private func read(_ item: OwnerItem, sessions: [OwnersSessionLink] = []) -> OwnersBallReading {
        OwnersBall.read(item, viewer: viewer, sessions: sessions, now: OwnersClock.now)
    }

    private func comment(_ login: String, daysAgo: Double, isBot: Bool = false) -> OwnerComment {
        OwnerComment(login: login, isBot: isBot, createdAt: OwnersClock.daysAgo(daysAgo))
    }

    // MARK: Sessions

    func testLinkedSessionAskingForInputMakesItYourMove() {
        let item = ownerItem("acme/api#1", kind: .pullRequest, reviewDecision: .reviewRequired)
        let session = OwnersSessionLink(sessionID: "s1", itemKey: "acme/api#1", needsYou: true)
        XCTAssertEqual(read(item, sessions: [session]).reason, .sessionNeedsInput)
        XCTAssertEqual(read(item, sessions: [session]).ball, .you)
    }

    func testQuietSessionOrOtherItemsSessionDoesNotCount() {
        let item = ownerItem("acme/api#1")
        let quiet = OwnersSessionLink(sessionID: "s1", itemKey: "acme/api#1", needsYou: false)
        let elsewhere = OwnersSessionLink(sessionID: "s2", itemKey: "acme/api#2", needsYou: true)
        XCTAssertEqual(read(item, sessions: [quiet, elsewhere]).ball, .nobody)
    }

    // MARK: Review requested from the viewer

    func testReviewRequestSearchHitMakesSomeoneElsesPullRequestYourMove() {
        let pull = ownerItem("acme/api#479", kind: .pullRequest, author: "mara-o", matches: [.reviewRequests])
        XCTAssertEqual(read(pull).reason, .reviewRequested(author: "mara-o"))
        XCTAssertEqual(read(pull).ball, .you)
    }

    func testViewerListedAsReviewerIgnoringCaseIsAReviewRequest() {
        let pull = ownerItem("acme/api#479", kind: .pullRequest, author: "mara-o", requestedReviewers: ["DeckHand"])
        XCTAssertEqual(read(pull).reason, .reviewRequested(author: "mara-o"))
    }

    func testAnIssueIsNeverAReviewRequest() {
        let issue = ownerItem("acme/api#5", author: "mara-o", requestedReviewers: ["deckhand"])
        XCTAssertEqual(read(issue).ball, .nobody)
    }

    // MARK: The viewer's own pull request

    func testRedCIOnYourPullRequestIsYourMoveBeforeAnythingElse() {
        let pull = ownerItem("acme/api#482", kind: .pullRequest, isDraft: true, requestedReviewers: ["dana-k"],
                             reviewDecision: .reviewRequired, checks: .failing)
        XCTAssertEqual(read(pull).reason, .checksFailing)
    }

    func testChangesRequestedOnYourPullRequestIsYourMove() {
        let pull = ownerItem("acme/api#2", kind: .pullRequest, reviewDecision: .changesRequested, checks: .passing)
        XCTAssertEqual(read(pull).reason, .changesRequested)
    }

    func testApprovedPullRequestIsYourMoveToMerge() {
        let pull = ownerItem("acme/api#2", kind: .pullRequest, reviewDecision: .approved, checks: .pending)
        XCTAssertEqual(read(pull).reason, .approved)
    }

    func testDraftPullRequestIsNobodysMoveEvenWithReviewersPending() {
        let pull = ownerItem("acme/api#2", kind: .pullRequest, isDraft: true, requestedReviewers: ["dana-k"],
                             recentComments: [comment("mara-o", daysAgo: 1)])
        let reading = read(pull)
        XCTAssertEqual(reading.ball, .nobody)
        XCTAssertNil(reading.reason)
    }

    func testRequiredReviewWaitsOnThemSinceTheLastCommit() {
        let pull = ownerItem("acme/portal#54", kind: .pullRequest, reviewDecision: .reviewRequired,
                             lastCommitAt: OwnersClock.daysAgo(2))
        let reading = read(pull)
        XCTAssertEqual(reading.reason, .awaitingReview(reviewers: []))
        XCTAssertEqual(reading.ball, .them)
        XCTAssertEqual(reading.since, OwnersClock.daysAgo(2))
    }

    func testPendingReviewersWaitOnThemSinceCreationWithoutACommitDate() {
        let pull = ownerItem("acme/portal#54", kind: .pullRequest, requestedReviewers: ["dana-k"])
        let reading = read(pull)
        XCTAssertEqual(reading.reason, .awaitingReview(reviewers: ["dana-k"]))
        XCTAssertEqual(reading.since, pull.createdAt)
    }

    func testYourPullRequestIsYoursByAuthorIgnoringCase() {
        let pull = ownerItem("acme/api#2", kind: .pullRequest, author: "DECKHAND", checks: .failing)
        XCTAssertEqual(read(pull).reason, .checksFailing)
    }

    func testSomeoneElsesRedPullRequestIsNotYourMove() {
        let pull = ownerItem("acme/api#2", kind: .pullRequest, author: "mara-o", checks: .failing)
        XCTAssertEqual(read(pull).ball, .nobody)
    }

    // MARK: Last human comment

    func testSomeoneElseCommentingLastOwesThemAReply() {
        let issue = ownerItem("acme/api#5", recentComments: [comment("deckhand", daysAgo: 3),
                                                             comment("mara-o", daysAgo: 1)])
        let reading = read(issue)
        XCTAssertEqual(reading.reason, .replyOwed(commenter: "mara-o"))
        XCTAssertEqual(reading.ball, .you)
        XCTAssertEqual(reading.since, OwnersClock.daysAgo(1))
    }

    func testYouCommentingLastWaitsOnThem() {
        let issue = ownerItem("acme/web#88", recentComments: [comment("deckhand", daysAgo: 4),
                                                              comment("mara-o", daysAgo: 6)])
        let reading = read(issue)
        XCTAssertEqual(reading.reason, .youRepliedLast)
        XCTAssertEqual(reading.ball, .them)
        XCTAssertEqual(reading.since, OwnersClock.daysAgo(4))
    }

    func testBotCommentsAreSkipped() {
        let issue = ownerItem("acme/web#88", author: "mara-o",
                              recentComments: [comment("deckhand", daysAgo: 4),
                                               comment("ci[bot]", daysAgo: 1, isBot: true)])
        XCTAssertEqual(read(issue).reason, .youRepliedLast)
    }

    // MARK: Notes to self

    func testYourOwnIssueWithOnlyYourCommentsIsNobodysMove() {
        let notes = ownerItem("deckhand/dotfiles#3", recentComments: [comment("deckhand", daysAgo: 5),
                                                                      comment("deckhand", daysAgo: 1)])
        XCTAssertEqual(read(notes), OwnersBallReading(reason: nil, since: nil))
    }

    func testBotsDoNotCountAsSomeoneTakingPart() {
        let notes = ownerItem("deckhand/dotfiles#3", recentComments: [comment("ci[bot]", daysAgo: 2, isBot: true),
                                                                      comment("deckhand", daysAgo: 1)])
        XCTAssertEqual(read(notes).ball, .nobody)
        let botIssue = ownerItem("acme/api#9", author: "renovate[bot]", authorIsBot: true,
                                 recentComments: [comment("deckhand", daysAgo: 1)])
        XCTAssertEqual(read(botIssue).ball, .nobody)
    }

    func testYourOwnIssueWaitsOnThemOnceSomeoneElseCommented() {
        let issue = ownerItem("deckhand/dotfiles#3", recentComments: [comment("mara-o", daysAgo: 6),
                                                                      comment("deckhand", daysAgo: 1)])
        XCTAssertEqual(read(issue).reason, .youRepliedLast)
    }

    func testSomeoneElsesIssueWaitsOnThemWhenYouAreTheOnlyCommenter() {
        let issue = ownerItem("acme/web#88", author: "mara-o", recentComments: [comment("deckhand", daysAgo: 4)])
        XCTAssertEqual(read(issue).reason, .youRepliedLast)
    }

    func testDeletedAuthorCountsAsSomeoneElse() {
        let issue = ownerItem("acme/web#88", author: nil, recentComments: [comment("deckhand", daysAgo: 4)])
        XCTAssertEqual(read(issue).reason, .youRepliedLast)
    }

    func testLastCommentOlderThanThirtyDaysMeansNobody() {
        let issue = ownerItem("acme/web#88", recentComments: [comment("mara-o", daysAgo: 31)])
        XCTAssertEqual(read(issue).ball, .nobody)
    }

    func testCommentExactlyThirtyDaysOldStillCounts() {
        let issue = ownerItem("acme/web#88", recentComments: [comment("mara-o", daysAgo: 30)])
        XCTAssertEqual(read(issue).ball, .you)
    }

    func testNoCommentsMeansNobody() {
        XCTAssertEqual(read(ownerItem("acme/api#455")), OwnersBallReading(reason: nil, since: nil))
    }

    func testYourPullRequestWithNoReviewStateFallsThroughToComments() {
        let pull = ownerItem("acme/api#2", kind: .pullRequest, checks: .passing,
                             recentComments: [comment("mara-o", daysAgo: 2)])
        XCTAssertEqual(read(pull).reason, .replyOwed(commenter: "mara-o"))
    }
}
