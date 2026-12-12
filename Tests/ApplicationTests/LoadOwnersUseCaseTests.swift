import XCTest
import Domain
@testable import Application

/// Contract tests for `LoadOwnersUseCase`: the five "Mine" searches run one after another, at most
/// two pages each, merge into one list, and a failed refresh keeps the last good items. Driven
/// through a fake search port and an adjustable clock.
final class LoadOwnersUseCaseTests: XCTestCase {

    private func page(_ keys: [String], next: String? = nil, total: Int? = nil,
                      rateLimit: RateLimit? = nil) -> MineSearchPage {
        OwnersStubs.page(keys, next: next, total: total, rateLimit: rateLimit)
    }

    private func makeUseCase(_ search: FakeMineSearch, clock: ManualClock = ManualClock()) -> LoadOwnersUseCase {
        makeLoader(search, clock: clock)
    }

    // MARK: Searching

    func testRunsEverySearchOneAfterAnotherFollowingEachSearchsPages() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"], next: "c2"), page(["a/b#2"])]])
        _ = await makeUseCase(search).load()
        let calls = await search.calls
        XCTAssertEqual(calls, [
            SearchCall(search: .authoredIssues, cursor: nil), SearchCall(search: .authoredIssues, cursor: "c2"),
            SearchCall(search: .assignedIssues, cursor: nil), SearchCall(search: .authoredPRs, cursor: nil),
            SearchCall(search: .assignedPRs, cursor: nil), SearchCall(search: .reviewRequests, cursor: nil)
        ])
    }

    func testStopsAtThePageCapAndReportsTheSearchAsTruncated() async {
        let endless = [page(["a/b#1"], next: "c2", total: 143), page(["a/b#2"], next: "c3", total: 143)]
        let search = FakeMineSearch([.authoredIssues: endless])
        let snapshot = await makeUseCase(search).load()
        let authoredCalls = await search.calls.filter { $0.search == .authoredIssues }
        XCTAssertEqual(authoredCalls.count, MineSearch.maxPages)
        XCTAssertEqual(snapshot.truncated, [.authoredIssues])
        XCTAssertEqual(snapshot.totals[.authoredIssues], 143)
    }

    func testAMissingCursorEndsTheSearchEvenWhenMoreIsClaimed() async {
        let broken = MineSearchPage(items: [], hasNextPage: true, endCursor: nil, total: 9, rateLimit: nil, cost: 1)
        let search = FakeMineSearch([.assignedIssues: [broken]])
        _ = await makeUseCase(search).load()
        let assignedCalls = await search.calls.filter { $0.search == .assignedIssues }
        XCTAssertEqual(assignedCalls.count, 1)
    }

    func testMergesTheSearchesIntoOneListWithEveryMatch() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1", "a/b#2"])],
                                     .assignedIssues: [page(["a/b#2", "c/d#3"])]])
        let snapshot = await makeUseCase(search).load()
        XCTAssertEqual(snapshot.items.map(\.key), ["a/b#1", "a/b#2", "c/d#3"])
        XCTAssertEqual(snapshot.items[1].matches, [.authoredIssues, .assignedIssues])
    }

    func testKeepsItemsOfEveryOwnerForTheCallerToFilter() async {
        let search = FakeMineSearch([.authoredIssues: [page(["followed/x#1", "unfollowed/y#2"])]])
        let snapshot = await makeUseCase(search).load()
        XCTAssertEqual(snapshot.items.count, 2)
    }

    func testRecordsWhenItFetchedAndWhatItCost() async {
        let clock = ManualClock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"], next: "c2"), page(["a/b#2"])]])
        let snapshot = await makeUseCase(search, clock: clock).load()
        XCTAssertEqual(snapshot.fetchedAt, clock.now())
        XCTAssertEqual(snapshot.cost, 6 * 4, "six pages at four points each")
        XCTAssertNil(snapshot.failure)
    }

    // MARK: Failure

    func testFailedRefreshKeepsTheLastGoodItemsAndSaysWhy() async {
        let clock = ManualClock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search, clock: clock)
        let first = await useCase.load()
        await search.fail(GitHubAPIError.transport("offline"))
        clock.advance(10)

        let second = await useCase.load(force: true)

        XCTAssertEqual(second.items, first.items)
        XCTAssertEqual(second.fetchedAt, first.fetchedAt)
        XCTAssertEqual(second.failure, .transport("offline"))
    }

    func testOtherErrorsReadAsTransportFailures() async {
        let search = FakeMineSearch()
        await search.fail(SearchFailed())
        let snapshot = await makeUseCase(search).load()
        guard case .transport = snapshot.failure else { return XCTFail("got \(String(describing: snapshot.failure))") }
    }

    func testAFailedSearchDropsThatRefreshsPartialResults() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search)
        _ = await useCase.load()
        await search.answer([.authoredIssues: [page(["a/b#9"])]])
        await search.fail(GitHubAPIError.http(status: 502))
        let snapshot = await useCase.load(force: true)
        XCTAssertEqual(snapshot.items.map(\.key), ["a/b#1"])
    }

    func testNextSuccessClearsTheFailure() async {
        let search = FakeMineSearch()
        let useCase = makeUseCase(search)
        await search.fail(GitHubAPIError.transport("offline"))
        _ = await useCase.load()
        await search.answer([.authoredIssues: [page(["a/b#1"])]])
        let snapshot = await useCase.load(force: true)
        XCTAssertNil(snapshot.failure)
        XCTAssertEqual(snapshot.items.map(\.key), ["a/b#1"])
    }

    // MARK: Joining and reset

    func testConcurrentLoadsShareOneRefresh() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        await search.hold()
        let useCase = makeUseCase(search)

        async let first = useCase.load()
        async let second = useCase.load(force: true)
        while await search.calls.isEmpty { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        await search.release()
        let snapshots = await [first, second]

        XCTAssertEqual(snapshots.map { $0.items.map(\.key) }, [["a/b#1"], ["a/b#1"]])
        let count = await search.calls.count
        XCTAssertEqual(count, MineSearch.allCases.count, "the second caller joins the refresh in flight")
    }

    func testResetDropsAResultThatArrivesAfterIt() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        await search.hold()
        let useCase = makeUseCase(search)

        async let late = useCase.load()
        while await search.calls.isEmpty { await Task.yield() }
        await useCase.reset()
        await search.release()
        _ = await late

        let current = await useCase.current
        XCTAssertEqual(current.items, [], "a refresh from before sign-out must not refill the list")
        XCTAssertNil(current.fetchedAt)
        XCTAssertNil(current.failure)
    }

    func testResetForgetsTheItemsAndMakesTheNextLoadFetch() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search)
        _ = await useCase.load()
        await useCase.reset()
        let due = await useCase.isDue()
        let current = await useCase.current
        XCTAssertTrue(due)
        XCTAssertEqual(current.items, [])
        XCTAssertNil(current.fetchedAt)
    }

    // MARK: When a refresh is due

    func testFreshListIsReturnedWithoutFetching() async {
        let clock = ManualClock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        clock.advance(OwnersRefreshPolicy.interval - 1)
        let snapshot = await useCase.load()
        XCTAssertEqual(snapshot.items.map(\.key), ["a/b#1"])
        let count = await search.calls.count
        XCTAssertEqual(count, MineSearch.allCases.count)
    }

    func testStaleListRefetches() async {
        let clock = ManualClock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        clock.advance(OwnersRefreshPolicy.interval)
        _ = await useCase.load()
        let count = await search.calls.count
        XCTAssertEqual(count, 2 * MineSearch.allCases.count)
    }

    func testAfterAFailureOnlyAForcedLoadRetriesBeforeTheInterval() async {
        let clock = ManualClock()
        let search = FakeMineSearch()
        await search.fail(GitHubAPIError.transport("offline"))
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        clock.advance(60)
        let background = await useCase.isDue()
        let forced = await useCase.isDue(force: true)
        XCTAssertFalse(background, "an offline Mac must not retry every tick")
        XCTAssertTrue(forced)
    }

    func testLowBudgetFromThePageHoldsBackgroundRefresh() async {
        let clock = ManualClock()
        let low = RateLimit(limit: 5_000, remaining: 40, resetAt: clock.now() + 3_600)
        let search = FakeMineSearch([.reviewRequests: [page([], rateLimit: low)]])
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        clock.advance(OwnersRefreshPolicy.interval)
        let background = await useCase.isDue()
        let forced = await useCase.isDue(force: true)
        XCTAssertFalse(background)
        XCTAssertTrue(forced)
    }

    func testRateLimitedFailureBlocksEvenAForcedLoadUntilReset() async {
        let clock = ManualClock()
        let search = FakeMineSearch()
        await search.fail(GitHubAPIError.rateLimited(resetAt: clock.now() + 600))
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        let blocked = await useCase.isDue(force: true)
        clock.advance(600)
        let afterReset = await useCase.isDue(force: true)
        XCTAssertFalse(blocked)
        XCTAssertTrue(afterReset)
    }
}
