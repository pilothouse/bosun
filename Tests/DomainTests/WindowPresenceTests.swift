import XCTest
@testable import Domain

/// Contract tests for `WindowPresence` (#154, #155): the window is seen — repainted and animated — while
/// it is on screen and the displays are awake, whichever app is frontmost.
final class WindowPresenceTests: XCTestCase {

    func testAnOnScreenWindowOnAwakeDisplaysIsSeen() {
        XCTAssertTrue(WindowPresence(windowVisible: true, screensAwake: true).isSeen)
    }

    func testACoveredMinimizedOrHiddenWindowIsNotSeen() {
        XCTAssertFalse(WindowPresence(windowVisible: false, screensAwake: true).isSeen)
    }

    func testAWindowOnSleepingDisplaysIsNotSeen() {
        XCTAssertFalse(WindowPresence(windowVisible: true, screensAwake: false).isSeen)
    }

    func testNothingWaitsBeforeTheWindowReports() {
        XCTAssertTrue(WindowPresence.assumedVisible.isSeen)
    }
}
