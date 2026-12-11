import XCTest
@testable import Domain

/// Contract tests for the "Mine" searches: their GitHub queries, the page cap, how the five result
/// lists merge into one, and the followed-owner scope.
final class MineSearchTests: XCTestCase {

    // MARK: Queries

    func testEverySearchNamesIssueOrPullRequestBecauseGitHubReturnsNothingOtherwise() {
        for search in MineSearch.allCases {
            let query = search.query
            XCTAssertTrue(query.contains("is:issue") || query.contains("is:pr"), query)
        }
    }

    func testEverySearchIsOpenUnarchivedAndNewestFirst() {
        for search in MineSearch.allCases {
            XCTAssertTrue(search.query.hasPrefix("is:open "), search.query)
            XCTAssertTrue(search.query.contains("archived:false"), search.query)
            XCTAssertTrue(search.query.hasSuffix(" sort:updated-desc"), search.query)
        }
    }

    func testQueriesMatchTheirSearch() {
        XCTAssertEqual(MineSearch.authoredIssues.query,
                       "is:open is:issue archived:false author:@me sort:updated-desc")
        XCTAssertEqual(MineSearch.assignedIssues.query,
                       "is:open is:issue archived:false assignee:@me sort:updated-desc")
        XCTAssertEqual(MineSearch.authoredPRs.query,
                       "is:open is:pr archived:false author:@me sort:updated-desc")
        XCTAssertEqual(MineSearch.assignedPRs.query,
                       "is:open is:pr archived:false assignee:@me sort:updated-desc")
        XCTAssertEqual(MineSearch.reviewRequests.query,
                       "is:open is:pr archived:false review-requested:@me sort:updated-desc")
    }

    // MARK: Paging

    func testFetchesASecondPageWhenThereIsMore() {
        XCTAssertTrue(MineSearch.shouldFetchNextPage(pagesFetched: 1, hasNextPage: true))
    }

    func testStopsAtTwoPagesEvenWhenThereIsMore() {
        XCTAssertFalse(MineSearch.shouldFetchNextPage(pagesFetched: 2, hasNextPage: true))
        XCTAssertEqual(MineSearch.pageSize, 50)
    }

    func testStopsWhenTheLastPageWasTheEnd() {
        XCTAssertFalse(MineSearch.shouldFetchNextPage(pagesFetched: 1, hasNextPage: false))
    }

    func testResultIsTruncatedOnlyWhenThePageCapLeftMoreBehind() {
        XCTAssertTrue(MineSearch.isTruncated(pagesFetched: 2, hasNextPage: true))
        XCTAssertFalse(MineSearch.isTruncated(pagesFetched: 2, hasNextPage: false))
        XCTAssertFalse(MineSearch.isTruncated(pagesFetched: 1, hasNextPage: true))
    }

    // MARK: Merge

    func testMergeKeepsEachItemOnceAndRecordsEverySearchItMatched() {
        let issue = ownerItem("acme/api#1")
        let merged = MineSearch.merge([.authoredIssues: [issue], .assignedIssues: [issue]])
        XCTAssertEqual(merged.map(\.key), ["acme/api#1"])
        XCTAssertEqual(merged.first?.matches, [.authoredIssues, .assignedIssues])
    }

    func testMergeOrdersBySearchOrderThenResultOrder() {
        let first = ownerItem("acme/api#1")
        let second = ownerItem("acme/api#2")
        let pull = ownerItem("acme/api#3", kind: .pullRequest)
        let merged = MineSearch.merge([.reviewRequests: [pull], .assignedIssues: [second, first],
                                       .authoredIssues: [first]])
        XCTAssertEqual(merged.map(\.key), ["acme/api#1", "acme/api#2", "acme/api#3"])
    }

    func testMergeDedupesByNodeIDNotByKey() {
        let renamed = OwnerItem(nodeID: "node-acme/api#1", repo: "acme/api-v2", number: 1, kind: .issue,
                                title: "moved", url: URL(string: "https://github.com/acme/api-v2/issues/1")!,
                                createdAt: OwnersClock.daysAgo(2), updatedAt: OwnersClock.daysAgo(1))
        let merged = MineSearch.merge([.authoredIssues: [ownerItem("acme/api#1")], .assignedIssues: [renamed]])
        XCTAssertEqual(merged.count, 1)
    }

    // MARK: Replacing re-read items

    func testReplacingSwapsCachedItemsByNodeIDAndKeepsWhichSearchesFoundThem() {
        let cached = [ownerItem("acme/api#1", title: "old", matches: [.assignedIssues]), ownerItem("acme/api#2")]
        let reread = ownerItem("acme/api#1", title: "new", blockedBy: [ref("acme/api#2")])
        let result = MineSearch.replacing(cached, with: [reread])
        XCTAssertEqual(result.map(\.key), ["acme/api#1", "acme/api#2"])
        XCTAssertEqual(result[0].title, "new")
        XCTAssertEqual(result[0].blockedBy.map(\.key), ["acme/api#2"])
        XCTAssertEqual(result[0].matches, [.assignedIssues])
        XCTAssertEqual(result[1], cached[1])
    }

    func testReplacingLeavesOutItemsThatWereNotLoaded() {
        let cached = [ownerItem("acme/api#1")]
        XCTAssertEqual(MineSearch.replacing(cached, with: [ownerItem("other/x#9")]), cached)
    }

    // MARK: Followed-owner scope

    func testScopeKeepsOnlyFollowedOwnersIgnoringCase() {
        let items = [ownerItem("Acme/api#1"), ownerItem("other/web#2"), ownerItem("deckhand/dotfiles#4")]
        let kept = OwnersScope.filter(items, followedOwners: ["acme", "DeckHand"])
        XCTAssertEqual(kept.map(\.key), ["Acme/api#1", "deckhand/dotfiles#4"])
    }

    func testScopeWithNoFollowedOwnersKeepsNothing() {
        XCTAssertEqual(OwnersScope.filter([ownerItem("acme/api#1")], followedOwners: []), [])
    }

    // MARK: Item identity

    func testKeyAndOwnerComeFromTheRepo() {
        let item = ownerItem("harborworks/atlas-api#482")
        XCTAssertEqual(item.key, "harborworks/atlas-api#482")
        XCTAssertEqual(item.owner, "harborworks")
        XCTAssertEqual(ref("harborworks/atlas-api#468").key, "harborworks/atlas-api#468")
    }

    func testAnIssueWithSubIssuesIsAnEpic() {
        XCTAssertTrue(ownerItem("a/b#1", subIssues: OwnerSubIssueSummary(completed: 0, total: 3)).isEpic)
        XCTAssertFalse(ownerItem("a/b#1", subIssues: OwnerSubIssueSummary(completed: 0, total: 0)).isEpic)
        XCTAssertFalse(ownerItem("a/b#1").isEpic)
    }
}
