import XCTest
@testable import Domain

/// Contract tests for the sentence under a selected card: what holds it, whose move it is and why,
/// or that it is ready, plus what closing it frees.
final class OwnersExplanationTests: XCTestCase {

    private func explain(_ key: String, _ items: [OwnerItem],
                         sessions: [OwnersSessionLink] = []) -> OwnersExplanation? {
        OwnersExplanation.explain(key, board: OwnersBoard(items: items, viewer: "deckhand", sessions: sessions,
                                                          now: OwnersClock.now))
    }

    private func text(_ key: String, _ items: [OwnerItem], sessions: [OwnersSessionLink] = []) -> String? {
        explain(key, items, sessions: sessions)?.text(inRepo: ref(key).repo)
    }

    private func comment(_ login: String, daysAgo: Double) -> OwnerComment {
        OwnerComment(login: login, isBot: false, createdAt: OwnersClock.daysAgo(daysAgo))
    }

    func testItemOffTheBoardHasNoExplanation() {
        XCTAssertNil(explain("acme/api#1", []))
    }

    func testEpicCountsItsSubIssues() {
        let epic = ownerItem("acme/beacon#305", subIssues: OwnerSubIssueSummary(completed: 2, total: 5))
        XCTAssertEqual(explain("acme/beacon#305", [epic]), .epic(done: 2, total: 5))
        XCTAssertEqual(text("acme/beacon#305", [epic]),
                       "An epic isn't counted on its own. It's done when its sub-issues are: 2 of 5 so far.")
    }

    func testBlockedNamesEachBlockerWithWhereItStands() {
        let waiting = ownerItem("acme/api#1", author: "mara-o", recentComments: [comment("deckhand", daysAgo: 4)])
        let blocked = ownerItem("acme/api#2", blockedBy: [ref("acme/api#9")])
        let mine = ownerItem("acme/api#3", kind: .pullRequest, checks: .failing)
        let ready = ownerItem("acme/web#4")
        let item = ownerItem("acme/api#10", blockedBy: [ref("acme/api#1"), ref("acme/api#2"), ref("acme/api#3"),
                                                        ref("acme/web#4"), ref("other/x#5")])
        let items = [item, waiting, blocked, mine, ready]
        XCTAssertEqual(explain("acme/api#10", items), .blocked(unlisted: 0, notes: [
            .waitsOnOwner(key: "acme/api#1", owner: "acme", age: 4 * 86_400),
            .blockedItself(key: "acme/api#2"),
            .yourMove(key: "acme/api#3"),
            .ready(key: "acme/web#4"),
            .notOnBoard(key: "other/x#5")
        ]))
        XCTAssertEqual(text("acme/api#10", items),
                       "Held by #1 and #2 and #3 and web#4 and other/x#5. "
                       + "#1 waits on acme (4d), so this waits too. #2 is blocked itself, so follow the chain. "
                       + "#3 is your move, so start there. web#4 is ready, so start there. "
                       + "other/x#5 isn't one of your items, so check it on GitHub.")
    }

    func testBlockersGitHubCountsButDidNotListAreMentioned() {
        let item = ownerItem("acme/api#480", blockedBy: [ref("acme/api#468")], openBlockedByCount: 3)
        XCTAssertEqual(explain("acme/api#480", [item, ownerItem("acme/api#468")]),
                       .blocked(unlisted: 2, notes: [.ready(key: "acme/api#468")]))
        XCTAssertEqual(text("acme/api#480", [item, ownerItem("acme/api#468")]),
                       "Held by #468 and 2 more. #468 is ready, so start there. "
                       + "GitHub counts 2 more open blockers than were loaded, so check it there.")
    }

    func testOnlyUnlistedBlockersStillExplainTheHold() {
        let item = ownerItem("acme/api#480", openBlockedByCount: 1)
        XCTAssertEqual(text("acme/api#480", [item]),
                       "Held by 1 issue. GitHub counts 1 more open blocker than were loaded, so check it there.")
    }

    func testClosedBlockersAreLeftOut() {
        let item = ownerItem("acme/api#480", blockedBy: [ref("acme/api#1", isOpen: false), ref("acme/api#468")])
        XCTAssertEqual(text("acme/api#480", [item, ownerItem("acme/api#468")]),
                       "Held by #468. #468 is ready, so start there.")
    }

