import XCTest
@testable import Domain

/// Contract tests for `BackgroundRefreshPolicy` (#160): timed refreshes fetch only while someone could
/// look at the result — Bosun is the active app, or its window is on screen — with the displays awake
/// and a network to fetch over.
final class BackgroundRefreshPolicyTests: XCTestCase {
    private let seen = WindowPresence(windowVisible: true, screensAwake: true)
    private let covered = WindowPresence(windowVisible: false, screensAwake: true)
    private let asleep = WindowPresence(windowVisible: true, screensAwake: false)

    func testTheActiveAppFetches() {
        XCTAssertTrue(BackgroundRefreshPolicy.mayFetch(appActive: true, presence: covered, networkUp: true))
    }

    func testAVisibleWindowFetchesWhileAnotherAppIsActive() {
        XCTAssertTrue(BackgroundRefreshPolicy.mayFetch(appActive: false, presence: seen, networkUp: true))
    }

    func testAnInactiveAppWithItsWindowOutOfSightWaits() {
        XCTAssertFalse(BackgroundRefreshPolicy.mayFetch(appActive: false, presence: covered, networkUp: true))
    }

    func testSleepingDisplaysWaitEvenWhenTheAppIsActive() {
        XCTAssertFalse(BackgroundRefreshPolicy.mayFetch(appActive: true, presence: asleep, networkUp: true))
    }

    func testNoNetworkWaits() {
        XCTAssertFalse(BackgroundRefreshPolicy.mayFetch(appActive: true, presence: seen, networkUp: false))
    }
}
