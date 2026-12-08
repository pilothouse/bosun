import XCTest
@testable import Domain

/// Contract tests for `ConnectionExitPolicy` (#109): which connection exits reconnect in place and
/// which show ghostty's "Process exited" screen as before.
final class ConnectionExitPolicyTests: XCTestCase {

    private func outcome(code: UInt32, runtimeMs: UInt64 = 60_000, autoReconnect: Bool = true,
                         retrying: Bool = false, networkUp: Bool = true) -> ConnectionExitOutcome {
        ConnectionExitPolicy.outcome(exitCode: code, runtimeMs: runtimeMs, autoReconnect: autoReconnect,
                                     retrying: retrying, networkUp: networkUp)
    }

    func testALostConnectionReconnects() {
        XCTAssertEqual(outcome(code: 255), .reconnect)
    }

    func testANormalExitShowsTheExitScreen() {
        XCTAssertEqual(outcome(code: 0), .showExited, "the user typed exit")
        XCTAssertEqual(outcome(code: 1), .showExited, "the remote command failed")
        XCTAssertEqual(outcome(code: 130), .showExited, "interrupted")
    }

    func testAFastFailureOnALiveNetworkShowsTheError() {
        // A bad host or rejected key fails within a second, network up: retrying would loop forever.
        XCTAssertEqual(outcome(code: 255, runtimeMs: 800), .showExited)
    }

    func testAFastFailureWhileRetryingKeepsRetrying() {
        XCTAssertEqual(outcome(code: 255, runtimeMs: 300, retrying: true), .reconnect,
                       "the host is still down: refused right away")
    }

    func testAFastFailureWhileOfflineReconnects() {
        XCTAssertEqual(outcome(code: 255, runtimeMs: 300, networkUp: false), .reconnect,
                       "a relaunch while offline: the restored tab fails at once")
    }

    func testTurnedOffShowsTheExitScreenAsBefore() {
        XCTAssertEqual(outcome(code: 255, autoReconnect: false), .showExited)
        XCTAssertEqual(outcome(code: 255, autoReconnect: false, retrying: true, networkUp: false), .showExited)
    }
}

/// Contract tests for `ReconnectBackoff` (#109): quick first retries, then a steady 30 s.
final class ReconnectBackoffTests: XCTestCase {
    func testDelaysGrowThenSettle() {
        XCTAssertEqual((0...5).map(ReconnectBackoff.delay(attempt:)), [1, 2, 5, 10, 30, 30])
        XCTAssertEqual(ReconnectBackoff.delay(attempt: 100), 30)
    }

    func testANegativeAttemptIsTheFirst() {
        XCTAssertEqual(ReconnectBackoff.delay(attempt: -1), 1)
    }
}
