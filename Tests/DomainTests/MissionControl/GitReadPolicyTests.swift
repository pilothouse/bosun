import XCTest
@testable import Domain

/// Contract tests for `GitReadPolicy`: how long a folder's origin (or "not a checkout") read from
/// git holds before git is asked again (#160). The branch has no lifetime: HEAD's file stamp says.
final class GitReadPolicyTests: XCTestCase {
    private let readAt = Date(timeIntervalSince1970: 1_000_000)

    func testAFreshReadHolds() {
        XCTAssertTrue(GitReadPolicy.isFresh(readAt: readAt, now: readAt.addingTimeInterval(1)))
    }

    func testAReadHoldsUntilJustBeforeItsLifetime() {
        let now = readAt.addingTimeInterval(GitReadPolicy.lifetime - 1)
        XCTAssertTrue(GitReadPolicy.isFresh(readAt: readAt, now: now))
    }

    func testAReadExpiresAtItsLifetime() {
        let now = readAt.addingTimeInterval(GitReadPolicy.lifetime)
        XCTAssertFalse(GitReadPolicy.isFresh(readAt: readAt, now: now))
    }

    func testAClockThatWentBackwardsReadsAsStale() {
        XCTAssertFalse(GitReadPolicy.isFresh(readAt: readAt, now: readAt.addingTimeInterval(-5)))
    }

    func testTheLifetimeIsAFewMinutes() {
        XCTAssertGreaterThanOrEqual(GitReadPolicy.lifetime, 60)
        XCTAssertLessThanOrEqual(GitReadPolicy.lifetime, 600)
    }
}
