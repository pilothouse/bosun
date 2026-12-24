import XCTest
@testable import Domain

/// Contract tests for when a disk-cache hit refreshes the file's last-access stamp (#160): the LRU only
/// needs day-level resolution, so a hit writes the stamp only once it is a day old.
final class AvatarCacheAccessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000_000)

    func testARecentlyStampedHitIsLeftAlone() {
        XCTAssertFalse(AvatarCacheEviction.shouldRefreshAccess(lastAccess: now.addingTimeInterval(-3600), now: now))
    }

    func testAHitStampedADayAgoIsRefreshed() {
        let dayOld = now.addingTimeInterval(-AvatarCacheEviction.accessResolution)
        XCTAssertTrue(AvatarCacheEviction.shouldRefreshAccess(lastAccess: dayOld, now: now))
    }

    func testAStampFromTheFutureIsRefreshed() {
        XCTAssertTrue(AvatarCacheEviction.shouldRefreshAccess(lastAccess: now.addingTimeInterval(3600), now: now))
    }

    func testTheResolutionIsADay() {
        XCTAssertEqual(AvatarCacheEviction.accessResolution, 24 * 60 * 60)
    }
}
