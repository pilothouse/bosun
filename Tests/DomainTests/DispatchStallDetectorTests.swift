import XCTest
@testable import Domain

/// Contract tests for `DispatchStallDetector`, `QuitWatchdog` and `StallReport`: a dispatch pool that
/// stops running work is reported once per stall and cleared when it recovers, quitting is forced after
/// a short delay, and stall reports get sortable names.
final class DispatchStallDetectorTests: XCTestCase {

    func testAPingServedInTimeIsHealthy() {
        var detector = DispatchStallDetector()
        detector.pingSent(at: 100)
        XCTAssertNil(detector.check(at: 105))
        XCTAssertNil(detector.pingServed())
        XCTAssertNil(detector.check(at: 200))
        XCTAssertFalse(detector.isStalled)
    }

    func testAPingLateByTheStallThresholdBeginsAStall() {
        var detector = DispatchStallDetector()
        detector.pingSent(at: 100)
        XCTAssertNil(detector.check(at: 100 + DispatchStallDetector.stallAfter - 1))
        XCTAssertEqual(detector.check(at: 100 + DispatchStallDetector.stallAfter), .began)
        XCTAssertTrue(detector.isStalled)
    }

    func testAStallIsReportedOnce() {
        var detector = DispatchStallDetector()
        detector.pingSent(at: 0)
        XCTAssertEqual(detector.check(at: 30), .began)
        XCTAssertNil(detector.check(at: 40))
        XCTAssertNil(detector.check(at: 500))
    }

    func testTheLatePingRunningEndsTheStall() {
        var detector = DispatchStallDetector()
        detector.pingSent(at: 0)
        _ = detector.check(at: 30)
        XCTAssertEqual(detector.pingServed(), .ended)
        XCTAssertFalse(detector.isStalled)
    }

    func testANewStallAfterRecoveryIsReportedAgain() {
        var detector = DispatchStallDetector()
        detector.pingSent(at: 0)
        _ = detector.check(at: 30)
        _ = detector.pingServed()
        detector.pingSent(at: 40)
        XCTAssertEqual(detector.check(at: 60), .began)
    }

    func testOnlyOnePingWaitsAtATime() {
        var detector = DispatchStallDetector()
        XCTAssertTrue(detector.needsPing)
        detector.pingSent(at: 0)
        XCTAssertFalse(detector.needsPing)
        detector.pingSent(at: 15)   // ignored: the first ping still waits, so lateness counts from 0
        XCTAssertEqual(detector.check(at: 20), .began)
    }

    func testQuitIsForcedSoonerWhenThePoolIsKnownToBeStalled() {
        XCTAssertEqual(QuitWatchdog.delay(poolStalled: false), 5)
        XCTAssertEqual(QuitWatchdog.delay(poolStalled: true), 1)
    }

    func testStallReportNamesSayWhatStalledAndSortByTime() {
        let utc = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 1_797_700_000)   // 2026-12-19 17:06:40 UTC
        XCTAssertEqual(StallReport.fileName(kind: .quit, date: date, timeZone: utc),
                       "Bosun-stall-quit-2026-12-19-170640.txt")
        XCTAssertEqual(StallReport.fileName(kind: .dispatch, date: date, timeZone: utc),
                       "Bosun-stall-dispatch-2026-12-19-170640.txt")
    }
}
