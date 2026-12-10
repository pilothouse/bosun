import XCTest
import Application
import Domain
@testable import Infrastructure

/// Exercises `GitHubAPIClient`'s `GitHubBranchLookup` conformance through a stubbed `URLSession`:
/// one GraphQL request per (repo, branch) carries the branch and each candidate number as variables,
/// and the response decodes into a `BranchLookup` — including GitHub's null alias for a missing
/// number and its null repository for one the token can't see.
final class GitHubBranchLookupTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testDecodesRepoDefaultBranchHeadPullRequestsAndNumberStates() async throws {
        StubURLProtocol.handler = { (self.ok($0), try fixture("branch-lookup")) }

        let lookup = try await makeClient().lookUpBranch(owner: "Acme-Corp", repo: "API-Gateway",
                                                         branch: "feat/x-482-7-999", numbers: [482, 7, 999])

        XCTAssertEqual(lookup, BranchLookup(
            repo: "acme-corp/api-gateway",
            defaultBranch: "main",
            headPullRequests: [BranchHeadPullRequest(number: 15, isCrossRepository: true),
                               BranchHeadPullRequest(number: 12, isCrossRepository: false)],
            isOpenByNumber: [482: true, 7: false]))
    }

    // The next two use a live github.com response, verbatim: asked for apple/swift-markdown, GitHub
    // answered for the repo's new home, and nulled the alias for a number that doesn't exist.

    func testTransferredRepoAnswersWithItsCurrentNameWithOwner() async throws {
        StubURLProtocol.handler = { (self.ok($0), try fixture("branch-lookup-transferred")) }

        let lookup = try await makeClient().lookUpBranch(owner: "apple", repo: "swift-markdown",
                                                         branch: "fix/261-tables", numbers: [261, 99999])

        XCTAssertEqual(lookup.repo, "swiftlang/swift-markdown",
                       "item keys must use the repo GitHub returned, not the one the remote URL named")
    }

    func testMissingNumberKeepsTheRestOfTheAnswer() async throws {
        // A null alias comes with a top-level `errors` entry; `data` is still the answer.
        StubURLProtocol.handler = { (self.ok($0), try fixture("branch-lookup-transferred")) }

        let lookup = try await makeClient().lookUpBranch(owner: "apple", repo: "swift-markdown",
                                                         branch: "fix/261-tables", numbers: [261, 99999])

        XCTAssertEqual(lookup, BranchLookup(
            repo: "swiftlang/swift-markdown",
            defaultBranch: "main",
            headPullRequests: [BranchHeadPullRequest(number: 261, isCrossRepository: false)],
            isOpenByNumber: [261: true]))
    }

    func testSendsOneQueryWithBranchAndNumbersAsVariables() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("branch-lookup"))
        }

        _ = try await makeClient().lookUpBranch(owner: "acme-corp", repo: "api-gateway",
                                                branch: "feat/x-482-7", numbers: [482, 7])

        let body = try XCTUnwrap(captured.value.flatMap(bodyData))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let variables = try XCTUnwrap(sent["variables"] as? [String: Any])
        XCTAssertEqual(variables["owner"] as? String, "acme-corp")
        XCTAssertEqual(variables["repo"] as? String, "api-gateway")
        XCTAssertEqual(variables["branch"] as? String, "feat/x-482-7")
        XCTAssertEqual(variables["n0"] as? Int, 482)
        XCTAssertEqual(variables["n1"] as? Int, 7)
        XCTAssertNil(variables["n2"])
        let query = try XCTUnwrap(sent["query"] as? String)
        XCTAssertTrue(query.contains("headRefName: $branch"))
        XCTAssertTrue(query.contains("i1: issueOrPullRequest(number: $n1)"))
        XCTAssertFalse(query.contains("i2:"), "one alias per number, no more")
    }

    func testBranchWithoutNumbersAsksNoItems() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), json(#"""
            {"data":{"repository":{"nameWithOwner":"acme-corp/api-gateway","defaultBranchRef":null,
             "pullRequests":{"nodes":[]}}}}
            """#))
        }

        let lookup = try await makeClient().lookUpBranch(owner: "acme-corp", repo: "api-gateway",
                                                         branch: "feat/x", numbers: [])

        XCTAssertEqual(lookup, BranchLookup(repo: "acme-corp/api-gateway", defaultBranch: nil,
                                            headPullRequests: [], isOpenByNumber: [:]))
        let body = try XCTUnwrap(captured.value.flatMap(bodyData))
        let query = try XCTUnwrap(String(data: body, encoding: .utf8))
        XCTAssertFalse(query.contains("issueOrPullRequest"))
    }

    func testRepositoryTheTokenCannotSeeIsNotFound() async throws {
        StubURLProtocol.handler = { (self.ok($0), json(#"""
        {"data":{"repository":null},
         "errors":[{"type":"NOT_FOUND",
                    "message":"Could not resolve to a Repository with the name 'acme-corp/secret'."}]}
        """#)) }

        do {
            _ = try await makeClient().lookUpBranch(owner: "acme-corp", repo: "secret", branch: "b", numbers: [])
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? GitHubAPIError, .notFound)
        }
    }

    // MARK: Helpers

    private func makeClient() -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return GitHubAPIClient(tokenStore: FakeTokenStore(), session: URLSession(configuration: config))
    }

    private func ok(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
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
