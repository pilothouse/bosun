import XCTest
@testable import Domain

/// Contract tests for `GitHubItemStates.continuation`, the paging rule every list fetch shares:
/// follow the next cursor until the list ends, except that a bounded (closed/merged) fetch stops at
/// `historyCap` items and reports whether that cut older history off.
final class GitHubItemStatesContinuationTests: XCTestCase {
    func testAnOpenOnlyListFollowsEveryPage() {
        let step = GitHubItemStates.continuation(fetched: 900, nextCursor: "c9", bounded: false)
        XCTAssertEqual(step.cursor, "c9", "the open working set is never capped")
        XCTAssertFalse(step.reachedHistoryCap)
    }

    func testABoundedListBelowTheCapKeepsPaging() {
        let step = GitHubItemStates.continuation(fetched: GitHubItemStates.historyCap - 1,
                                                 nextCursor: "c2", bounded: true)
        XCTAssertEqual(step.cursor, "c2")
        XCTAssertFalse(step.reachedHistoryCap)
    }

    func testABoundedListStopsAtTheCapAndReportsTheCut() {
        let step = GitHubItemStates.continuation(fetched: GitHubItemStates.historyCap,
                                                 nextCursor: "c3", bounded: true)
        XCTAssertNil(step.cursor)
        XCTAssertTrue(step.reachedHistoryCap, "more history remained past the cap")
    }

    func testABoundedListThatEndsExactlyAtTheCapIsNotCut() {
        let step = GitHubItemStates.continuation(fetched: GitHubItemStates.historyCap,
                                                 nextCursor: nil, bounded: true)
        XCTAssertNil(step.cursor)
        XCTAssertFalse(step.reachedHistoryCap)
    }

    func testTheLastPageStops() {
        let step = GitHubItemStates.continuation(fetched: 12, nextCursor: nil, bounded: false)
        XCTAssertNil(step.cursor)
        XCTAssertFalse(step.reachedHistoryCap)
    }
}
