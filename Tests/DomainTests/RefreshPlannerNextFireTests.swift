import XCTest
@testable import Domain

/// Contract tests for `RefreshPlanner.nextFireDate` (#160): the background-refresh timer sleeps until
/// the first applicable unit goes stale instead of waking every minute to find nothing due, and never
/// fires sooner than `tickCadence` after the last tick.
final class RefreshPlannerNextFireTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let interval: TimeInterval = 15 * 60
    private let both = RefreshPlanner.Unit.allCases

    func testItFiresWhenTheOldestUnitGoesStale() {
        let lastRefreshed: [RefreshPlanner.Unit: Date] = [.orgList: now.addingTimeInterval(-300),
                                                          .currentItems: now.addingTimeInterval(-120)]
        let fire = RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: lastRefreshed,
                                               applicable: both)
        XCTAssertEqual(fire, now.addingTimeInterval(interval - 300))
    }

    func testANeverRefreshedUnitFiresOneCadenceFromNow() {
        let fire = RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: [:], applicable: both)
        XCTAssertEqual(fire, now.addingTimeInterval(RefreshPlanner.tickCadence))
    }

    func testAnOverdueUnitStillWaitsOneCadence() {
        // A unit the last tick couldn't refresh (budget paused, a manual refresh running) is retried a
        // cadence later, not in a tight loop.
        let lastRefreshed: [RefreshPlanner.Unit: Date] = [.orgList: now.addingTimeInterval(-2 * interval)]
        let fire = RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: lastRefreshed,
                                               applicable: [.orgList])
        XCTAssertEqual(fire, now.addingTimeInterval(RefreshPlanner.tickCadence))
    }

    func testOnlyApplicableUnitsCount() {
        // `currentItems` was never refreshed but isn't applicable (no scope open): it must not pull the
        // fire forward.
        let lastRefreshed: [RefreshPlanner.Unit: Date] = [.orgList: now]
        let fire = RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: lastRefreshed,
                                               applicable: [.orgList])
        XCTAssertEqual(fire, now.addingTimeInterval(interval))
    }

    func testNothingApplicableNeverFires() {
        XCTAssertNil(RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: [:], applicable: []))
    }

    func testAtTheDefaultIntervalAWindowNeedsTwoFiresNotFifteen() {
        // Both units refreshed just now: the next fire is a whole interval away.
        let lastRefreshed: [RefreshPlanner.Unit: Date] = [.orgList: now, .currentItems: now]
        let fire = RefreshPlanner.nextFireDate(now: now, interval: interval, lastRefreshed: lastRefreshed,
                                               applicable: both)
        XCTAssertEqual(fire, now.addingTimeInterval(interval))
    }
}
