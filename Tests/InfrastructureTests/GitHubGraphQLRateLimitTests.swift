import XCTest
import Application
import Domain
@testable import Infrastructure

/// GitHub reports a spent GraphQL budget as HTTP 200 with an `errors` entry of type `RATE_LIMITED`
/// (not as the REST 403), so the shared GraphQL transport must read it as `.rateLimited`; otherwise
/// the callers' rate-limit handling (the Owners refresh pause, the classic banner) never runs.
final class GitHubGraphQLRateLimitTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private let resetAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func respond(_ body: String, headers: [String: String] = [:]) {
        StubURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!,
             Data(body.utf8))
        }
    }

    private func budget(remaining: Int) -> [String: String] {
        ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "\(remaining)",
         "x-ratelimit-reset": "\(Int(resetAt.timeIntervalSince1970))"]
    }

    private let rateLimitedBody = #"""
    {"data":null,"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded for user ID 1."}]}
    """#

    func testRateLimitedErrorReadsAsRateLimitedWithTheReset() async {
        respond(rateLimitedBody, headers: budget(remaining: 0))
        await assertThrows(.rateLimited(resetAt: resetAt)) {
            _ = try await self.makeClient().search(.authoredIssues, after: nil)
        }
    }

    func testClassicGraphQLCallsReadItTheSameWay() async {
        respond(rateLimitedBody, headers: budget(remaining: 0))
        await assertThrows(.rateLimited(resetAt: resetAt)) {
            _ = try await self.makeClient().organizations()
        }
    }

    func testRateLimitedErrorWithoutHeadersStillReadsAsRateLimited() async {
        respond(rateLimitedBody)
        await assertThrows(.rateLimited(resetAt: nil)) {
            _ = try await self.makeClient().search(.authoredIssues, after: nil)
        }
    }

    func testAnyErrorWhileTheBudgetIsSpentReadsAsRateLimited() async {
        respond(#"{"data":null,"errors":[{"message":"Something went wrong"}]}"#, headers: budget(remaining: 0))
        await assertThrows(.rateLimited(resetAt: resetAt)) {
            _ = try await self.makeClient().search(.authoredIssues, after: nil)
        }
    }

    func testOtherErrorsKeepGitHubsMessage() async {
        respond(#"{"data":null,"errors":[{"type":"FORBIDDEN","message":"Resource not accessible"}]}"#,
                headers: budget(remaining: 4_000))
        await assertThrows(.graphQL("Resource not accessible")) {
            _ = try await self.makeClient().search(.authoredIssues, after: nil)
        }
    }

    func testAnAnswerThatSpentTheLastPointStillSucceeds() async throws {
        respond(#"""
        {"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}
        """#, headers: budget(remaining: 0))
        let page = try await makeClient().search(.authoredIssues, after: nil)
        XCTAssertEqual(page.items, [])
    }

    // MARK: Helpers

    private func assertThrows(_ expected: GitHubAPIError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: @escaping () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GitHubAPIError, expected, file: file, line: line)
        }
    }

    private func makeClient() -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return GitHubAPIClient(tokenStore: FakeTokenStore(), session: URLSession(configuration: config))
    }
}

private actor FakeTokenStore: GitHubTokenStore {
    func load() -> String? { "token" }
    func save(_ token: String) {}
    func delete() {}
}
