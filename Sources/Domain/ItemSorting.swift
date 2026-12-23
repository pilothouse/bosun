import Foundation

/// How the issue/PR list is sorted — the user's choice, persisted in `Preferences.sortField`. The
/// raw values are stable storage keys, *not* display labels (so a label change never invalidates a
/// stored value); the App layer maps them to UI glyphs. Mirrors the storage/display split of
/// `Preferences.groupBy` and `RepoOrderingMode`.
public enum ItemSortField: String, Sendable, Codable, CaseIterable {
    case date, number, title

    /// The field used until the user picks one — newest-first by date, the least surprising default.
    public static let `default`: ItemSortField = .date
}

/// Pure rule for the order issues/PRs take in the panel. Keeping the branching here — not in the
/// view or store — means the flat list and the grouped tree's siblings share one definition of
/// "what order", just like `RepoOrdering` does for the repo list. The function works on
/// `(date, number, title)` projections so Domain needn't know the App's presentation `Item` type;
/// the caller passes key paths, exactly as `RepoOrdering.order` does.
public enum ItemSorting {
    /// Order `items` by `field`. Title compares case-insensitively; date and number use their natural
    /// orderings. Every field breaks ties on `number` so the result is deterministic even though
    /// `sorted` isn't guaranteed stable. `ascending` reverses the natural ascending order.
    ///
    /// Each item's keys are read once, before sorting, rather than inside every comparison (#159): the
    /// comparisons are the same, so the order is too. Titles are held as `NSString`s so each localized
    /// comparison doesn't bridge two Swift strings again — that bridging was half of a title sort.
    public static func sort<T>(_ items: [T], by field: ItemSortField, ascending: Bool,
                               date: (T) -> Date, number: (T) -> Int, title: (T) -> String) -> [T] {
        let numbers = items.map(number)
        let order: [Int]
        switch field {
        case .date:
            let dates = items.map(date)
            order = items.indices.sorted {
                dates[$0] != dates[$1] ? dates[$0] < dates[$1] : numbers[$0] < numbers[$1]
            }
        case .number:
            order = items.indices.sorted { numbers[$0] < numbers[$1] }
        case .title:
            let titles = items.map { NSString(string: title($0)) }
            order = items.indices.sorted {
                let cmp = titles[$0].localizedCaseInsensitiveCompare(titles[$1] as String)
                return cmp != .orderedSame ? cmp == .orderedAscending : numbers[$0] < numbers[$1]
            }
        }
        let asc = order.map { items[$0] }
        return ascending ? asc : asc.reversed()
    }
}
