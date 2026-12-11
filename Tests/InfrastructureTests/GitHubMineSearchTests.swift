import XCTest
import Application
import Domain
@testable import Infrastructure

/// Exercises `GitHubAPIClient`'s `GitHubMineSearch` conformance through a stubbed `URLSession`: a
/// search page sends the search's query, page size and cursor, and decodes issues and PRs into
/// `OwnerItem`s (refs, sub-issue summary, review state, CI rollup, bots, team requests), dropping
/// null nodes. Fixtures are synthetic, built from the demo's names.
final class GitHubMineSearchTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func ref(_ id: String, _ repo: String, _ number: Int, _ title: String, open: Bool = true) -> OwnerItemRef {
        OwnerItemRef(nodeID: id, repo: repo, number: number, title: title, isOpen: open)
    }

    private func firstPage() async throws -> MineSearchPage {
        StubURLProtocol.handler = { (self.ok($0), try fixture("mine-search-page1")) }
        return try await makeClient().search(.authoredIssues, after: nil)
    }

    // MARK: Search requests

    func testSendsTheSearchQueryPageSizeAndNoCursorFirst() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("mine-search-page1"))
        }
        _ = try await makeClient().search(.reviewRequests, after: nil)

        let sent = try sentBody(captured)
        let variables = try XCTUnwrap(sent["variables"] as? [String: Any])
        XCTAssertEqual(variables["q"] as? String, MineSearch.reviewRequests.query)
        XCTAssertEqual(variables["first"] as? Int, MineSearch.pageSize)
        XCTAssertTrue(variables["after"] is NSNull)
        let query = try XCTUnwrap(sent["query"] as? String)
        XCTAssertTrue(query.contains("search(query: $q, type: ISSUE, first: $first, after: $after)"))
        XCTAssertTrue(query.contains("rateLimit { cost limit remaining resetAt }"))
        XCTAssertEqual(captured.value?.value(forHTTPHeaderField: "GraphQL-Features"), "sub_issues",
                       "sub-issue fields need the preview header")
    }

    func testSendsTheCursorForTheNextPage() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("mine-search-page2"))
        }
        _ = try await makeClient().search(.authoredIssues, after: "Y3Vyc29yOjM=")

        let variables = try XCTUnwrap(try sentBody(captured)["variables"] as? [String: Any])
        XCTAssertEqual(variables["after"] as? String, "Y3Vyc29yOjM=")
    }

    // MARK: Page shape

    func testReadsPagingTotalBudgetAndCostAndDropsNullNodes() async throws {
        let page = try await firstPage()
        XCTAssertEqual(page.items.map(\.key), ["harborworks/atlas-api#468", "harborworks/atlas-api#482"])
        XCTAssertTrue(page.hasNextPage)
        XCTAssertEqual(page.endCursor, "Y3Vyc29yOjM=")
        XCTAssertEqual(page.total, 4)
        XCTAssertEqual(page.cost, 4)
        XCTAssertEqual(page.rateLimit, RateLimit(limit: 5_000, remaining: 4_812, resetAt: date("2026-12-11T13:00:00Z")))
    }

    func testReadsTheViewersLoginWithTheSearch() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("mine-search-page1"))
        }
        let page = try await makeClient().search(.authoredIssues, after: nil)
        XCTAssertEqual(page.viewer, "deckhand")
        let query = try XCTUnwrap(try sentBody(captured)["query"] as? String)
        XCTAssertTrue(query.contains("viewer { login }"))
    }

    func testAPageWithoutTheViewerHasNone() async throws {
        StubURLProtocol.handler = { (self.ok($0), json(#"""
        {"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}
        """#)) }
        let page = try await makeClient().search(.authoredIssues, after: nil)
        XCTAssertNil(page.viewer)
    }

    // MARK: Issues

    func testDecodesAnIssueWithItsBlockersAndClosingPullRequest() async throws {
        let issue = try await firstPage().items[0]
        XCTAssertEqual(issue.nodeID, "I_atlas_api_468")
        XCTAssertEqual(issue.repo, "harborworks/atlas-api")
        XCTAssertEqual(issue.number, 468)
        XCTAssertEqual(issue.kind, .issue)
        XCTAssertEqual(issue.title, "Stream logs instead of buffering")
        XCTAssertEqual(issue.url, URL(string: "https://github.com/harborworks/atlas-api/issues/468"))
        XCTAssertEqual(issue.createdAt, date("2026-12-01T09:00:00Z"))
        XCTAssertEqual(issue.updatedAt, date("2026-12-10T09:00:00Z"))
        XCTAssertEqual(issue.author, "deckhand")
        XCTAssertFalse(issue.authorIsBot)
        XCTAssertEqual(issue.blockedBy, [])
        XCTAssertEqual(issue.blocking, [
            ref("I_atlas_api_480", "harborworks/atlas-api", 480, "Worker OOMs on dispatch runs over ~50k lines"),
            ref("I_atlas_web_91", "harborworks/atlas-web", 91, "Show the dispatch log tail on the run page",
                open: false)
        ])
        XCTAssertEqual(issue.closes, [ref("PR_atlas_api_482", "harborworks/atlas-api", 482,
                                          "Stream large dispatch logs instead of buffering")])
        XCTAssertNil(issue.parent)
        XCTAssertFalse(issue.isEpic)
        XCTAssertEqual(issue.matches, [], "merge fills in which searches matched")
    }

    func testCommentsKeepBotsMarkedAndADeletedAuthorReadsAsGhost() async throws {
        let issue = try await firstPage().items[0]
        XCTAssertEqual(issue.recentComments, [
            OwnerComment(login: "mara-o", isBot: false, createdAt: date("2026-12-08T10:00:00Z")),
            OwnerComment(login: "github-actions", isBot: true, createdAt: date("2026-12-09T10:00:00Z")),
            OwnerComment(login: "ghost", isBot: false, createdAt: date("2026-12-09T11:00:00Z"))
        ])
    }

    func testDecodesParentAndSubIssueSummary() async throws {
        StubURLProtocol.handler = { (self.ok($0), try fixture("mine-search-page2")) }
        let items = try await makeClient().search(.authoredIssues, after: "Y3Vyc29yOjM=").items
        let child = try XCTUnwrap(items.first { $0.number == 308 })
        XCTAssertEqual(child.parent, ref("I_beacon_305", "lighthouse-labs/beacon", 305, "Offline mode"))
        XCTAssertEqual(child.blockedBy, [ref("I_beacon_312", "lighthouse-labs/beacon", 312,
                                             "Coalesce reconnect heartbeats")])
        let epic = try XCTUnwrap(items.first { $0.number == 305 })
        XCTAssertEqual(epic.subIssues, OwnerSubIssueSummary(completed: 2, total: 5))
        XCTAssertTrue(epic.isEpic)
        XCTAssertNil(epic.author, "a deleted account")
    }

    func testDecodesGitHubsOpenDependencyCounts() async throws {
        let first = try await firstPage().items
        XCTAssertEqual(first[0].openBlockedByCount, 0)
        XCTAssertEqual(first[0].openBlockingCount, 1, "open only: #91 is closed")
        XCTAssertNil(first[1].openBlockedByCount, "pull requests have no issue dependencies")

        StubURLProtocol.handler = { (self.ok($0), try fixture("mine-search-page2")) }
        let second = try await makeClient().search(.authoredIssues, after: "Y3Vyc29yOjM=").items
        let child = try XCTUnwrap(second.first { $0.number == 308 })
        XCTAssertEqual(child.blockedBy.count, 1)
        XCTAssertEqual(child.openBlockedByCount, 3, "more open blockers than the loaded list holds")
    }

    func testAsksForTheOpenDependencyCounts() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("mine-search-page1"))
        }
        _ = try await makeClient().search(.authoredIssues, after: nil)
        let query = try XCTUnwrap(try sentBody(captured)["query"] as? String)
        XCTAssertTrue(query.contains("issueDependenciesSummary { blockedBy blocking }"))
    }

    // MARK: Pull requests

    func testDecodesAPullRequestsReviewStateChecksAndClosedIssues() async throws {
        let pull = try await firstPage().items[1]
        XCTAssertEqual(pull.kind, .pullRequest)
        XCTAssertFalse(pull.isDraft)
        XCTAssertEqual(pull.reviewDecision, .changesRequested)
        XCTAssertEqual(pull.checks, .failing)
        XCTAssertEqual(pull.lastCommitAt, date("2026-12-11T08:15:00Z"))
        XCTAssertEqual(pull.requestedReviewers, ["dana-k", "core-reviewers"], "team requests read as the team slug")
        XCTAssertEqual(pull.closes, [ref("I_atlas_api_468", "harborworks/atlas-api", 468,
                                         "Stream logs instead of buffering")])
        XCTAssertEqual(pull.blockedBy, [])
        XCTAssertNil(pull.subIssues)
    }

    func testBotAuthorAndAPullRequestWithoutCommits() async throws {
        StubURLProtocol.handler = { (self.ok($0), try fixture("mine-search-page2")) }
        let items = try await makeClient().search(.authoredPRs, after: nil).items
        let bump = try XCTUnwrap(items.first { $0.number == 7 })
        XCTAssertTrue(bump.authorIsBot)
        XCTAssertTrue(bump.isDraft)
        XCTAssertNil(bump.reviewDecision)
        XCTAssertEqual(bump.checks, .noChecks)
        XCTAssertNil(bump.lastCommitAt)
    }

    func testCheckRollupMapping() async throws {
        let states: [String?] = ["SUCCESS", "FAILURE", "ERROR", "PENDING", "EXPECTED", nil]
        let nodes = states.enumerated().map { index, state in pullJSON(number: index + 1, rollup: state) }
        StubURLProtocol.handler = { (self.ok($0), json(#"{"data":{"nodes":["# + nodes.joined(separator: ",") + "]}}")) }

        let items = try await makeClient().items(ids: states.indices.map { "PR_\($0 + 1)" })

        XCTAssertEqual(items.map(\.checks), [.passing, .failing, .failing, .pending, .pending, .noChecks])
    }

    func testReviewDecisionMapping() async throws {
        let decisions: [String?] = ["APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED", nil]
        let nodes = decisions.enumerated().map { index, decision in pullJSON(number: index + 1, decision: decision) }
        StubURLProtocol.handler = { (self.ok($0), json(#"{"data":{"nodes":["# + nodes.joined(separator: ",") + "]}}")) }

        let items = try await makeClient().items(ids: decisions.indices.map { "PR_\($0 + 1)" })

        XCTAssertEqual(items.map(\.reviewDecision), [.approved, .changesRequested, .reviewRequired, nil])
    }

    // MARK: Items by id

    func testItemsByIdSendsTheIdsAndKeepsOnlyIssuesAndPullRequests() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("mine-nodes"))
        }
        let ids = ["PR_atlas_api_479", "I_gone", "R_atlas_api", "I_dotfiles_3"]

        let items = try await makeClient().items(ids: ids)

        XCTAssertEqual(items.map(\.key), ["harborworks/atlas-api#479", "deckhand/dotfiles#3"])
        XCTAssertEqual(items[0].requestedReviewers, ["deckhand"])
        XCTAssertEqual(items[0].reviewDecision, .reviewRequired)
        XCTAssertEqual(items[0].checks, .noChecks, "a commit without a rollup has no checks")
        XCTAssertEqual(items[0].recentComments.map(\.isBot), [true], "a [bot] login is a bot whatever its type")
        let sent = try sentBody(captured)
        XCTAssertEqual((sent["variables"] as? [String: Any])?["ids"] as? [String], ids)
        XCTAssertTrue((sent["query"] as? String)?.contains("nodes(ids: $ids)") == true)
    }

    func testItemsByIdAsksInChunksOfAHundred() async throws {
        let counter = RequestCounter()
        StubURLProtocol.handler = { request in
            counter.increment()
            return (self.ok(request), json(#"{"data":{"nodes":[]}}"#))
        }
        _ = try await makeClient().items(ids: (1...150).map { "I_\($0)" })
        XCTAssertEqual(counter.count, 2)
    }

    func testNoIdsSendsNothing() async throws {
        let counter = RequestCounter()
        StubURLProtocol.handler = { request in
            counter.increment()
            return (self.ok(request), json(#"{"data":{"nodes":[]}}"#))
        }
        let items = try await makeClient().items(ids: [])
        XCTAssertEqual(items, [])
        XCTAssertEqual(counter.count, 0)
    }

    // MARK: Helpers

    /// A minimal open PR node in harborworks/atlas-api with the given CI rollup and review decision.
    private func pullJSON(number: Int, rollup: String? = "SUCCESS", decision: String? = nil) -> String {
        let rollupJSON = rollup.map { #"{"state":"\#($0)"}"# } ?? "null"
        let decisionJSON = decision.map { #""\#($0)""# } ?? "null"
        return #"""
        {"__typename":"PullRequest","id":"PR_\#(number)","number":\#(number),"title":"PR \#(number)",
         "url":"https://github.com/harborworks/atlas-api/pull/\#(number)","state":"OPEN",
         "createdAt":"2026-12-01T09:00:00Z","updatedAt":"2026-12-02T09:00:00Z","isDraft":false,
         "reviewDecision":\#(decisionJSON),"repository":{"nameWithOwner":"harborworks/atlas-api"},
         "author":{"__typename":"User","login":"deckhand"},"comments":{"nodes":[]},
         "reviewRequests":{"nodes":[]},
         "commits":{"nodes":[{"commit":{"committedDate":"2026-12-02T08:00:00Z","statusCheckRollup":\#(rollupJSON)}}]},
         "closingIssuesReferences":{"nodes":[]}}
        """#
    }

    private func makeClient() -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return GitHubAPIClient(tokenStore: FakeTokenStore(), session: URLSession(configuration: config))
    }

    private func ok(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
    }

    private func sentBody(_ captured: RequestBox) throws -> [String: Any] {
        let body = try XCTUnwrap(captured.value.flatMap(bodyData))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    /// URLSession often moves `httpBody` into a stream before the `URLProtocol` sees it.
    private func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

private final class RequestBox: @unchecked Sendable {
    var value: URLRequest?
}

private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

private actor FakeTokenStore: GitHubTokenStore {
    func load() -> String? { "token" }
    func save(_ token: String) {}
    func delete() {}
}

private func fixture(_ name: String) throws -> Data {
    let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

private func json(_ string: String) -> Data { Data(string.utf8) }
