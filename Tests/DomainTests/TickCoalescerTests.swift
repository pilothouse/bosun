import XCTest
@testable import Domain

/// The wakeup → tick rule (#157): at most one tick waits on the main queue, and no wakeup is lost.
final class TickCoalescerTests: XCTestCase {
    func testFirstWakeupQueuesATick() {
        var gate = TickCoalescer()
        XCTAssertTrue(gate.wake())
    }

    func testWakeupWhileATickIsQueuedQueuesNothing() {
        // The queued tick drains every message sent before it runs.
        var gate = TickCoalescer()
        _ = gate.wake()
        XCTAssertFalse(gate.wake())
    }

    func testBurstOfWakeupsQueuesOneTick() {
        var gate = TickCoalescer()
        let queued = (0..<5000).filter { _ in gate.wake() }.count
        XCTAssertEqual(queued, 1)
    }

    func testWakeupDuringTheTickQueuesTheNextOne() {
        // The tick re-opens the gate before it drains: a message sent mid-drain must not be stranded.
        var gate = TickCoalescer()
        _ = gate.wake()
        gate.willTick()
        XCTAssertTrue(gate.wake())
    }

    func testTickWithoutWakeupLeavesTheGateOpen() {
        // A direct tick (a config push) runs outside the queue; the next wakeup still queues one.
        var gate = TickCoalescer()
        gate.willTick()
        XCTAssertTrue(gate.wake())
    }
}
