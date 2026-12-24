import XCTest
@testable import Domain

/// Contract tests for `Memo` (#159): one cached value, reused while its key stays equal and computed
/// again when the key changes, so a value can never outlive the inputs it was computed from.
final class MemoTests: XCTestCase {

    func testTheFirstReadComputes() {
        var memo = Memo<Int, String>()
        XCTAssertEqual(memo.value(for: 1) { "one" }, "one")
    }

    func testAnEqualKeyReusesTheValueWithoutComputing() {
        var memo = Memo<Int, String>()
        _ = memo.value(for: 1) { "one" }
        var computed = false
        let value = memo.value(for: 1) { computed = true; return "again" }
        XCTAssertEqual(value, "one")
        XCTAssertFalse(computed)
    }

    func testAChangedKeyComputesAgain() {
        var memo = Memo<Int, String>()
        _ = memo.value(for: 1) { "one" }
        XCTAssertEqual(memo.value(for: 2) { "two" }, "two")
    }

    func testOnlyTheLastKeyIsKept() {
        var memo = Memo<Int, String>()
        _ = memo.value(for: 1) { "one" }
        _ = memo.value(for: 2) { "two" }
        XCTAssertEqual(memo.value(for: 1) { "one, again" }, "one, again")
    }

    /// A key holding the caller's own array (not a copy of its contents) is checked without comparing
    /// elements while the array is unchanged, so keying a memo on a 45k-item list stays O(1) per read.
    func testAnUnchangedArrayKeyIsNotComparedElementByElement() {
        struct Key: Equatable { let items: [CountingElement]; let flag: Bool }
        let items = (0..<1000).map(CountingElement.init)
        var memo = Memo<Key, Int>()
        _ = memo.value(for: Key(items: items, flag: true)) { items.count }
        CountingElement.comparisons = 0
        _ = memo.value(for: Key(items: items, flag: true)) { -1 }
        XCTAssertEqual(CountingElement.comparisons, 0)
    }
}

private struct CountingElement: Equatable {
    nonisolated(unsafe) static var comparisons = 0
    let id: Int
    static func == (lhs: CountingElement, rhs: CountingElement) -> Bool {
        comparisons += 1
        return lhs.id == rhs.id
    }
}
