import XCTest
@testable import Domain

/// Contract tests for what a console tab draws in its status-dot slot (#94, #149): the dot, a spinner,
/// or a progress ring. The tab strip both draws from this rule and compares its result to decide
/// whether to rebuild, so the two can never disagree. Don't edit a contract test to make an
/// implementation pass; if the contract is wrong, flag it.
final class TerminalTabIndicatorTests: XCTestCase {
    func testSettingOffAlwaysShowsTheDot() {
        for state in [TerminalBusyState.idle, .indeterminate, .determinate(40)] {
            XCTAssertEqual(TerminalBusyPolicy.indicator(for: state, spinnerShown: true, enabled: false), .dot)
        }
    }

    func testIdleShowsTheDot() {
        XCTAssertEqual(TerminalBusyPolicy.indicator(for: .idle, spinnerShown: false, enabled: true), .dot)
    }

    func testIdleIgnoresAStaleShownFlag() {
        XCTAssertEqual(TerminalBusyPolicy.indicator(for: .idle, spinnerShown: true, enabled: true), .dot)
    }

    func testIndeterminateInsideTheDebounceShowsTheDot() {
        // A fast command (`ls`) flips busy for a few ms; it must not flash a spinner.
        XCTAssertEqual(TerminalBusyPolicy.indicator(for: .indeterminate, spinnerShown: false, enabled: true), .dot)
    }

    func testIndeterminatePastTheDebounceShowsTheSpinner() {
        XCTAssertEqual(TerminalBusyPolicy.indicator(for: .indeterminate, spinnerShown: true, enabled: true), .spinner)
    }

    func testDeterminateShowsItsRingAtOnce() {
        // An explicit percentage is a meaningful report, not flicker: no debounce.
        XCTAssertEqual(TerminalBusyPolicy.indicator(for: .determinate(40), spinnerShown: false, enabled: true),
                       .ring(percent: 40))
    }

    func testRingsWithDifferentPercentagesDiffer() {
        // The strip redraws when the percentage moves.
        XCTAssertNotEqual(TerminalBusyPolicy.indicator(for: .determinate(40), spinnerShown: false, enabled: true),
                          TerminalBusyPolicy.indicator(for: .determinate(41), spinnerShown: false, enabled: true))
    }
}
