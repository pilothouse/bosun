import XCTest
import Application
import Domain
@testable import Infrastructure

/// The "By blocked-by" grouping reads `GitHubItem.blockedBy`, which the issue list fetches carry
/// (GraphQL `blockedBy`) instead of one REST `dependencies/blocked_by` call per item. These drive
/// the single-repo and batched issue lists through a stubbed `URLSession`: blockers arrive with the
/// page (one request), only same-repo numbers are kept, and a page without the field decodes to nil.
final class GitHubBlockedByListTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: Single-repo list

    func testIssueListCarriesSameRepoBlockersInOneRequest() async throws {
        let calls = RequestCounter()
        StubURLProtocol.handler = { request in
            calls.bump()
            return (ok(request), try fixture("issues-blocked-by"))
        }
        let list = try await makeClient().items(owner: "acme-corp", repo: "api-gateway",
                                                kind: .issue, states: [.open])

        XCTAssertEqual(calls.count, 1, "blockers ride the list page — no request per item")
        let byNumber = Dictionary(uniqueKeysWithValues: list.items.map { ($0.number, $0.blockedBy) })
        XCTAssertEqual(byNumber[482], [440, 441],
                       "the cross-repo blocker and the unreadable (null) one drop; the repo match ignores case")
    }

    func testIssueWithNoBlockersHasNilBlockedBy() async throws {
        StubURLProtocol.handler = { request in (ok(request), try fixture("issues-blocked-by")) }
        let list = try await makeClient().items(owner: "acme-corp", repo: "api-gateway",
                                                kind: .issue, states: [.open])
        let item = try XCTUnwrap(list.items.first { $0.number == 440 })
        XCTAssertNil(item.blockedBy, "an empty list maps to nil, like an older cache row")
    }

    func testIssueBlockedOnlyFromAnotherRepoHasNilBlockedBy() async throws {
        StubURLProtocol.handler = { request in (ok(request), try fixture("issues-blocked-by")) }
        let list = try await makeClient().items(owner: "acme-corp", repo: "api-gateway",
                                                kind: .issue, states: [.open])
        let item = try XCTUnwrap(list.items.first { $0.number == 441 })
        XCTAssertNil(item.blockedBy)
    }

    func testIssuePageWithoutTheFieldDecodesToNil() async throws {
        StubURLProtocol.handler = { request in (ok(request), try fixture("issues")) }
        let list = try await makeClient().items(owner: "acme-corp", repo: "api-gateway",
                                                kind: .issue, states: [.open])
        XCTAssertEqual(list.items.count, 2)
        XCTAssertEqual(list.items.map(\.blockedBy), [nil, nil])
    }

    // MARK: Batched org list

    func testBatchedIssuesKeepEachReposOwnBlockers() async throws {
        let calls = RequestCounter()
        StubURLProtocol.handler = { request in
            calls.bump()
            return (ok(request), Data(Self.batchBody.utf8))
        }
        let result = try await makeClient().batchItems(owner: "acme-corp", repos: ["api-gateway", "billing"],
                                                       kind: .issue, states: [.open])

        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(result.map { $0.items.map(\.blockedBy) }, [[[440]], [[3]]],
                       "each alias keeps the blockers in its own repo, not the sibling repo's")
    }

    private static let batchBody = """
    {"data":{
      "r0":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
        {"id":"I_gw_482","number":482,"title":"t","body":"","createdAt":"2026-06-20T08:00:00Z",
         "state":"OPEN","author":null,"labels":{"nodes":[]},
         "blockedBy":{"nodes":[
           {"number":440,"repository":{"nameWithOwner":"acme-corp/api-gateway"}},
           {"number":3,"repository":{"nameWithOwner":"acme-corp/billing"}}]}}]}},
      "r1":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
        {"id":"I_bill_7","number":7,"title":"t","body":"","createdAt":"2026-06-18T12:00:00Z",
         "state":"OPEN","author":null,"labels":{"nodes":[]},
         "blockedBy":{"nodes":[
           {"number":3,"repository":{"nameWithOwner":"acme-corp/billing"}},
           {"number":440,"repository":{"nameWithOwner":"acme-corp/api-gateway"}}]}}]}}
    }}
    """

    // MARK: Query documents

    func testIssueQueriesSelectBlockers() {
        XCTAssertTrue(GitHubGraphQLQueries.issues.contains(GitHubGraphQLQueries.blockedByField))
        XCTAssertTrue(GitHubGraphQLQueries.batchItems(repoCount: 2, kind: .issue)
            .contains(GitHubGraphQLQueries.blockedByField))
        XCTAssertTrue(GitHubGraphQLQueries.blockedByField.contains("repository { nameWithOwner }"),
                      "the repo is what the same-repo filter reads")
    }

    func testPullRequestQueriesDoNotSelectBlockers() {
        // `PullRequest` has no `blockedBy`; selecting it would fail the whole query.
        XCTAssertFalse(GitHubGraphQLQueries.pullRequests.contains("blockedBy"))
        XCTAssertFalse(GitHubGraphQLQueries.batchItems(repoCount: 2, kind: .pullRequest).contains("blockedBy"))
    }

    // MARK: Helpers

    private func makeClient() -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return GitHubAPIClient(tokenStore: FixedTokenStore(), session: URLSession(configuration: config))
    }
}

private func ok(_ request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
}

private func fixture(_ name: String) throws -> Data {
    let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

/// Counts the requests the stub answered; the handler runs on URLSession's loading thread.
private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

private actor FixedTokenStore: GitHubTokenStore {
    func load() -> String? { "token" }
    func save(_ token: String) {}
    func delete() {}
}
