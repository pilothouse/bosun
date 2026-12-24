import XCTest
@testable import Domain

/// Contract tests for `AvatarFetchPolicy` (#160): GitHub avatars are asked for at the size they are
/// drawn, and a failed avatar is tried again after a while instead of never.
final class AvatarFetchPolicyTests: XCTestCase {

    // MARK: Size

    func testAGitHubAvatarIsAskedForAtTheGivenSize() throws {
        let url = try XCTUnwrap(URL(string: "https://avatars.githubusercontent.com/u/9919?v=4"))
        let sized = AvatarFetchPolicy.sized(url, pixels: 128)
        let query = URLComponents(url: sized, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(Set(query), [URLQueryItem(name: "v", value: "4"), URLQueryItem(name: "s", value: "128")])
        XCTAssertEqual(sized.host, "avatars.githubusercontent.com")
        XCTAssertEqual(sized.path, "/u/9919")
    }

    func testAnExistingSizeIsReplacedNotRepeated() throws {
        let url = try XCTUnwrap(URL(string: "https://avatars.githubusercontent.com/u/9919?s=460&v=4"))
        let query = URLComponents(url: AvatarFetchPolicy.sized(url, pixels: 128),
                                  resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.filter { $0.name == "s" }, [URLQueryItem(name: "s", value: "128")])
    }

    func testAnAvatarWithoutAQueryGetsASize() throws {
        let url = try XCTUnwrap(URL(string: "https://avatars.githubusercontent.com/in/15368"))
        XCTAssertEqual(AvatarFetchPolicy.sized(url, pixels: 128).absoluteString,
                       "https://avatars.githubusercontent.com/in/15368?s=128")
    }

    func testANumberedAvatarHostIsSizedToo() throws {
        let url = try XCTUnwrap(URL(string: "https://avatars3.githubusercontent.com/u/1?v=4"))
        XCTAssertTrue(AvatarFetchPolicy.sized(url, pixels: 128).absoluteString.contains("s=128"))
    }

    func testTheSizeIsAppendedToTheQueryAsItIs() throws {
        let url = try XCTUnwrap(URL(string: "https://avatars.githubusercontent.com/u/9919?v=4"))
        XCTAssertEqual(AvatarFetchPolicy.sized(url, pixels: 128).absoluteString,
                       "https://avatars.githubusercontent.com/u/9919?v=4&s=128")
    }

    /// Decoding and re-encoding the query would turn `%2B` into `+`, which a server reads as a space,
    /// breaking a signed or tokenised URL.
    func testAnEncodedQueryKeepsItsEncoding() throws {
        let url = try XCTUnwrap(URL(string: "https://avatars.githubusercontent.com/u/1?token=a%2Bb%3D&s=460&v=4"))
        XCTAssertEqual(AvatarFetchPolicy.sized(url, pixels: 128).absoluteString,
                       "https://avatars.githubusercontent.com/u/1?token=a%2Bb%3D&v=4&s=128")
    }

    func testAnImageOnAnotherHostIsLeftAlone() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/avatars/u/3?v=4"))
        XCTAssertEqual(AvatarFetchPolicy.sized(url, pixels: 128), url)
    }

    // MARK: Retry after a failure

    private let failedAt = Date(timeIntervalSince1970: 1_000_000)

    func testAFailedAvatarIsNotRetriedRightAway() {
        XCTAssertFalse(AvatarFetchPolicy.mayRetry(failedAt: failedAt, now: failedAt.addingTimeInterval(1)))
    }

    func testAFailedAvatarIsRetriedOnceTheDelayPassed() {
        let now = failedAt.addingTimeInterval(AvatarFetchPolicy.failureRetryDelay)
        XCTAssertTrue(AvatarFetchPolicy.mayRetry(failedAt: failedAt, now: now))
    }

    func testAClockThatWentBackwardsAllowsARetry() {
        XCTAssertTrue(AvatarFetchPolicy.mayRetry(failedAt: failedAt, now: failedAt.addingTimeInterval(-60)))
    }
}
