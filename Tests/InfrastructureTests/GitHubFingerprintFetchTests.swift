import XCTest
import Application
import Domain
@testable import Infrastructure

/// Drives the refresh's two GraphQL passes on `GitHubAPIClient` — `itemFingerprints` and `itemsByID`
/// — through a stubbed `URLSession` answered by `FakeGitHubGraphQL`, plus the
/// `SyncGitHubItemsUseCase` running on top of them. Covers what the adapter promises (repos of any
/// owners share requests, overflow continues from the cursor, an inaccessible repo is left out, ids
/// map back to typed items) and what the refresh costs on the wire.
final class GitHubFingerprintFetchTests: XCTestCase {
    private var server: FakeGitHubGraphQL!

    override func setUp() {
        super.setUp()
        server = FakeGitHubGraphQL()
        let server = self.server!
        StubURLProtocol.handler = { try server.handle($0) }
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        server = nil
        super.tearDown()
    }

    // MARK: Fingerprints

    func testReposOfManyOwnersShareOneRequest() async throws {
        server.setItems([issue(1, in: "acme"), issue(2, in: "acme")], repo: "acme/api")
        server.setItems([issue(3, in: "beta")], repo: "beta/web")
        server.setItems([], repo: "gamma/docs")

        let lists = try await makeClient().itemFingerprints(
            repos: [("acme", "api"), ("beta", "web"), ("gamma", "docs")], kind: .issue, states: [.open])

        XCTAssertEqual(server.requests.count, 1, "three repos of three owners in one aliased request")
        XCTAssertEqual(lists.map(\.repositoryNameWithOwner), ["acme/api", "beta/web", "gamma/docs"],
                       "one list per repo, in the order asked")
        XCTAssertEqual(lists[0].fingerprints.map(\.id), ["I_acme_1", "I_acme_2"])
        XCTAssertEqual(lists[0].fingerprints.first?.updatedAt, Date(timeIntervalSince1970: 1_781_000_000))
        XCTAssertEqual(lists[0].fingerprints.first?.blockedByTotal, 0, "issues carry their blocker count")
        XCTAssertEqual(lists[2].fingerprints, [], "a repo with no open work resolves empty")
    }

    func testSeventyReposAcrossThirteenOwnersTakeTenRequests() async throws {
        // The shape the batch used to split per owner: 13 owners' repos chunked by 15 each, one owner
        // after another — 14 requests per kind, 28 in all. Mixed-owner chunks need 5 per kind.
        let repos = (0..<70).map { (owner: "owner\($0 % 13)", name: "repo\($0)") }
        for repo in repos { server.setItems([issue(1, in: repo.name), pull(2, in: repo.name)], repo: "\(repo.owner)/\(repo.name)") }
        let client = makeClient()

        let prs = try await client.itemFingerprints(repos: repos, kind: .pullRequest, states: [.open])
        let issues = try await client.itemFingerprints(repos: repos, kind: .issue, states: [.open])

        XCTAssertEqual(server.requests.count, 10)
        XCTAssertEqual(prs.count, 70)
        XCTAssertEqual(issues.count, 70)
    }

    func testAnOverflowingRepoContinuesFromItsCursor() async throws {
        // 120 items used to cost the batch's first page plus a full re-fetch of 3 pages (4 requests).
        server.setItems((1...120).map { issue($0, in: "big") }, repo: "acme/big")
        server.setItems([issue(1, in: "small")], repo: "acme/small")

        let lists = try await makeClient().itemFingerprints(
            repos: [("acme", "big"), ("acme", "small")], kind: .issue, states: [.open])

        XCTAssertEqual(server.requests.count, 2, "one page for both repos, then the big repo's rest")
        XCTAssertEqual(server.requests.last?.variables["c0"] as? String, "offset:100",
                       "the second request starts where the first page ended")
        XCTAssertNil(server.requests.last?.variables["o1"], "only the overflowing repo pages on")
        XCTAssertEqual(lists[0].fingerprints.count, 120)
        XCTAssertEqual(Set(lists[0].fingerprints.map(\.id)).count, 120, "no page read twice")
        XCTAssertEqual(lists[1].fingerprints.count, 1)
    }

    func testClosedHistoryStopsAtTheCap() async throws {
        server.setItems((1...350).map { issue($0, in: "old") }, repo: "acme/old")

        let lists = try await makeClient().itemFingerprints(
            repos: [("acme", "old")], kind: .issue, states: [.open, .closed])

        XCTAssertEqual(lists[0].fingerprints.count, GitHubItemStates.historyCap)
        XCTAssertTrue(lists[0].reachedHistoryCap)
        XCTAssertEqual(server.requests.count, 2)
    }

