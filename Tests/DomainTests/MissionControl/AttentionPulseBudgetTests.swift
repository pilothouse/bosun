import XCTest
@testable import Domain

/// Contract tests for `AttentionPulseBudget` (#155): a waiting tile's outline pulses for ten seconds of
/// being seen per wait, and time spent out of view (window covered or hidden, displays asleep) doesn't count.
final class AttentionPulseBudgetTests: XCTestCase {

    func testAFreshWaitPulsesForTenSeconds() {
        var budget = AttentionPulseBudget()
        XCTAssertEqual(budget.start(at: 100), 10)
    }

    func testAskingAgainWhileItRunsGivesWhatIsLeft() {
        var budget = AttentionPulseBudget()
        _ = budget.start(at: 100)
        XCTAssertEqual(budget.start(at: 103), 7)
    }

    func testOnceTenSecondsRanTheOutlineStaysSteady() {
        var budget = AttentionPulseBudget()
        _ = budget.start(at: 100)
        XCTAssertNil(budget.start(at: 111))
        XCTAssertNil(budget.start(at: 500), "a spent budget stays spent")
    }

    func testTimeWhilePausedIsNotSpent() {
        var budget = AttentionPulseBudget()
        _ = budget.start(at: 100)
        budget.pause(at: 104)
        XCTAssertEqual(budget.start(at: 900), 6, "four seconds ran before the window went out of view")
    }

    func testAWaitThatBeganOutOfViewStillPulsesWhenSeen() {
        var budget = AttentionPulseBudget()
        budget.pause(at: 50)
        XCTAssertEqual(budget.start(at: 3_600), 10)
    }

    func testPausingTwiceSpendsTheRunOnce() {
        var budget = AttentionPulseBudget()
        _ = budget.start(at: 0)
        budget.pause(at: 2)
        budget.pause(at: 8)
        XCTAssertEqual(budget.start(at: 20), 8)
    }
}
