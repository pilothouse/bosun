import XCTest
@testable import Domain

/// Contract tests for `GitHubItemFreshness`, the rule behind a fingerprint refresh: a cheap list
/// pass reports each item's `updatedAt` plus the two fields GitHub changes *without* moving it (the
/// sub-issue parent and the blocked-by count); only the items whose cached copy no longer matches
/// are fetched in full, and the list is rebuilt in the fingerprint order from fresh + cached copies.
final class GitHubItemFreshnessTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let t1 = Date(timeIntervalSince1970: 2_000)

    private func item(_ id: String, updatedAt: Date?, parent: Int? = nil, blockedByTotal: Int? = nil,
                      title: String = "t", state: GitHubItemState = .open) -> GitHubItem {
        GitHubItem(id: id, number: 1, kind: .issue, title: title, state: state,
                   author: GitHubActor(login: "maya"), createdAt: t0, body: "",
                   repositoryNameWithOwner: "acme/app", parentNumber: parent,
                   updatedAt: updatedAt, blockedByTotal: blockedByTotal)
    }

    private func fp(_ id: String, _ updatedAt: Date, parent: Int? = nil,
                       blockedByTotal: Int? = nil) -> GitHubItemFingerprint {
        GitHubItemFingerprint(id: id, updatedAt: updatedAt, parentNumber: parent,
                              blockedByTotal: blockedByTotal)
    }

    // MARK: - isCurrent

    func testCachedItemWithTheSameFingerprintIsCurrent() {
        XCTAssertTrue(GitHubItemFreshness.isCurrent(item("a", updatedAt: t0, parent: 3, blockedByTotal: 2),
                                                    for: fp("a", t0, parent: 3, blockedByTotal: 2)))
    }

    func testANewerUpdatedAtIsNotCurrent() {
        XCTAssertFalse(GitHubItemFreshness.isCurrent(item("a", updatedAt: t0), for: fp("a", t1)))
    }

    func testACacheRowWrittenBeforeUpdatedAtIsNeverCurrent() {
        // An older cache has no `updatedAt`, so nothing proves it still matches: fetch it once.
        XCTAssertFalse(GitHubItemFreshness.isCurrent(item("a", updatedAt: nil), for: fp("a", t0)))
    }

    func testANewParentIsNotCurrentEvenWithTheSameUpdatedAt() {
        // Adding a sub-issue parent doesn't move the child's `updatedAt`.
        XCTAssertFalse(GitHubItemFreshness.isCurrent(item("a", updatedAt: t0, parent: nil),
                                                     for: fp("a", t0, parent: 9)))
    }

    func testAChangedBlockerCountIsNotCurrentEvenWithTheSameUpdatedAt() {
        // Adding or removing a blocker doesn't move the blocked issue's `updatedAt`.
        XCTAssertFalse(GitHubItemFreshness.isCurrent(item("a", updatedAt: t0, blockedByTotal: 1),
                                                     for: fp("a", t0, blockedByTotal: 2)))
    }

    // MARK: - idsToFetch

    func testOnlyNewAndChangedItemsAreFetched() {
        let cached = [item("same", updatedAt: t0), item("edited", updatedAt: t0), item("gone", updatedAt: t0)]
        let prints = [fp("new", t1), fp("same", t0), fp("edited", t1)]

        XCTAssertEqual(GitHubItemFreshness.idsToFetch(prints, cached: cached, refetchAll: false),
                       ["new", "edited"], "in fingerprint order; a vanished id is never fetched")
    }

    func testAnUnchangedListFetchesNothing() {
        let cached = [item("a", updatedAt: t0), item("b", updatedAt: t1)]
        XCTAssertEqual(GitHubItemFreshness.idsToFetch([fp("a", t0), fp("b", t1)],
                                                      cached: cached, refetchAll: false), [])
    }

    func testRefetchAllFetchesEveryListedItem() {
        let cached = [item("a", updatedAt: t0)]
        XCTAssertEqual(GitHubItemFreshness.idsToFetch([fp("a", t0), fp("b", t0)],
                                                      cached: cached, refetchAll: true), ["a", "b"])
    }

    // MARK: - assemble

    func testAssembleKeepsFingerprintOrderAndPrefersTheFreshCopy() {
        let cached = [item("a", updatedAt: t0, title: "cached a"), item("b", updatedAt: t0, title: "cached b")]
        let fetched = [item("b", updatedAt: t1, title: "fresh b"), item("c", updatedAt: t1, title: "fresh c")]
        let prints = [fp("c", t1), fp("b", t1), fp("a", t0)]

        let out = GitHubItemFreshness.assemble(prints, cached: cached, fetched: fetched, states: [.open])

        XCTAssertEqual(out.map(\.title), ["fresh c", "fresh b", "cached a"])
    }

    func testAssembleDropsVanishedItems() {
        let cached = [item("a", updatedAt: t0), item("gone", updatedAt: t0)]
        let out = GitHubItemFreshness.assemble([fp("a", t0)], cached: cached, fetched: [], states: [.open])
        XCTAssertEqual(out.map(\.id), ["a"])
    }

    func testAssembleDropsAStaleItemTheFetchDidNotReturn() {
        // A changed item whose full fetch came back empty (deleted or hidden in between) must not
        // fall back to its outdated cached copy.
        let out = GitHubItemFreshness.assemble([fp("a", t1)], cached: [item("a", updatedAt: t0)], fetched: [],
                                               states: [.open])
        XCTAssertEqual(out, [])
    }

    func testAssembleDropsAFetchedCopyWhoseStateIsNoLongerRequested() {
        // Closed between the fingerprint list and the full fetch: an open-only list must not keep it.
        let fetched = [item("a", updatedAt: t1, state: .closed), item("b", updatedAt: t1)]
        let out = GitHubItemFreshness.assemble([fp("a", t0), fp("b", t0)], cached: [item("a", updatedAt: t0)],
                                               fetched: fetched, states: [.open])
        XCTAssertEqual(out.map(\.id), ["b"], "neither the closed copy nor its outdated cached one stays")
    }

    func testAssembleKeepsAFetchedCopyInAnyRequestedState() {
        let fetched = [item("a", updatedAt: t1, state: .closed)]
        let out = GitHubItemFreshness.assemble([fp("a", t1)], cached: [], fetched: fetched, states: [.open, .closed])
        XCTAssertEqual(out.map(\.id), ["a"])
    }
}
