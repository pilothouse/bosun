import XCTest
@testable import Domain

/// Contract tests for `RailLayout` and `RailDragSlots` (#153): which entries of the connection rail
/// a viewport needs as views, and where a dragged row may go within its section. Don't edit a contract
/// test to make an implementation pass; if the contract is wrong, flag it.
final class RailLayoutTests: XCTestCase {

    /// Ten 40pt entries stacked from y = 0, with no gaps: entry i spans [40i, 40i + 40).
    private let ten = (0..<10).map { RailLayout.Span(top: Double($0) * 40, height: 40) }

    // MARK: visibleRange

    func testNoEntriesGiveAnEmptyRange() {
        XCTAssertTrue(RailLayout.visibleRange(of: [], top: 0, bottom: 500, margin: 100).isEmpty)
    }

    func testEntriesInsideTheViewportAreVisible() {
        XCTAssertEqual(RailLayout.visibleRange(of: ten, top: 0, bottom: 120, margin: 0), 0..<3)
    }

    func testAnEntryCutByAnEdgeIsVisible() {
        XCTAssertEqual(RailLayout.visibleRange(of: ten, top: 50, bottom: 130, margin: 0), 1..<4)
    }

    func testAnEntryThatOnlyTouchesAnEdgeIsNotVisible() {
        // Entry 2 ends at 120 and entry 4 starts at 160: neither overlaps [120, 160).
        XCTAssertEqual(RailLayout.visibleRange(of: ten, top: 120, bottom: 160, margin: 0), 3..<4)
    }

    func testTheMarginWidensTheRangeOnBothSides() {
        XCTAssertEqual(RailLayout.visibleRange(of: ten, top: 160, bottom: 200, margin: 40), 3..<6)
    }

    func testTheRangeIsClampedToTheEntries() {
        XCTAssertEqual(RailLayout.visibleRange(of: ten, top: -500, bottom: 1_000, margin: 200), 0..<10)
    }

    func testAViewportPastTheEndShowsNothing() {
        XCTAssertTrue(RailLayout.visibleRange(of: ten, top: 600, bottom: 900, margin: 0).isEmpty)
    }

    func testGapsBetweenEntriesAreSkipped() {
        let spans = [RailLayout.Span(top: 0, height: 26), RailLayout.Span(top: 28, height: 44),
                     RailLayout.Span(top: 76, height: 26), RailLayout.Span(top: 104, height: 44)]
        XCTAssertEqual(RailLayout.visibleRange(of: spans, top: 72, bottom: 75, margin: 0), 2..<2,
                       "a viewport over a gap alone holds no entry")
        XCTAssertEqual(RailLayout.visibleRange(of: spans, top: 72, bottom: 80, margin: 0), 2..<3)
    }

    func testALongListFindsTheSameRangeAsAScan() {
        let spans = (0..<5_000).map { RailLayout.Span(top: Double($0) * 44 + 4, height: 44) }
        for top in stride(from: -100.0, through: 230_000, by: 7_919) {
            let bottom = top + 700
            let expected = spans.indices.filter { spans[$0].bottom > top - 300 && spans[$0].top < bottom + 300 }
            let range = RailLayout.visibleRange(of: spans, top: top, bottom: bottom, margin: 300)
            XCTAssertEqual(Array(range), expected, "viewport at \(top)")
        }
    }

    func testASpanEndsAtItsTopPlusItsHeight() {
        XCTAssertEqual(RailLayout.Span(top: 28, height: 44).bottom, 72)
    }

    // MARK: RailDragSlots

    /// A section of five 44pt rows starting at y = 100: slot i spans [100 + 44i, 144 + 44i).
    private let five = RailDragSlots(sectionTop: 100, rowHeight: 44, count: 5)

    func testSlotTopsFollowTheSectionTop() {
        XCTAssertEqual(five.top(ofSlot: 0), 100)
        XCTAssertEqual(five.top(ofSlot: 3), 232)
    }

    func testTheSectionCoversItsRowsWithBothEdgesIncluded() {
        XCTAssertTrue(five.contains(100))
        XCTAssertTrue(five.contains(320), "the bottom edge (100 + 5 × 44) still counts as inside")
        XCTAssertFalse(five.contains(99.5))
        XCTAssertFalse(five.contains(320.5))
    }

    func testTheDraggedTopIsClampedToTheFirstAndLastSlot() {
        XCTAssertEqual(five.clampedTop(40), 100)
        XCTAssertEqual(five.clampedTop(180), 180)
        XCTAssertEqual(five.clampedTop(400), 276)
    }

    func testARowSettlesInTheSlotItsMiddleIsOver() {
        XCTAssertEqual(five.slot(forRowTop: 100), 0)
        XCTAssertEqual(five.slot(forRowTop: 121), 0, "its middle (143) is still over slot 0")
        XCTAssertEqual(five.slot(forRowTop: 122), 1, "its middle (144) has reached slot 1")
        XCTAssertEqual(five.slot(forRowTop: 276), 4)
    }

    func testTheSlotIsClampedToTheSection() {
        XCTAssertEqual(five.slot(forRowTop: -500), 0)
        XCTAssertEqual(five.slot(forRowTop: 5_000), 4)
    }

    func testASingleRowSectionHasOneSlot() {
        let one = RailDragSlots(sectionTop: 10, rowHeight: 44, count: 1)
        XCTAssertEqual(one.clampedTop(200), 10)
        XCTAssertEqual(one.slot(forRowTop: 200), 0)
    }
}
