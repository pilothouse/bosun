import XCTest
@testable import Domain

/// Contract tests for `WindowPresence` (#154, #155): the window is seen while it is on screen and the
/// displays are awake; it animates only while seen and the app is frontmost.
final class WindowPresenceTests: XCTestCase {

    private func presence(visible: Bool = true, awake: Bool = true, active: Bool = true) -> WindowPresence {
        WindowPresence(windowVisible: visible, screensAwake: awake, appActive: active)
    }

    func testAnOnScreenWindowOfTheFrontmostAppIsSeenAndAnimates() {
        XCTAssertTrue(presence().isSeen)
        XCTAssertTrue(presence().animates)
    }

    func testACoveredOrMinimizedWindowIsNotSeen() {
        XCTAssertFalse(presence(visible: false).isSeen)
        XCTAssertFalse(presence(visible: false).animates)
    }

    func testAWindowOnSleepingDisplaysIsNotSeen() {
        XCTAssertFalse(presence(awake: false).isSeen)
        XCTAssertFalse(presence(awake: false).animates)
    }

    func testABackgroundAppsWindowIsSeenButHoldsStill() {
        XCTAssertTrue(presence(active: false).isSeen, "its titles still repaint")
        XCTAssertFalse(presence(active: false).animates, "its spinners and pulses pause")
    }

    func testNothingWaitsBeforeTheWindowReports() {
        XCTAssertTrue(WindowPresence.assumedVisible.isSeen)
        XCTAssertTrue(WindowPresence.assumedVisible.animates)
    }
}
