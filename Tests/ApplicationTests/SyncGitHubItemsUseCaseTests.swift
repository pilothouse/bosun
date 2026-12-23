import XCTest
import Domain
@testable import Application

/// Contract tests for the fingerprint refresh, driven through its `GitHubAPI` port. The use case
/// lists fingerprints for every repo, fetches in full only the new or changed items (one by-id pass
/// for all repos), and hands back each resolved repo's list built from fresh + cached copies.
final class SyncGitHubItemsUseCaseTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let t1 = Date(timeIntervalSince1970: 2_000)

    // MARK: Fake (in-test implementation of the GitHubAPI port)

    /// Serves canned fingerprint lists and full items, and records every by-id request. The other
    /// reads and the writes are never used by this use case, so they throw to make a call loud.
    private actor FakeGitHubAPI: GitHubAPI {
        private let lists: [GitHubRepoFingerprints]
        private let remote: [GitHubItem]
        private(set) var byIDRequests: [[String]] = []
        /// The repo each by-id request named for its items, in the same order.
        private(set) var byIDRepos: [[String]] = []
        private(set) var fingerprintRequests: [[String]] = []

        init(lists: [GitHubRepoFingerprints], remote: [GitHubItem]) {
            self.lists = lists
            self.remote = remote
        }

        func itemFingerprints(repos: [(owner: String, name: String)], kind: GitHubItemKind,
                              states: Set<GitHubItemState>) -> [GitHubRepoFingerprints] {
            let asked = repos.map { "\($0.owner)/\($0.name)" }
            fingerprintRequests.append(asked)
            return lists.filter { asked.contains($0.repositoryNameWithOwner) }
        }

        func itemsByID(_ requests: [(id: String, repository: String)]) -> [GitHubItem] {
            byIDRequests.append(requests.map(\.id))
            byIDRepos.append(requests.map(\.repository))
            return requests.compactMap { request in remote.first { $0.id == request.id } }
        }

        private struct Unused: Error {}
        func currentUser() throws -> GitHubUser { throw Unused() }
        func organizations() throws -> [GitHubOrg] { throw Unused() }
        func viewerRepositories() throws -> [GitHubRepo] { throw Unused() }
        func items(owner: String, repo: String, kind: GitHubItemKind,
                   states: Set<GitHubItemState>) throws -> GitHubItemList { throw Unused() }
        func itemDetail(owner: String, repo: String, number: Int) throws -> GitHubItem { throw Unused() }
        func issueDependencies(owner: String, repo: String, number: Int) throws -> [Int] { throw Unused() }
        func addComment(owner: String, repo: String, number: Int, body: String) throws -> GitHubComment { throw Unused() }
        func mergePullRequest(owner: String, repo: String, number: Int,
                              merge: PRMergeRequest) throws -> PRMergeResult { throw Unused() }
        func editItem(owner: String, repo: String, number: Int, edit: GitHubItemEdit) throws -> GitHubItem { throw Unused() }
        func requestReviewers(owner: String, repo: String, number: Int, logins: [String]) throws -> [GitHubReviewer] { throw Unused() }
        func removeRequestedReviewers(owner: String, repo: String, number: Int, logins: [String]) throws -> [GitHubReviewer] { throw Unused() }
        func repositoryLabels(owner: String, repo: String) throws -> [GitHubLabel] { throw Unused() }
        func assignableUsers(owner: String, repo: String) throws -> [GitHubActor] { throw Unused() }
        func searchIssues(owner: String, repo: String, query: String) throws -> [GitHubItem] { throw Unused() }
        func closePullRequest(owner: String, repo: String, number: Int) throws -> GitHubItem { throw Unused() }
        func closeIssue(owner: String, repo: String, number: Int, reason: IssueCloseReason) throws -> GitHubItem { throw Unused() }
        func deleteBranch(owner: String, repo: String, branch: String) throws { throw Unused() }
    }

    private func item(_ id: String, repo: String = "acme/app", updatedAt: Date?, title: String = "t",
                      state: GitHubItemState = .open) -> GitHubItem {
        GitHubItem(id: id, number: id.hashValue & 0xffff, kind: .issue, title: title, state: state,
                   author: GitHubActor(login: "maya"), createdAt: t0, body: "",
                   repositoryNameWithOwner: repo, updatedAt: updatedAt)
    }

    private func list(_ repo: String, _ prints: [(String, Date)], capped: Bool = false) -> GitHubRepoFingerprints {
        GitHubRepoFingerprints(repositoryNameWithOwner: repo,
                               fingerprints: prints.map { GitHubItemFingerprint(id: $0.0, updatedAt: $0.1) },
                               reachedHistoryCap: capped)
    }

    // MARK: Behaviour

    func testAnUnchangedRefreshFetchesNoItem() async throws {
        let cached = [item("a", updatedAt: t0), item("b", updatedAt: t1)]
        let api = FakeGitHubAPI(lists: [list("acme/app", [("a", t0), ("b", t1)])], remote: [])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app")], kind: .issue, states: [.open], cached: ["acme/app": cached])

        XCTAssertEqual(result["acme/app"]?.items, cached, "the cached copies come back as they were")
        let byID = await api.byIDRequests
        XCTAssertEqual(byID, [], "nothing changed, so no item is downloaded")
    }

    func testOnlyNewAndChangedItemsAreFetched() async throws {
        let cached = [item("a", updatedAt: t0, title: "old a"), item("b", updatedAt: t0, title: "b")]
        let api = FakeGitHubAPI(lists: [list("acme/app", [("c", t1), ("a", t1), ("b", t0)])],
                                remote: [item("a", updatedAt: t1, title: "new a"), item("c", updatedAt: t1, title: "c")])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app")], kind: .issue, states: [.open], cached: ["acme/app": cached])

        XCTAssertEqual(result["acme/app"]?.items.map(\.title), ["c", "new a", "b"], "in the list's order")
        let byID = await api.byIDRequests
        XCTAssertEqual(byID, [["c", "a"]])
    }

    func testOneByIDPassServesEveryRepo() async throws {
        let api = FakeGitHubAPI(
            lists: [list("acme/app", [("a", t1)]), list("beta/web", [("w", t1)])],
            remote: [item("a", updatedAt: t1), item("w", repo: "beta/web", updatedAt: t1)])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app"), ("beta", "web")], kind: .issue, states: [.open], cached: [:])

        XCTAssertEqual(result["acme/app"]?.items.map(\.id), ["a"])
        XCTAssertEqual(result["beta/web"]?.items.map(\.id), ["w"])
        let byID = await api.byIDRequests
        let fingerprints = await api.fingerprintRequests
        XCTAssertEqual(byID, [["a", "w"]], "changed items from all repos share one by-id pass")
        let repos = await api.byIDRepos
        XCTAssertEqual(repos, [["acme/app", "beta/web"]], "each item asked for under the repo that listed it")
        XCTAssertEqual(fingerprints, [["acme/app", "beta/web"]], "all repos share one fingerprint call")
    }

    func testARepoThatDidNotResolveIsLeftOut() async throws {
        let api = FakeGitHubAPI(lists: [list("acme/app", [])], remote: [])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app"), ("acme", "secret")], kind: .issue, states: [.open],
            cached: ["acme/secret": [item("s", repo: "acme/secret", updatedAt: t0)]])

        XCTAssertEqual(result["acme/app"]?.items, [], "resolved with no open work")
        XCTAssertNil(result["acme/secret"], "no entry, so the caller keeps that repo's cache")
    }

    func testRefetchAllDownloadsEveryListedItem() async throws {
        let cached = [item("a", updatedAt: t0, title: "cached")]
        let api = FakeGitHubAPI(lists: [list("acme/app", [("a", t0)])],
                                remote: [item("a", updatedAt: t0, title: "fresh")])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app")], kind: .issue, states: [.open], cached: ["acme/app": cached],
            refetchAll: true)

        XCTAssertEqual(result["acme/app"]?.items.map(\.title), ["fresh"])
        let byID = await api.byIDRequests
        XCTAssertEqual(byID, [["a"]])
    }

    func testTheHistoryCapIsReported() async throws {
        let api = FakeGitHubAPI(lists: [list("acme/app", [], capped: true)], remote: [])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app")], kind: .issue, states: [.open, .closed], cached: [:])

        XCTAssertEqual(result["acme/app"]?.reachedHistoryCap, true)
    }

    func testAChangedItemTheFullFetchNoLongerFindsIsDropped() async throws {
        // Deleted or hidden between the passes: `nodes(ids:)` answers null, so the outdated cached
        // copy must not stand in for it.
        let cached = [item("a", updatedAt: t0), item("b", updatedAt: t0)]
        let api = FakeGitHubAPI(lists: [list("acme/app", [("a", t1), ("b", t0)])], remote: [])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app")], kind: .issue, states: [.open], cached: ["acme/app": cached])

        XCTAssertEqual(result["acme/app"]?.items.map(\.id), ["b"])
    }

    func testAnItemClosedBetweenThePassesLeavesAnOpenOnlyList() async throws {
        let api = FakeGitHubAPI(lists: [list("acme/app", [("a", t1), ("b", t1)])],
                                remote: [item("a", updatedAt: t1, state: .closed), item("b", updatedAt: t1)])

        let result = try await SyncGitHubItemsUseCase(api: api)(
            repos: [("acme", "app")], kind: .issue, states: [.open], cached: [:])

        XCTAssertEqual(result["acme/app"]?.items.map(\.id), ["b"])
    }
}
