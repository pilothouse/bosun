import XCTest
@testable import Domain

/// ⌃⌘T and the titlebar's right icon toggle the Owners sidebar itself: on from anything else (the
/// board included), off from Owners. The board stays reachable from Mission Control's options menu.
final class OwnersToggleTests: XCTestCase {

    func testOwnersTurnsOff() {
        XCTAssertEqual(MissionTrackerStyle.list.ownersToggled, .off)
    }

    func testOffTurnsOwnersOn() {
        XCTAssertEqual(MissionTrackerStyle.off.ownersToggled, .list)
    }

    func testTheBoardGivesWayToOwnersRatherThanComingBack() {
        XCTAssertEqual(MissionTrackerStyle.board.ownersToggled, .list)
    }
}
