import XCTest
@testable import Domain

/// `ItemSorting` computes each item's sort keys once (#159) instead of re-reading them inside every
/// comparison. These tests pin that the order is exactly the one the comparator-only implementation
/// produced — ties, equal titles in different case or Unicode form, extreme dates — and print how long
/// a sort takes at the item counts the issue measured.
final class ItemSortingEquivalenceTests: XCTestCase {

    private struct Fixture { let date: Date; let number: Int; let title: String }

    /// The comparator-only implementation `ItemSorting` had before #159, kept verbatim as the oracle.
    private static func referenceSort(_ items: [Fixture], by field: ItemSortField, ascending: Bool) -> [Fixture] {
        let asc: [Fixture]
        switch field {
        case .date:
            asc = items.sorted { $0.date != $1.date ? $0.date < $1.date : $0.number < $1.number }
        case .number:
            asc = items.sorted { $0.number < $1.number }
        case .title:
            asc = items.sorted {
                let cmp = $0.title.localizedCaseInsensitiveCompare($1.title)
                return cmp != .orderedSame ? cmp == .orderedAscending : $0.number < $1.number
            }
        }
        return ascending ? asc : asc.reversed()
    }

    private static func sort(_ items: [Fixture], by field: ItemSortField, ascending: Bool) -> [Fixture] {
        ItemSorting.sort(items, by: field, ascending: ascending, date: \.date, number: \.number, title: \.title)
    }

    /// Titles chosen to collide: case variants, composed vs decomposed accents, Turkish dotted and
    /// dotless i, ß vs ss, ligatures, emoji, CJK, digits that sort numerically or not, blanks.
    private static let titlePool = [
        "Fix crash", "fix crash", "FIX CRASH", "Fix  crash", "fix crash ", "Café", "Cafe\u{301}", "cafe",
        "CAFÉ", "İstanbul", "istanbul", "ıstanbul", "Straße", "STRASSE", "strasse", "ﬁle", "file",
        "🚀 launch", "launch 🚀", "👩‍💻 dev", "日本語", "中文", "Item 2", "Item 10", "item 1", "",
        " ", "a", "A", "Ä", "z", "Z", "_private", "-dash", "#123", "[WIP] thing", "Ünïcödé", "naïve"
    ]

    /// Includes the extremes and many exact repeats, so date ties fall back to the number.
    private static let datePool: [Date] = [
        .distantPast, .distantFuture, Date(timeIntervalSince1970: 0),
        Date(timeIntervalSince1970: 1_700_000_000), Date(timeIntervalSince1970: 1_700_000_000.5),
        Date(timeIntervalSince1970: 1_700_086_400), Date(timeIntervalSince1970: -1)
    ]

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    /// Numbers repeat (org scope mixes repos, so `#1` appears more than once) to exercise full ties.
    private static func randomItems(_ count: Int, seed: UInt64) -> [Fixture] {
        var rng = SeededGenerator(state: seed)
        return (0..<count).map { _ in
            Fixture(date: datePool.randomElement(using: &rng)!,
                    number: Int.random(in: 1...max(1, count / 3), using: &rng),
                    title: titlePool.randomElement(using: &rng)!)
        }
    }

    /// Two arrays of fixtures are the same order when every position holds the same item.
    private static func assertSameOrder(_ got: [Fixture], _ want: [Fixture], _ message: String,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let render = { (items: [Fixture]) in
            items.map { "\($0.number)|\($0.title)|\($0.date.timeIntervalSince1970)" }
        }
        XCTAssertEqual(render(got), render(want), message, file: file, line: line)
    }

    func testEveryFieldAndDirectionMatchesTheComparatorOnlyOrder() {
        for seed in UInt64(1)...40 {
            let items = Self.randomItems(Int(seed) * 7, seed: seed)
            for field in ItemSortField.allCases {
                for ascending in [true, false] {
                    Self.assertSameOrder(Self.sort(items, by: field, ascending: ascending),
                                         Self.referenceSort(items, by: field, ascending: ascending),
                                         "seed \(seed), \(field), ascending \(ascending)")
                }
            }
        }
    }

    func testFullTiesKeepTheComparatorOnlyOrder() {
        // Same title, same number, same date: only the sort's own handling of equal elements decides.
        let items = (0..<50).map { index in
            Fixture(date: Self.datePool[0], number: 1, title: index.isMultiple(of: 2) ? "dup" : "DUP")
        }
        for field in ItemSortField.allCases {
            Self.assertSameOrder(Self.sort(items, by: field, ascending: true),
                                 Self.referenceSort(items, by: field, ascending: true), "\(field)")
        }
    }

    // MARK: timing (printed for the issue's table; bounds are generous so a slow CI box never flakes)

    private static func realisticItems(_ count: Int) -> [Fixture] {
        var rng = SeededGenerator(state: 159)
        let words = ["Fix", "crash", "when", "opening", "settings", "Add", "support", "for", "dark", "mode",
                     "Refactor", "network", "layer", "Update", "dependencies", "Café", "naïve", "🚀", "CI"]
        return (0..<count).map { index in
            let title = (0..<Int.random(in: 3...10, using: &rng)).map { _ in words.randomElement(using: &rng)! }
                .joined(separator: " ")
            let seconds = 1_600_000_000 + Double(Int.random(in: 0...50_000_000, using: &rng))
            return Fixture(date: Date(timeIntervalSince1970: seconds), number: index + 1, title: title)
        }
    }

    private func measureSort(_ count: Int, _ field: ItemSortField, bound: TimeInterval) {
        let items = Self.realisticItems(count)
        let start = Date()
        let sorted = Self.sort(items, by: field, ascending: false)
        let elapsed = Date().timeIntervalSince(start)
        print("ItemSorting \(field) × \(count): \(String(format: "%.1f", elapsed * 1000)) ms")
        XCTAssertEqual(sorted.count, count)
        XCTAssertLessThan(elapsed, bound, "\(field) sort of \(count) items")
    }

    func testTitleSortTiming() {
        measureSort(5_000, .title, bound: 2)
        measureSort(45_000, .title, bound: 20)
    }

    func testDateSortTiming() {
        measureSort(5_000, .date, bound: 1)
        measureSort(45_000, .date, bound: 10)
    }
}