    func testAnInaccessibleRepoIsLeftOut() async throws {
        server.setItems([issue(1, in: "api")], repo: "acme/api")

        let lists = try await makeClient().itemFingerprints(
            repos: [("acme", "api"), ("acme", "secret")], kind: .issue, states: [.open])

        XCTAssertEqual(lists.map(\.repositoryNameWithOwner), ["acme/api"],
                       "a null (inaccessible) alias is dropped so its cache stays untouched")
    }

    func testFingerprintRequestsOptIntoSubIssues() async throws {
        let captured = HeaderBox()
        let server = self.server!
        StubURLProtocol.handler = { request in
            captured.value = request.value(forHTTPHeaderField: "GraphQL-Features")
            return try server.handle(request)
        }
        server.setItems([], repo: "acme/api")
        _ = try await makeClient().itemFingerprints(repos: [("acme", "api")], kind: .issue, states: [.open])
        XCTAssertEqual(captured.value, "sub_issues", "`parent` and the blocker summary need the feature header")
    }

    func testNoReposMakesNoRequest() async throws {
        let lists = try await makeClient().itemFingerprints(repos: [], kind: .issue, states: [.open])
        XCTAssertEqual(lists, [])
        XCTAssertEqual(server.requests.count, 0)
    }

    func testARepoThatTurnsInaccessibleOnAnOverflowPageIsLeftOut() async throws {
        server.setItems((1...120).map { issue($0, in: "api") }, repo: "acme/api")
        server.setItems([issue(1, in: "web")], repo: "acme/web")
        server.makeInaccessibleAfterFirstPage("acme/api")

        let lists = try await makeClient().itemFingerprints(
            repos: [("acme", "api"), ("acme", "web")], kind: .issue, states: [.open])

        XCTAssertEqual(lists.map(\.repositoryNameWithOwner), ["acme/web"],
                       "a partial list would read as 20 items gone; the repo keeps its cache instead")
        XCTAssertEqual(server.requests.count, 2)
    }

    func testAtMostThreeRequestsRunAtOnce() async throws {
        let repos = (0..<100).map { (owner: "acme", name: "repo\($0)") }
        for repo in repos { server.setItems([], repo: "acme/\(repo.name)") }
        server.latency = 0.05
        ConcurrentStubURLProtocol.server = server
        defer { ConcurrentStubURLProtocol.server = nil }

        let lists = try await makeClient(protocolClass: ConcurrentStubURLProtocol.self)
            .itemFingerprints(repos: repos, kind: .issue, states: [.open])

        XCTAssertEqual(lists.count, 100)
        XCTAssertEqual(server.requests.count, 7, "100 repos in chunks of 15")
        XCTAssertLessThanOrEqual(server.maxInFlight, 3)
        XCTAssertGreaterThan(server.maxInFlight, 1, "chunks run side by side, not one after another")
    }

    // MARK: Items by id

    func testItemsByIDMapsEachNodesKindAndRepo() async throws {
        server.setItems([issue(7, in: "api"), pull(8, in: "api")], repo: "acme/api")
        server.setItems([issue(9, in: "web")], repo: "beta/web")

        let items = try await makeClient().itemsByID([("PR_api_8", "acme/api"), ("I_gone", "acme/api"),
                                                      ("I_web_9", "beta/web"), ("I_api_7", "acme/api")])

        XCTAssertEqual(items.map(\.id), ["PR_api_8", "I_web_9", "I_api_7"],
                       "in the order asked; an id that no longer resolves is left out")
        XCTAssertEqual(items.map(\.kind), [.pullRequest, .issue, .issue])
        XCTAssertEqual(items.map(\.repositoryNameWithOwner), ["acme/api", "beta/web", "acme/api"])
        XCTAssertEqual(items[0].branch, "feature/item-8")
        XCTAssertEqual(items[0].updatedAt, Date(timeIntervalSince1970: 1_781_000_000))
        XCTAssertNil(items[0].blockedByTotal, "pull requests have no blockers")
        XCTAssertEqual(items[1].blockedByTotal, 0)
        XCTAssertEqual(items[1].labels, ["bug", "p2"])
    }

    func testItemsByIDNamesEachItemByTheRepoItWasListedUnder() async throws {
        // GitHub answers with its own spelling of the repo; rows and cache keys use the one asked for,
        // like the list pass, so a case difference can't split one repo in two.
        server.setItems([issue(7, in: "api")], repo: "acme/api")

        let items = try await makeClient().itemsByID([("I_api_7", "Acme/API")])

        XCTAssertEqual(items.map(\.repositoryNameWithOwner), ["Acme/API"])
    }

    func testItemsByIDAsksForAtMostOneHundredIDsPerRequest() async throws {
        server.setItems((1...250).map { issue($0, in: "api") }, repo: "acme/api")
        let ids = (1...250).map { "I_api_\($0)" }

        let items = try await makeClient().itemsByID(ids.map { ($0, "acme/api") })

        XCTAssertEqual(server.requests.count, 3)
        XCTAssertEqual(items.map(\.id), ids, "chunks reassemble in order")
    }

