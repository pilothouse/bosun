import XCTest
@testable import Domain

/// Contract tests for `RepaintPacer` (#154): changes repaint at most once per interval — the first at
/// once, the rest folded into one at the end of the interval — and wait while nobody can see them.
final class RepaintPacerTests: XCTestCase {

    func testTheFirstChangeRepaintsAtOnce() {
        var pacer = RepaintPacer(interval: 0.25)
        XCTAssertEqual(pacer.changed(at: 10, seen: true), .now)
    }

    func testAChangeSoonAfterARepaintWaitsForTheRestOfTheInterval() {
        var pacer = RepaintPacer(interval: 0.25)
        pacer.repainted(at: 10)
        XCTAssertEqual(pacer.changed(at: 10.125, seen: true), .after(0.125))
    }

    func testFurtherChangesFoldIntoTheArmedRepaint() {
        var pacer = RepaintPacer(interval: 0.25)
        pacer.repainted(at: 10)
        _ = pacer.changed(at: 10.05, seen: true)
        XCTAssertEqual(pacer.changed(at: 10.1, seen: true), .wait)
        XCTAssertEqual(pacer.changed(at: 10.2, seen: true), .wait)
        XCTAssertTrue(pacer.timerFired(seen: true))
    }

    func testAChangeAfterTheIntervalRepaintsAtOnce() {
        var pacer = RepaintPacer(interval: 0.25)
        pacer.repainted(at: 10)
        XCTAssertEqual(pacer.changed(at: 10.3, seen: true), .now)
    }

    func testATimerWithNothingLeftDoesNothing() {
        var pacer = RepaintPacer(interval: 0.25)
        pacer.repainted(at: 10)
        _ = pacer.changed(at: 10.1, seen: true)
        pacer.repainted(at: 10.2)   // a repaint for another reason picked the change up
        XCTAssertFalse(pacer.timerFired(seen: true))
    }

    func testChangesNobodyCanSeeOnlyMarkItStale() {
        var pacer = RepaintPacer(interval: 0.25)
        XCTAssertEqual(pacer.changed(at: 10, seen: false), .wait)
        XCTAssertEqual(pacer.changed(at: 99, seen: false), .wait)
        XCTAssertTrue(pacer.isStale, "the next look repaints once")
    }

    func testATimerFiringOutOfViewLeavesTheChangeForTheNextLook() {
        var pacer = RepaintPacer(interval: 0.25)
        pacer.repainted(at: 10)
        _ = pacer.changed(at: 10.1, seen: true)
        XCTAssertFalse(pacer.timerFired(seen: false))
        XCTAssertTrue(pacer.isStale)
        XCTAssertEqual(pacer.changed(at: 12, seen: true), .now, "no timer is left armed")
    }

    func testARepaintSettlesEveryChange() {
        var pacer = RepaintPacer(interval: 0.25)
        _ = pacer.changed(at: 10, seen: false)
        pacer.repainted(at: 11)
        XCTAssertFalse(pacer.isStale)
    }
}
