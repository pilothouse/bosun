import XCTest
import Domain
@testable import Application

/// Contract tests for `OwnersSnapshot.showsSameList(as:)` (#160): a refresh that found nothing new
/// shows the same list — only when it fetched, its cost and its version moved — so the App layer can
/// store it without relaying the window out. Anything the sidebar shows differently is a change.
final class OwnersSnapshotSameListTests: XCTestCase {

    func testTwoIdenticalRefreshesShowTheSameList() async {
        let clock = ManualClock()
        let useCase = makeLoader(FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"])]]), clock: clock)
        let first = await useCase.load()
        clock.advance(OwnersRefreshPolicy.interval)

        let second = await useCase.load()

        XCTAssertNotEqual(second.fetchedAt, first.fetchedAt, "it did refresh")
        XCTAssertTrue(second.showsSameList(as: first))
    }

    func testAChangedItemIsADifferentList() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"])]])
        let useCase = makeLoader(search)
        let first = await useCase.load()
        await search.answer([.authoredIssues: [OwnersStubs.page(["a/b#1", "a/b#2"])]])

        let second = await useCase.load(force: true)

        XCTAssertFalse(second.showsSameList(as: first))
    }

    func testAFailedRefreshIsADifferentList() async {
        let search = FakeMineSearch([.authoredIssues: [OwnersStubs.page(["a/b#1"])]])
        let useCase = makeLoader(search)
        let first = await useCase.load()
        await search.fail(GitHubAPIError.transport("offline"))

        let failed = await useCase.load(force: true)

        XCTAssertFalse(failed.showsSameList(as: first), "the failure shows in the footer and the status bar")
    }

    func testAFirstLoadThatFoundNothingDiffersFromNotLoadedYet() async {
        let loaded = await makeLoader(FakeMineSearch()).load()
        XCTAssertEqual(loaded.items, [])
        XCTAssertFalse(loaded.showsSameList(as: .empty), "\"Loading…\" turns into \"Nothing open is yours\"")
    }

    func testATruncatedSearchIsADifferentList() {
        let base = OwnersSnapshot(items: [], fetchedAt: Date(), truncated: [], totals: [:], cost: 4, failure: nil)
        let truncated = OwnersSnapshot(items: [], fetchedAt: Date(), truncated: [.authoredIssues], totals: [:],
                                       cost: 4, failure: nil)
        XCTAssertFalse(truncated.showsSameList(as: base))
    }

    func testAnotherViewerIsADifferentList() {
        let mine = OwnersSnapshot(items: [], fetchedAt: Date(), truncated: [], totals: [:], cost: 4, failure: nil,
                                  viewer: "octocat")
        let theirs = OwnersSnapshot(items: [], fetchedAt: Date(), truncated: [], totals: [:], cost: 4, failure: nil,
                                    viewer: "hubot")
        XCTAssertFalse(theirs.showsSameList(as: mine))
    }

    func testCostAndVersionDontCount() {
        let earlier = OwnersSnapshot(items: [], fetchedAt: Date(timeIntervalSince1970: 1), truncated: [],
                                     totals: [:], cost: 4, failure: nil, version: 1)
        let later = OwnersSnapshot(items: [], fetchedAt: Date(timeIntervalSince1970: 301), truncated: [],
                                   totals: [:], cost: 5, failure: nil, version: 2)
        XCTAssertTrue(later.showsSameList(as: earlier))
    }
}
