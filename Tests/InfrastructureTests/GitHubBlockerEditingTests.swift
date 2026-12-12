import XCTest
import Application
import Domain
@testable import Infrastructure

/// Exercises `GitHubAPIClient`'s `GitHubBlockerEditing` conformance through a stubbed `URLSession`:
/// each edit is one GraphQL mutation carrying both node ids, and GitHub refusing it surfaces as
/// `GitHubAPIError.graphQL` with GitHub's message. Never runs against live GitHub (these write).
final class GitHubBlockerEditingTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testAddSendsOneMutationWithBothIssueIDs() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), try fixture("add-blocked-by"))
        }

        try await makeClient().addBlockedBy(issueID: "I_atlas_api_468", blockingIssueID: "I_atlas_api_480")

        let sent = try sentBody(captured)
        let variables = try XCTUnwrap(sent["variables"] as? [String: Any])
        XCTAssertEqual(variables["issueId"] as? String, "I_atlas_api_468")
        XCTAssertEqual(variables["blockingIssueId"] as? String, "I_atlas_api_480")
        let query = try XCTUnwrap(sent["query"] as? String)
        XCTAssertTrue(query.hasPrefix("mutation"))
        XCTAssertTrue(query.contains("addBlockedBy(input: { issueId: $issueId, blockingIssueId: $blockingIssueId })"))
    }

    func testRemoveSendsTheRemoveMutation() async throws {
        let captured = RequestBox()
        StubURLProtocol.handler = { request in
            captured.value = request
            return (self.ok(request), json(#"""
            {"data":{"removeBlockedBy":{"issue":{"id":"I_atlas_api_468"},"blockingIssue":{"id":"I_atlas_api_1"}}}}
            """#))
        }

        try await makeClient().removeBlockedBy(issueID: "I_atlas_api_468", blockingIssueID: "I_atlas_api_1")

        let sent = try sentBody(captured)
        XCTAssertEqual((sent["variables"] as? [String: Any])?["blockingIssueId"] as? String, "I_atlas_api_1")
        let query = try XCTUnwrap(sent["query"] as? String)
        XCTAssertTrue(query.contains(
            "removeBlockedBy(input: { issueId: $issueId, blockingIssueId: $blockingIssueId })"))
        XCTAssertFalse(query.contains("addBlockedBy"))
    }

    func testGitHubRefusingTheEditThrowsItsMessage() async {
        StubURLProtocol.handler = { (self.ok($0), json(#"""
        {"data":{"addBlockedBy":null},
         "errors":[{"type":"UNPROCESSABLE","path":["addBlockedBy"],
                    "message":"Issue cannot be blocked by an issue it is already blocking"}]}
        """#)) }

        await assertThrows(.graphQL("Issue cannot be blocked by an issue it is already blocking")) {
            try await self.makeClient().addBlockedBy(issueID: "I_1", blockingIssueID: "I_2")
        }
    }

    func testMissingAccessThrowsGitHubsMessageEvenWithoutData() async {
        StubURLProtocol.handler = { (self.ok($0), json(#"""
        {"data":null,"errors":[{"type":"FORBIDDEN","message":"Resource not accessible by integration"}]}
        """#)) }

        await assertThrows(.graphQL("Resource not accessible by integration")) {
            try await self.makeClient().removeBlockedBy(issueID: "I_1", blockingIssueID: "I_2")
        }
    }

    func testExpiredTokenIsUnauthorized() async {
        StubURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: [:])!,
             json("{}"))
        }

        await assertThrows(.unauthorized) {
            try await self.makeClient().addBlockedBy(issueID: "I_1", blockingIssueID: "I_2")
        }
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