    func testYourMoveSaysWhy() {
        let pull = ownerItem("acme/api#482", kind: .pullRequest, checks: .failing)
        XCTAssertEqual(text("acme/api#482", [pull]), "Yours: CI is red.")
        let review = ownerItem("acme/api#479", kind: .pullRequest, author: "mara-o", matches: [.reviewRequests])
        XCTAssertEqual(text("acme/api#479", [review]), "Yours: mara-o requested your review.")
        let session = OwnersSessionLink(sessionID: "s1", itemKey: "acme/beacon#312", needsYou: true)
        XCTAssertEqual(text("acme/beacon#312", [ownerItem("acme/beacon#312")], sessions: [session]),
                       "Yours: a session asks for input.")
        let reply = ownerItem("acme/api#5", recentComments: [comment("mara-o", daysAgo: 1)])
        XCTAssertEqual(text("acme/api#5", [reply]), "Yours: mara-o commented 1 day ago, reply owed.")
    }

    func testOtherYourMoveReasonsReadPlainly() {
        let changes = ownerItem("acme/api#6", kind: .pullRequest, reviewDecision: .changesRequested)
        XCTAssertEqual(text("acme/api#6", [changes]), "Yours: a reviewer requested changes.")
        let approved = ownerItem("acme/api#7", kind: .pullRequest, reviewDecision: .approved)
        XCTAssertEqual(text("acme/api#7", [approved]), "Yours: approved, ready to merge.")
    }

    func testTheirMoveNamesTheOwnerAndGoesStaleAfterThreeDays() {
        let item = ownerItem("harborworks/atlas-web#88", author: "mara-o",
                             recentComments: [comment("deckhand", daysAgo: 4)])
        XCTAssertEqual(explain("harborworks/atlas-web#88", [item]),
                       .theirs(reason: .youRepliedLast, owner: "harborworks", isPersonal: false,
                               age: 4 * 86_400, isStale: true))
        XCTAssertEqual(text("harborworks/atlas-web#88", [item]),
                       "harborworks's: you replied last, 4 days ago. Past three days, so it shows as stale.")
    }

    func testTheirMoveOnYourOwnAccountSaysTheirs() {
        let pull = ownerItem("deckhand/dotfiles#9", kind: .pullRequest, requestedReviewers: ["dana-k"],
                             lastCommitAt: OwnersClock.daysAgo(2))
        XCTAssertEqual(text("deckhand/dotfiles#9", [pull]),
                       "Theirs: your pull request waits on dana-k's review, 2 days so far.")
    }

    func testAwaitingReviewWithoutOrWithSeveralReviewers() {
        let required = ownerItem("acme/api#1", kind: .pullRequest, reviewDecision: .reviewRequired,
                                 lastCommitAt: OwnersClock.hoursAgo(5))
        XCTAssertEqual(text("acme/api#1", [required]), "acme's: your pull request waits on a review, 5 hours so far.")
        let several = ownerItem("acme/api#2", kind: .pullRequest, requestedReviewers: ["dana-k", "core-team"],
                                lastCommitAt: OwnersClock.hoursAgo(1))
        XCTAssertEqual(text("acme/api#2", [several]),
                       "acme's: your pull request waits on reviews from dana-k, core-team, 1 hour so far.")
    }

    func testReadySaysSoAndCountsWhatClosingItFrees() {
        let item = ownerItem("acme/api#468", blocking: [ref("acme/api#480"), ref("acme/web#91")])
        XCTAssertEqual(explain("acme/api#468", [item]), .ready(frees: 2))
        XCTAssertEqual(text("acme/api#468", [item]),
                       "Nobody waits on anyone and nothing blocks it, so it's ready to pick up. "
                       + "Closing it frees 2 items.")
        XCTAssertEqual(text("acme/api#455", [ownerItem("acme/api#455")]),
                       "Nobody waits on anyone and nothing blocks it, so it's ready to pick up.")
    }

    func testDraftSaysItIsADraft() {
        let draft = ownerItem("acme/portal#57", kind: .pullRequest, isDraft: true, blocking: [ref("acme/portal#1")])
        XCTAssertEqual(text("acme/portal#57", [draft]),
                       "A draft pull request. Nothing blocks it and nobody waits on it. Closing it frees 1 item.")
    }
}
