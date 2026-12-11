import XCTest
import Domain
@testable import Application

/// Contract tests for `LoadOwnersUseCase`: the five "Mine" searches run one after another, at most
/// two pages each, merge into one list, and a failed refresh keeps the last good items. Driven
/// through a fake search port and an adjustable clock.
final class LoadOwnersUseCaseTests: XCTestCase {

    private static func item(_ key: String) -> OwnerItem { item(key, title: key) }

    private static func item(_ key: String, title: String) -> OwnerItem {
        let hash = key.lastIndex(of: "#")!
        let repo = String(key[..<hash])
        let number = Int(key[key.index(after: hash)...])!
        return OwnerItem(nodeID: "node-\(key)", repo: repo, number: number, kind: .issue, title: title,
                         url: URL(string: "https://github.com/\(repo)/issues/\(number)")!,
                         createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
    }

    fileprivate static func page(_ keys: [String], next: String? = nil, total: Int? = nil,
                                 rateLimit: RateLimit? = nil, cost: Int? = 4) -> MineSearchPage {
        MineSearchPage(items: keys.map(item), hasNextPage: next != nil, endCursor: next,
                       total: total ?? keys.count, rateLimit: rateLimit, cost: cost)
    }

    private func page(_ keys: [String], next: String? = nil, total: Int? = nil,
                      rateLimit: RateLimit? = nil) -> MineSearchPage {
        Self.page(keys, next: next, total: total, rateLimit: rateLimit)
    }

    private func makeUseCase(_ search: FakeMineSearch, clock: Clock = Clock()) -> LoadOwnersUseCase {
        LoadOwnersUseCase(search: search, now: { clock.now() })
    }

    // MARK: Searching

    func testRunsEverySearchOneAfterAnotherFollowingEachSearchsPages() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"], next: "c2"), page(["a/b#2"])]])
        _ = await makeUseCase(search).load()
        let calls = await search.calls
        XCTAssertEqual(calls, [
            Call(search: .authoredIssues, cursor: nil), Call(search: .authoredIssues, cursor: "c2"),
            Call(search: .assignedIssues, cursor: nil), Call(search: .authoredPRs, cursor: nil),
            Call(search: .assignedPRs, cursor: nil), Call(search: .reviewRequests, cursor: nil)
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
        let clock = Clock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"], next: "c2"), page(["a/b#2"])]])
        let snapshot = await makeUseCase(search, clock: clock).load()
        XCTAssertEqual(snapshot.fetchedAt, clock.now())
        XCTAssertEqual(snapshot.cost, 6 * 4, "six pages at four points each")
        XCTAssertNil(snapshot.failure)
    }

    // MARK: Failure

    func testFailedRefreshKeepsTheLastGoodItemsAndSaysWhy() async {
        let clock = Clock()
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
        XCTAssertEqual(current, .empty, "a refresh from before sign-out must not refill the list")
    }

    func testResetForgetsTheItemsAndMakesTheNextLoadFetch() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search)
        _ = await useCase.load()
        await useCase.reset()
        let due = await useCase.isDue()
        let current = await useCase.current
        XCTAssertTrue(due)
        XCTAssertEqual(current, .empty)
    }

    // MARK: Replacing items after a write

    func testReplaceSwapsCachedItemsAndKeepsWhichSearchesFoundThem() async {
        let search = FakeMineSearch([.assignedIssues: [page(["a/b#1", "a/b#2"])]])
        let useCase = makeUseCase(search)
        _ = await useCase.load()
        let generation = await useCase.generation

        await useCase.replace([Self.item("a/b#1", title: "re-read"), Self.item("x/y#9")], generation: generation)

        let current = await useCase.current
        XCTAssertEqual(current.items.map(\.title), ["re-read", "a/b#2"])
        XCTAssertEqual(current.items[0].matches, [.assignedIssues])
    }

    func testReplaceFromBeforeASignOutIsIgnored() async {
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search)
        _ = await useCase.load()
        let before = await useCase.generation
        await useCase.reset()
        _ = await useCase.load()

        await useCase.replace([Self.item("a/b#1", title: "old account")], generation: before)

        let titles = await useCase.current.items.map(\.title)
        XCTAssertEqual(titles, ["a/b#1"])
    }

    func testReplaceDuringARefreshOutlivesThatRefreshsOlderCopy() async {
        let clock = Clock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        let generation = await useCase.generation
        await search.hold()
        async let refreshing = useCase.load(force: true)
        while await search.calls.count <= MineSearch.allCases.count { await Task.yield() }

        await useCase.replace([Self.item("a/b#1", title: "after the write")], generation: generation)
        await search.release()
        _ = await refreshing

        let titles = await useCase.current.items.map(\.title)
        XCTAssertEqual(titles, ["after the write"], "a refresh that started before the write must not undo it")
    }

    // MARK: When a refresh is due

    func testFreshListIsReturnedWithoutFetching() async {
        let clock = Clock()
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
        let clock = Clock()
        let search = FakeMineSearch([.authoredIssues: [page(["a/b#1"])]])
        let useCase = makeUseCase(search, clock: clock)
        _ = await useCase.load()
        clock.advance(OwnersRefreshPolicy.interval)
        _ = await useCase.load()
        let count = await search.calls.count
        XCTAssertEqual(count, 2 * MineSearch.allCases.count)
    }

    func testAfterAFailureOnlyAForcedLoadRetriesBeforeTheInterval() async {
        let clock = Clock()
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
        let clock = Clock()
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
        let clock = Clock()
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

// MARK: - Fakes

private struct Call: Equatable {
    let search: MineSearch
    let cursor: String?
}

private struct SearchFailed: Error {}

/// Answers each search from `pages[search]`: the first page for a nil cursor, page k for cursor
/// "c{k}". A search without pages answers one empty page.
private actor FakeMineSearch: GitHubMineSearch {
    private(set) var calls: [Call] = []
    private var pages: [MineSearch: [MineSearchPage]]
    private var failure: Error?
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ pages: [MineSearch: [MineSearchPage]] = [:]) { self.pages = pages }
    func answer(_ pages: [MineSearch: [MineSearchPage]]) { self.pages = pages; failure = nil }
    func fail(_ error: Error) { failure = error }
    func hold() { held = true }
    func release() {
        held = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func search(_ search: MineSearch, after cursor: String?) async throws -> MineSearchPage {
        calls.append(Call(search: search, cursor: cursor))
        if held { await withCheckedContinuation { waiting.append($0) } }
        if let failure { throw failure }
        let list = pages[search] ?? [LoadOwnersUseCaseTests.page([])]
        let index = cursor.flatMap { Int($0.dropFirst()) }.map { $0 - 1 } ?? 0
        return list[min(index, list.count - 1)]
    }

    func items(ids: [String]) async throws -> [OwnerItem] { [] }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
}
