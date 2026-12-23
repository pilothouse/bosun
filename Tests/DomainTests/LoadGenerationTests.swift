import XCTest
@testable import Domain

/// Contract tests for `LoadGeneration`, the rule that settles overlapping loads of one kind (the item
/// lists, the open item's detail): only the newest load may write its result, save it, and clear the
/// shared task handle. An older load of the same scope — a Refresh overtaken by a background tick —
/// is superseded just like one for another repo.
final class LoadGenerationTests: XCTestCase {
    func testTheOnlyLoadIsCurrent() {
        var loads = LoadGeneration()
        let ticket = loads.start()
        XCTAssertTrue(loads.isCurrent(ticket))
    }

    func testANewerLoadSupersedesAnOlderOne() {
        var loads = LoadGeneration()
        let older = loads.start()
        let newer = loads.start()
        XCTAssertFalse(loads.isCurrent(older), "the older load must not apply, save or clear the handle")
        XCTAssertTrue(loads.isCurrent(newer))
    }

    func testEveryLoadGetsItsOwnTicket() {
        var loads = LoadGeneration()
        let tickets = (0..<3).map { _ in loads.start() }
        XCTAssertEqual(Set(tickets).count, 3)
        XCTAssertEqual(tickets.filter(loads.isCurrent), [tickets[2]])
    }
}
