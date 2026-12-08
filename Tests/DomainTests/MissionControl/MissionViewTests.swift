import XCTest
@testable import Domain

/// Contract tests for Mission Control's persisted choices: `MissionView`, `MissionLayoutPreset` and
/// `MissionTrackerStyle`. Raw values are storage keys and must not drift.
final class MissionViewTests: XCTestCase {

    func testStorageKeysAreStable() {
        XCTAssertEqual(MissionView.allCases.map(\.rawValue), ["grid", "focus"])
        XCTAssertEqual(MissionLayoutPreset.allCases.map(\.rawValue), ["auto", "1x1", "1x2", "2x1", "2x2", "3x2", "3x3",
                                                                "4x3", "5x3", "4x4", "4x5"])
        XCTAssertEqual(MissionTrackerStyle.allCases.map(\.rawValue), ["off", "list", "board"])
    }

    func testRetiredModeNamesFallBackToGrid() {
        for legacy in ["swarm", "wall", "board", "lanes", nil] {
            XCTAssertEqual(MissionView.stored(legacy), .grid)
        }
        XCTAssertEqual(MissionView.stored("focus"), .focus)
    }

    func testUnknownLayoutFallsBackToAuto() {
        XCTAssertEqual(MissionLayoutPreset.stored("16"), .auto)
        XCTAssertEqual(MissionLayoutPreset.stored("3x2"), .threeByTwo)
    }

    func testDensePresetsAreColumnsByRows() {
        XCTAssertEqual(MissionLayoutPreset.stored("4x3").shape.map { [$0.columns, $0.rows] }, [4, 3])
        XCTAssertEqual(MissionLayoutPreset.stored("5x3").shape.map { [$0.columns, $0.rows] }, [5, 3])
        XCTAssertEqual(MissionLayoutPreset.stored("4x4").shape.map { [$0.columns, $0.rows] }, [4, 4])
        XCTAssertEqual(MissionLayoutPreset.stored("4x5").shape.map { [$0.columns, $0.rows] }, [4, 5])
    }

    func testShortcutDigitsMapToViews() {
        XCTAssertEqual(MissionView.forShortcut(1), .grid)
        XCTAssertEqual(MissionView.forShortcut(2), .focus)
        XCTAssertNil(MissionView.forShortcut(3))
    }

    func testHeaderDoubleClickOpensFocusFromGrid() {
        XCTAssertEqual(MissionView.grid.afterHeaderDoubleClick, .focus)
    }

    func testHeaderDoubleClickReturnsToGridFromFocus() {
        XCTAssertEqual(MissionView.focus.afterHeaderDoubleClick, .grid)
    }

    func testFixedPresetsAreOrderedByTileCount() {
        let counts = MissionLayoutPreset.fixed.compactMap { $0.shape.map { $0.columns * $0.rows } }
        XCTAssertEqual(counts, [1, 2, 2, 4, 6, 9, 12, 15, 16, 20])
        XCTAssertNil(MissionLayoutPreset.auto.shape)
    }

    func testTrackerToggleRemembersTheLastVisibleStyle() {
        XCTAssertEqual(MissionTrackerStyle.board.toggled(lastVisible: .board), .off)
        XCTAssertEqual(MissionTrackerStyle.off.toggled(lastVisible: .board), .board)
        XCTAssertEqual(MissionTrackerStyle.off.toggled(lastVisible: .off), .list)
    }
}