    func testItemsByIDWithNoIDsMakesNoRequest() async throws {
        let items = try await makeClient().itemsByID([])
        XCTAssertEqual(items, [])
        XCTAssertEqual(server.requests.count, 0)
    }

    // MARK: What a refresh costs (fingerprint refresh over a warm cache vs the full list)

    func testAnUnchangedRefreshDownloadsOnlyFingerprints() async throws {
        let client = makeClient()
        let body = String(repeating: "Steps, context and a checklist. ", count: 110)   // ≈ 3.5 KB
        server.setItems((1...100).map { issue($0, in: "api", body: body) }, repo: "acme/api")

        _ = try await client.items(owner: "acme", repo: "api", kind: .issue, states: [.open])
        let fullBytes = server.bytesServed
        let cached = try await client.itemsByID((1...100).map { ("I_api_\($0)", "acme/api") })
        server.resetCounters()

        let result = try await SyncGitHubItemsUseCase(api: client)(
            repos: [("acme", "api")], kind: .issue, states: [.open], cached: ["acme/api": cached])

        XCTAssertEqual(result["acme/api"]?.items, cached, "nothing changed, so the cached copies stand")
        XCTAssertEqual(server.requests.count, 1, "the fingerprint page alone")
        XCTAssertLessThan(server.bytesServed * 20, fullBytes,
                          "fingerprints \(server.bytesServed) B vs full list \(fullBytes) B for 100 items")
        print("refresh of 100 unchanged issues: fingerprint \(server.bytesServed) B, full list \(fullBytes) B")
    }

    func testAChangedItemIsTheOnlyOneDownloaded() async throws {
        let client = makeClient()
        server.setItems((1...100).map { issue($0, in: "api") }, repo: "acme/api")
        let cached = try await client.itemsByID((1...100).map { ("I_api_\($0)", "acme/api") })
        var edited = (1...100).map { issue($0, in: "api") }
        edited[41].updatedAt = "2026-06-03T09:00:00Z"
        edited[41].title = "Edited on GitHub"
        server.setItems(edited, repo: "acme/api")
        server.resetCounters()

        let result = try await SyncGitHubItemsUseCase(api: client)(
            repos: [("acme", "api")], kind: .issue, states: [.open], cached: ["acme/api": cached])

        XCTAssertEqual(server.requests.count, 2, "fingerprints, then the one changed item")
        XCTAssertEqual(server.requests.last?.variables["ids"] as? [String], ["I_api_42"])
        XCTAssertEqual(result["acme/api"]?.items[41].title, "Edited on GitHub")
        XCTAssertEqual(result["acme/api"]?.items.count, 100)
    }

    func testAChangedItemTheByIDPassCannotFindIsDropped() async throws {
        let client = makeClient()
        server.setItems((1...3).map { issue($0, in: "api") }, repo: "acme/api")
        let cached = try await client.itemsByID((1...3).map { ("I_api_\($0)", "acme/api") })
        var edited = (1...3).map { issue($0, in: "api") }
        edited[1].updatedAt = "2026-06-03T09:00:00Z"
        server.setItems(edited, repo: "acme/api")
        server.hideFromNodes("I_api_2")

        let result = try await SyncGitHubItemsUseCase(api: client)(
            repos: [("acme", "api")], kind: .issue, states: [.open], cached: ["acme/api": cached])

        XCTAssertEqual(result["acme/api"]?.items.map(\.id), ["I_api_1", "I_api_3"],
                       "null for a changed id drops it; its outdated cached copy is not served")
    }

    // MARK: Helpers

    private func issue(_ number: Int, in repo: String, body: String = "") -> FakeGitHubGraphQL.Item {
        FakeGitHubGraphQL.Item(id: "I_\(repo)_\(number)", number: number, isPullRequest: false,
                               updatedAt: "2026-06-09T10:13:20Z", body: body)
    }

    private func pull(_ number: Int, in repo: String) -> FakeGitHubGraphQL.Item {
        FakeGitHubGraphQL.Item(id: "PR_\(repo)_\(number)", number: number, isPullRequest: true,
                               updatedAt: "2026-06-09T10:13:20Z", body: "")
    }

    private func makeClient(protocolClass: URLProtocol.Type = StubURLProtocol.self) -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolClass]
        return GitHubAPIClient(tokenStore: FixedTokenStore(), session: URLSession(configuration: config))
    }
}

private final class HeaderBox: @unchecked Sendable {
    var value: String?
}

private actor FixedTokenStore: GitHubTokenStore {
    func load() -> String? { "gho_test" }
    func save(_ token: String) {}
    func delete() {}
}
