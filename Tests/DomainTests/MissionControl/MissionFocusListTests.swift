import XCTest
@testable import Domain

/// Contract tests for `MissionFocusList` (#110): Focus view's session list keeps every visible session,
/// in display order, and marks the one in focus (the hero) as selected.
final class MissionFocusListTests: XCTestCase {
    private let a = MissionTile(id: "a", title: "api", activity: .idle)
    private let b = MissionTile(id: "b", title: "web", activity: .working)
    private let c = MissionTile(id: "c", title: "db", activity: .attention)

    func testTheHeroStaysInTheListAtItsPosition() {
        let rows = MissionFocusList.rows(visible: [a, b, c], hero: "b")
        XCTAssertEqual(rows.map(\.tile.id), ["a", "b", "c"])
    }

    func testOnlyTheHeroIsSelected() {
        let rows = MissionFocusList.rows(visible: [a, b, c], hero: "b")
        XCTAssertEqual(rows.map(\.selected), [false, true, false])
    }

    func testNoHeroSelectsNothing() {
        XCTAssertEqual(MissionFocusList.rows(visible: [a, b], hero: nil).map(\.selected), [false, false])
    }

    func testAHeroOutsideTheVisibleTilesSelectsNothing() {
        XCTAssertEqual(MissionFocusList.rows(visible: [a, b], hero: "zzz").map(\.selected), [false, false])
    }
}
