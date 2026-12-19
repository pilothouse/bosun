import XCTest
@testable import Domain

/// Contract tests for `TerminalSurfacePresence` (#148): the rules for what a terminal surface tells
/// its renderer. It is visible only when it sits in a window, isn't hidden (itself or through an
/// ancestor), and the window is on screen; it is focused only as the key window's first responder
/// while the app is active. Don't edit a contract test to make an implementation pass; if the
/// contract is wrong, flag it.
final class TerminalSurfacePresenceTests: XCTestCase {

    // MARK: isVisible

    func testAShownSurfaceInAnOnScreenWindowIsVisible() {
        XCTAssertTrue(TerminalSurfacePresence.isVisible(hasWindow: true, hidden: false, windowVisible: true))
    }

    func testASurfaceOutsideAnyWindowIsNotVisible() {
        XCTAssertFalse(TerminalSurfacePresence.isVisible(hasWindow: false, hidden: false, windowVisible: true))
    }

    func testAHiddenSurfaceIsNotVisible() {
        XCTAssertFalse(TerminalSurfacePresence.isVisible(hasWindow: true, hidden: true, windowVisible: true),
                       "an inactive tab or an off-page tile")
    }

    func testASurfaceInAnOccludedWindowIsNotVisible() {
        XCTAssertFalse(TerminalSurfacePresence.isVisible(hasWindow: true, hidden: false, windowVisible: false),
                       "the app is hidden, minimized, or its window is fully covered")
    }

    // MARK: isFocused

    func testTheKeyWindowsFirstResponderInAnActiveAppIsFocused() {
        XCTAssertTrue(TerminalSurfacePresence.isFocused(isKeyWindow: true, appActive: true, isFirstResponder: true))
    }

    func testASurfaceThatIsNotFirstResponderIsNotFocused() {
        XCTAssertFalse(TerminalSurfacePresence.isFocused(isKeyWindow: true, appActive: true, isFirstResponder: false),
                       "another pane or tile holds the keyboard")
    }

    func testAFirstResponderOfANonKeyWindowIsNotFocused() {
        XCTAssertFalse(TerminalSurfacePresence.isFocused(isKeyWindow: false, appActive: true, isFirstResponder: true))
    }

    func testAFirstResponderInAnInactiveAppIsNotFocused() {
        XCTAssertFalse(TerminalSurfacePresence.isFocused(isKeyWindow: true, appActive: false, isFirstResponder: true),
                       "the app is in the background")
    }
}

/// Contract tests for `PushGate` (#148): a value re-checked on every notification is pushed to its
/// consumer the first time and whenever it differs from the value last pushed — never twice in a row.
final class PushGateTests: XCTestCase {

    func testTheFirstValueIsPushed() {
        var gate = PushGate<Bool>()
        XCTAssertTrue(gate.shouldPush(false))
    }

    func testTheSameValueIsNotPushedAgain() {
        var gate = PushGate<Bool>()
        _ = gate.shouldPush(true)
        XCTAssertFalse(gate.shouldPush(true))
        XCTAssertFalse(gate.shouldPush(true))
    }

    func testAChangedValueIsPushed() {
        var gate = PushGate<Bool>()
        _ = gate.shouldPush(true)
        XCTAssertTrue(gate.shouldPush(false))
        XCTAssertTrue(gate.shouldPush(true))
    }

    func testValuesAreComparedWithTheLastOnePushed() {
        var gate = PushGate<UInt32>()
        _ = gate.shouldPush(1)
        _ = gate.shouldPush(2)
        XCTAssertTrue(gate.shouldPush(1), "back to an earlier value is still a change")
        XCTAssertFalse(gate.shouldPush(1))
    }
}
