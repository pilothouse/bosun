import XCTest
@testable import Domain

/// Contract tests for when the Owners list refetches: every five minutes, never spending the last
/// of the rate-limit budget in the background, and a forced refresh only stopped by an empty budget.
final class OwnersRefreshPolicyTests: XCTestCase {
    private let now = OwnersClock.now

    private func budget(_ remaining: Int, resetsIn seconds: TimeInterval = 600) -> RateLimit {
        RateLimit(limit: 5_000, remaining: remaining, resetAt: now.addingTimeInterval(seconds))
    }

    func testNeverFetchedIsDue() {
        XCTAssertTrue(OwnersRefreshPolicy.isDue(now: now, fetchedAt: nil, force: false, rateLimit: nil))
    }

    func testFreshListIsNotDue() {
        let fetched = now.addingTimeInterval(-299)
        XCTAssertFalse(OwnersRefreshPolicy.isDue(now: now, fetchedAt: fetched, force: false, rateLimit: nil))
    }

    func testListIsDueAfterFiveMinutes() {
        let fetched = now.addingTimeInterval(-300)
        XCTAssertTrue(OwnersRefreshPolicy.isDue(now: now, fetchedAt: fetched, force: false, rateLimit: nil))
    }

    func testBackgroundRefreshWaitsWhileBudgetIsBelowTheSafetyFloor() {
        let low = budget(RefreshPlanner.safetyFloor - 1)
        XCTAssertFalse(OwnersRefreshPolicy.isDue(now: now, fetchedAt: nil, force: false, rateLimit: low))
    }

    func testBackgroundRefreshRunsAtTheSafetyFloor() {
        let enough = budget(RefreshPlanner.safetyFloor)
        XCTAssertTrue(OwnersRefreshPolicy.isDue(now: now, fetchedAt: nil, force: false, rateLimit: enough))
    }

    func testLowBudgetNoLongerBlocksOnceTheWindowReset() {
        let reset = budget(0, resetsIn: -1)
        XCTAssertTrue(OwnersRefreshPolicy.isDue(now: now, fetchedAt: nil, force: false, rateLimit: reset))
    }

    func testForcedRefreshIgnoresTheIntervalAndTheSafetyFloor() {
        let fetched = now.addingTimeInterval(-10)
        XCTAssertTrue(OwnersRefreshPolicy.isDue(now: now, fetchedAt: fetched, force: true, rateLimit: budget(5)))
    }

    func testForcedRefreshIsBlockedWhenTheBudgetIsSpent() {
        XCTAssertFalse(OwnersRefreshPolicy.isDue(now: now, fetchedAt: nil, force: true, rateLimit: budget(0)))
    }

    func testForcedRefreshRunsWhenTheSpentWindowHasReset() {
        let reset = budget(0, resetsIn: 0)
        XCTAssertTrue(OwnersRefreshPolicy.isDue(now: now, fetchedAt: nil, force: true, rateLimit: reset))
    }
}
