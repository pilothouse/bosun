import XCTest
@testable import Domain

/// Contract tests for `MissionTileReorder`: dropping a tile moves its tab into the target's slot.
final class MissionTileReorderTests: XCTestCase {

    private func apply(_ order: [String], _ dragged: String, _ target: String) -> [String] {
        var tabs = TerminalTabs<String>()
        order.forEach { tabs.open($0) }
        if let move = MissionTileReorder.tabMove(tabOrder: tabs.ids, draggedTab: dragged, targetTab: target) {
            tabs.reorder(from: move.from, to: move.to)
        }
        return tabs.ids
    }

    func testDroppingLaterTakesTheTargetSlot() {
        XCTAssertEqual(apply(["a", "b", "c"], "a", "c"), ["b", "c", "a"])
    }

    func testDroppingEarlierLandsBeforeTheTarget() {
        XCTAssertEqual(apply(["a", "b", "c"], "c", "a"), ["c", "a", "b"])
    }

    func testDroppingOnAPaneOfTheSameTabMovesNothing() {
        XCTAssertNil(MissionTileReorder.tabMove(tabOrder: ["a", "b"], draggedTab: "a", targetTab: "a"))
    }

    func testUnknownTabMovesNothing() {
        XCTAssertNil(MissionTileReorder.tabMove(tabOrder: ["a", "b"], draggedTab: "z", targetTab: "a"))
    }

    // MARK: Move to a page (#111)

    /// Tabs A…F, one pane each, shown 4 per page: [A B C D | E F].
    private let six = ["A", "B", "C", "D", "E", "F"]

    private func move(_ tabOrder: [String], visible: [String], dragged: Int, page: Int, perPage: Int = 4) -> [String]? {
        guard let move = MissionTileReorder.tabMoveToPage(tabOrder: tabOrder, visibleTabs: visible,
                                                          draggedIndex: dragged, page: page, perPage: perPage)
        else { return nil }
        var tabs = tabOrder
        tabs.insert(tabs.remove(at: move.from), at: move.to)
        return tabs
    }

    func testMovingToALaterPageLandsAtItsEnd() {
        XCTAssertEqual(move(six, visible: six, dragged: 0, page: 1), ["B", "C", "D", "E", "F", "A"])
    }

    func testMovingToAnEarlierPageLandsInItsLastSlot() {
        XCTAssertEqual(move(six, visible: six, dragged: 5, page: 0), ["A", "B", "C", "F", "D", "E"])
    }

    func testMovingToTheFirstPageOfOneSlot() {
        XCTAssertEqual(move(six, visible: six, dragged: 3, page: 0, perPage: 1), ["D", "A", "B", "C", "E", "F"])
    }

    func testMovingToTheLastPartlyEmptyPageFillsItsFirstEmptySlot() {
        // [A B C D | E F _ _] → C goes to the end, right after F.
        XCTAssertEqual(move(six, visible: six, dragged: 2, page: 1), ["A", "B", "D", "E", "F", "C"])
    }

    func testAMoveThatChangesNothingIsNil() {
        XCTAssertNil(move(six, visible: six, dragged: 5, page: 1), "F already ends page 2")
    }

    func testASplitTabMovesWholeAndIsNeverSplitByTheDrop() {
        // Tab B has two panes: visible panes are A B B C D E (tabs), pages of 4: [A B B C | D E].
        let tabs = ["A", "B", "C", "D", "E"]
        let visible = ["A", "B", "B", "C", "D", "E"]
        XCTAssertEqual(move(tabs, visible: visible, dragged: 2, page: 1), ["A", "C", "D", "E", "B"],
                       "both of B's panes move together")
        // Three per page: the end of page 1 falls between B's two panes, so E lands before the whole tab
        // (it stays on page 1) instead of splitting it.
        XCTAssertEqual(move(tabs, visible: visible, dragged: 5, page: 0, perPage: 3), ["A", "E", "B", "C", "D"])
    }

    func testFilteredOutTabsKeepTheirPlace() {
        // X is hidden by a filter; the visible order is A B C D E.
        let tabs = ["A", "X", "B", "C", "D", "E"]
        XCTAssertEqual(move(tabs, visible: ["A", "B", "C", "D", "E"], dragged: 4, page: 0, perPage: 2),
                       ["A", "X", "E", "B", "C", "D"])
    }

    func testAnUnknownDraggedIndexIsNil() {
        XCTAssertNil(move(six, visible: six, dragged: 9, page: 0))
    }
}
