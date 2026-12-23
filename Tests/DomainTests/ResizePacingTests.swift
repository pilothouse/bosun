import XCTest
@testable import Domain

/// Contract tests for `ResizePacing` (#159): while a pane's width is dragged it re-lays its content at
/// most ten times a second, and less often when one layout is expensive, so re-layout never takes more
/// than a quarter of the main thread.
final class ResizePacingTests: XCTestCase {

    func testACheapLayoutRelaysTenTimesASecond() {
        XCTAssertEqual(ResizePacing.interval(lastLayoutDuration: 0.01), 0.1)
    }

    func testANeverMeasuredLayoutRelaysTenTimesASecond() {
        XCTAssertEqual(ResizePacing.interval(lastLayoutDuration: 0), 0.1)
    }

    func testAnExpensiveLayoutWaitsThreeTimesItsOwnCost() {
        XCTAssertEqual(ResizePacing.interval(lastLayoutDuration: 0.12), 0.36, accuracy: 1e-9)
    }

    func testTheGapKeepsLayoutUnderAQuarterOfEachLayoutAndGapCycle() {
        for duration in stride(from: 0.0, through: 1.0, by: 0.01) {
            let interval = ResizePacing.interval(lastLayoutDuration: duration)
            XCTAssertLessThanOrEqual(duration / (duration + interval), 0.25 + 1e-9, "layout \(duration) s")
        }
    }
}
