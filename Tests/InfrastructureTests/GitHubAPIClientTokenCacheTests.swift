import XCTest
import Application
import Domain
@testable import Infrastructure

/// The API client authorizes every request with `GitHubTokenStore.load()`. Behind a
/// `CachingTokenStore` that is one Keychain read per session instead of one per request, and a 401
/// drops the cached copy so the next request re-reads the Keychain.
final class GitHubAPIClientTokenCacheTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testUncachedStoreIsReadOnEveryRequest() async throws {
        // The baseline the cache removes: the client asks its store once per request.
        StubURLProtocol.handler = { request in (respond(request, 200), Self.user) }
        let keychain = CountingTokenStore(token: "gho_one")
        let client = makeClient(tokens: keychain)

        for _ in 0..<5 { _ = try await client.currentUser() }

        let loads = await keychain.loads
        XCTAssertEqual(loads, 5)
    }

    func testCachedStoreIsReadOnceForManyRequests() async throws {
        StubURLProtocol.handler = { request in (respond(request, 200), Self.user) }
        let keychain = CountingTokenStore(token: "gho_one")
        let client = makeClient(tokens: CachingTokenStore(backing: keychain))

        for _ in 0..<5 { _ = try await client.currentUser() }

        let loads = await keychain.loads
        XCTAssertEqual(loads, 1)
    }

    func test401MakesTheNextRequestReReadTheKeychain() async throws {
        let sent = HeaderLog()
        let statuses = StatusQueue([200, 401, 200])
        StubURLProtocol.handler = { request in
            sent.append(request.value(forHTTPHeaderField: "Authorization"))
            return (respond(request, statuses.next()), Self.user)
        }
        let keychain = CountingTokenStore(token: "gho_old")
        let client = makeClient(tokens: CachingTokenStore(backing: keychain))

        _ = try await client.currentUser()
        await keychain.replaceOutsideTheCache(with: "gho_new")   // e.g. another sign-in
        do {
            _ = try await client.currentUser()
            XCTFail("expected the 401 to surface")
        } catch let error as GitHubAPIError {
            XCTAssertEqual(error, .unauthorized)
        }
        _ = try await client.currentUser()

        XCTAssertEqual(sent.values, ["Bearer gho_old", "Bearer gho_old", "Bearer gho_new"])
        let loads = await keychain.loads
        XCTAssertEqual(loads, 2)
    }

    // MARK: Helpers

    private static let user = Data(#"{"login":"octocat"}"#.utf8)

    private func makeClient(tokens: GitHubTokenStore) -> GitHubAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return GitHubAPIClient(tokenStore: tokens, session: URLSession(configuration: config))
    }
}

private func respond(_ request: URLRequest, _ status: Int) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
}

/// The Authorization headers the stub saw, in order. The handler runs on URLSession's loading thread.
private final class HeaderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String?] = []
    func append(_ value: String?) { lock.lock(); log.append(value); lock.unlock() }
    var values: [String?] { lock.lock(); defer { lock.unlock() }; return log }
}

/// Hands out one scripted HTTP status per request.
private final class StatusQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [Int]
    init(_ statuses: [Int]) { self.statuses = statuses }
    func next() -> Int { lock.lock(); defer { lock.unlock() }; return statuses.isEmpty ? 200 : statuses.removeFirst() }
}
