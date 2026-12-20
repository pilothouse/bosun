import XCTest
@testable import Domain

/// Contract tests for `TerminalBusyPolicy.flipsWorking` (#154): Mission Control hears about a busy
/// change only when a session starts or stops working, not on every progress step.
final class TerminalBusyFlipTests: XCTestCase {

    func testStartingWorkIsAFlip() {
        XCTAssertTrue(TerminalBusyPolicy.flipsWorking(from: .idle, to: .indeterminate))
        XCTAssertTrue(TerminalBusyPolicy.flipsWorking(from: .idle, to: .determinate(5)))
    }

    func testFinishingWorkIsAFlip() {
        XCTAssertTrue(TerminalBusyPolicy.flipsWorking(from: .indeterminate, to: .idle))
        XCTAssertTrue(TerminalBusyPolicy.flipsWorking(from: .determinate(80), to: .idle))
    }

    func testAProgressStepIsNoFlip() {
        XCTAssertFalse(TerminalBusyPolicy.flipsWorking(from: .determinate(10), to: .determinate(11)))
        XCTAssertFalse(TerminalBusyPolicy.flipsWorking(from: .indeterminate, to: .determinate(40)))
        XCTAssertFalse(TerminalBusyPolicy.flipsWorking(from: .determinate(40), to: .indeterminate))
    }

    func testStayingIdleIsNoFlip() {
        XCTAssertFalse(TerminalBusyPolicy.flipsWorking(from: .idle, to: .idle))
    }
}
