import XCTest
import Application
import Domain
@testable import Infrastructure

/// Every response's `x-ratelimit-*` headers are recorded in the client's budgets, under the budget
/// `x-ratelimit-resource` names, or under the budget the request's transport spends when the header
/// is missing. The REST and GraphQL readings must stay apart for the scheduler to check the right one.
final class GitHubRateLimitBudgetsTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testRESTAndGraphQLResponsesFillSeparateBudgets() async throws {
        StubURLProtocol.handler = { request in
            let isGraphQL = request.url?.path == "/graphql"
            let headers = isGraphQL ? Self.budget(remaining: 120, resource: "graphql")
                                    : Self.budget(remaining: 4_000, resource: "core")
            return (respond(request, headers: headers), Data((isGraphQL ? Self.emptyOrgs : Self.user).utf8))
        }
        let client = makeClient()

        _ = try await client.organizations()
        _ = try await client.currentUser()   // the REST call lands last
        let budgets = await client.rateLimitBudgets()

        XCTAssertEqual(budgets.snapshot(for: .graphql)?.remaining, 120)
        XCTAssertEqual(budgets.snapshot(for: .core)?.remaining, 4_000)
    }

    func testAnUnnamedResponseIsFiledUnderItsTransportsBudget() async throws {
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let (remaining, body): (Int, String) = path == "/graphql" ? (11, Self.emptyOrgs)
                : path == "/search/issues" ? (22, #"{"items":[]}"#) : (33, Self.user)
            return (respond(request, headers: Self.budget(remaining: remaining, resource: nil)), Data(body.utf8))
        }
        let client = makeClient()

        _ = try await client.organizations()
        _ = try await client.searchIssues(owner: "acme-corp", repo: "api-gateway", query: "crash")
        _ = try await client.currentUser()
        let budgets = await client.rateLimitBudgets()

        XCTAssertEqual(budgets.snapshot(for: .graphql)?.remaining, 11)
        XCTAssertEqual(budgets.snapshot(for: .search)?.remaining, 22)
        XCTAssertEqual(budgets.snapshot(for: .core)?.remaining, 33)
    }

    // MARK: Helpers

    private static let user = #"{"login":"octocat"}"#
    private static let emptyOrgs = """
    {"data":{"viewer":{"organizations":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}
    """

    private static func budget(remaining: Int, resource: String?) -> [String: String] {
        var headers = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "\(remaining)",
                       "x-ratelimit-reset": "1800000000"]
        headers["x-ratelimit-resource"] = resource
        return headers
    }

    private func makeClient() -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return GitHubAPIClient(tokenStore: CountingTokenStore(token: "gho_test"),
                               session: URLSession(configuration: config))
    }
}

private func respond(_ request: URLRequest, headers: [String: String]) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
}
