import XCTest
@testable import Domain

/// Contract tests for `HeldRefresh` (#160): a timed refresh that comes due while the gate is closed is
/// held, not dropped, and runs the first time the gate is seen open again — whatever closed it, and
/// whether or not anyone saw it close. The GitHub auto-refresh and the Owners list both follow it.
final class HeldRefreshTests: XCTestCase {
    func testARefreshDueWhileTheGateIsOpenRunsAtOnce() {
        var hold = HeldRefresh()
        XCTAssertTrue(hold.comeDue(gateOpen: true))
        XCTAssertFalse(hold.isHeld)
    }

    func testARefreshDueWhileTheGateIsClosedIsHeld() {
        var hold = HeldRefresh()
        XCTAssertFalse(hold.comeDue(gateOpen: false))
        XCTAssertTrue(hold.isHeld)
    }

    /// The network dropped while the app was active: no one reported the close, the tick found it.
    /// The network coming back is the first time the gate is seen open: the held refresh runs then.
    func testAHeldRefreshRunsWhenTheGateIsNextSeenOpen() {
        var hold = HeldRefresh()
        _ = hold.comeDue(gateOpen: false)
        XCTAssertTrue(hold.gateOpened())
    }

    func testAHeldRefreshRunsOnce() {
        var hold = HeldRefresh()
        _ = hold.comeDue(gateOpen: false)
        _ = hold.gateOpened()
        XCTAssertFalse(hold.gateOpened())
    }

    /// The gate is announced every time it is seen open, including when it never closed.
    func testTheGateOpeningWithNothingHeldRunsNothing() {
        var hold = HeldRefresh()
        _ = hold.comeDue(gateOpen: true)
        XCTAssertFalse(hold.gateOpened())
    }

    func testARefreshStoppedForAnotherReasonIsNotRunWhenTheGateOpens() {
        var hold = HeldRefresh()
        _ = hold.comeDue(gateOpen: false)
        hold.drop()
        XCTAssertFalse(hold.gateOpened())
    }
}
