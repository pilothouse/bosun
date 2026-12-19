import AppKit
import Domain

/// One connection row of the rail's list.
struct RailRowModel: Equatable {
    /// "<section>/<connection id>". A favorited connection shows twice, in Favorites and in its folder,
    /// so views and drag state are keyed by this rather than by the connection id.
    let token: String
    let connection: Connection
    /// The folder the row sits in, where a move starts from (nil = Ungrouped or Favorites).
    let folderId: String?
    let sectionTag: String
}

/// One section header of the rail's list: Favorites, a user folder, or Ungrouped.
struct RailHeaderModel: Equatable {
    enum Kind: Equatable {
        case favorites
        case folder(id: String, name: String, collapsed: Bool)
        case ungrouped
    }
    let kind: Kind
    /// The number shown at the right: Favorites counts its shown rows, a folder and Ungrouped all
    /// their connections, whatever the search hides.
    let count: Int

    var key: String {
        switch kind {
        case .favorites: return "header/favorites"
        case let .folder(id, _, _): return Self.key(folderId: id)
        case .ungrouped: return "header/ungrouped"
        }
    }
    static func key(folderId: String) -> String { "header/\(folderId)" }
    var folderId: String? {
        if case let .folder(id, _, _) = kind { return id }
        return nil
    }
}

/// The rows of one section, as a drag needs them: they sit in consecutive list entries from
/// `firstEntryIndex`, one row height apart from `top`.
struct RailListSection {
    let tag: String
    let tokens: [String]
    let connectionIds: [String]
    let firstEntryIndex: Int
    let top: CGFloat
    let folderId: String?
    /// Favorites and the flat no-folders list only reorder; their rows never move between folders.
    let reorderOnly: Bool
}

/// Where a dragged row can be dropped to move it into a folder (`folderId`, nil = Ungrouped): the
/// section's header plus its rows.
struct RailDropBand {
    let folderId: String?
    let top: CGFloat
    let bottom: CGFloat
    let headerKey: String
}

/// The connection rail's list as data (#153): every header, row and hint, where it sits in the
/// scrolling document, and the sections and drop bands a drag works with. The rail builds views only
/// for the entries near its viewport (`RailLayout.visibleRange`) and reuses them as it scrolls, so the
/// list is rebuilt as values, never as views.
struct RailListModel {
    enum Entry {
        case header(RailHeaderModel)
        case row(RailRowModel)
        /// The card that says there are no connections yet, or none matching the search.
        case hint
    }

    /// The list's vertical rhythm, in points at the current zoom.
    struct Metrics {
        let rowHeight: CGFloat
        let headerHeight: CGFloat
        /// From a header's top to what follows it (the header plus its bottom padding).
        let headerAdvance: CGFloat
        /// Space after a section; with the next header's own top padding it makes the demo's 12pt.
        let sectionGap: CGFloat
        let topInset: CGFloat
        let hintGap: CGFloat
    }

    private(set) var entries: [Entry] = []
    /// One per entry, in document order.
    private(set) var spans: [RailLayout.Span] = []
    /// One per entry: a row's token or a header's key ("hint" for the hint).
    private(set) var keys: [String] = []
    private(set) var sections: [String: RailListSection] = [:]
    private(set) var dropBands: [RailDropBand] = []
    private(set) var contentHeight: CGFloat = 0
    private var indexByKey: [String: Int] = [:]

    func index(of key: String) -> Int? { indexByKey[key] }

    func row(_ token: String) -> RailRowModel? {
        guard let index = indexByKey[token], case let .row(model) = entries[index] else { return nil }
        return model
    }

    func header(_ key: String) -> RailHeaderModel? {
        guard let index = indexByKey[key], case let .header(model) = entries[index] else { return nil }
        return model
    }

    /// Lay out the rail's sections, each narrowed by `query` (`ConnectionSearch`): Favorites (only
    /// when it has a row to show), one header per user folder (empty or collapsed folders included,
    /// as drop targets), then Ungrouped — under a header alongside folders, a flat list without them.
    /// `hint(text, tappable)` makes the hint card for its text and returns the card's height; it is
    /// called at most once, when there are no connections at all or none match the query.
    static func build(sections: [ConnSection], query: String, collapsedFolderIds: Set<String>,
                      hasNoConnectionsOrFolders: Bool, metrics: Metrics,
                      hint: (_ text: String, _ tappable: Bool) -> CGFloat) -> RailListModel {
        var list = RailListModel()
        var y = metrics.topInset

        func placeHint(_ text: String, tappable: Bool) {
            let height = hint(text, tappable)
            list.append(.hint, key: "hint", top: y, height: height)
            y += height + metrics.hintGap
        }

        // The whole rail is empty: nothing at all to organize.
        if hasNoConnectionsOrFolders {
            placeHint("No connections yet. Press ⌘N to add an SSH remote or a local folder.", tappable: true)
            list.contentHeight = y
            return list
        }

        let hasFolders = sections.contains { if case .folder = $0.kind { return true }; return false }

        func header(_ model: RailHeaderModel) {
            list.append(.header(model), key: model.key, top: y, height: metrics.headerHeight)
            y += metrics.headerAdvance
        }

        // One section's rows. `folderId` is where a move starts from (nil = Ungrouped / Favorites);
        // `reorderOnly` keeps Favorites and the flat list from moving rows between folders.
        func rows(_ items: [Connection], folderId: String?, tag: String, reorderOnly: Bool) {
            guard !items.isEmpty else { return }
            let tokens = items.map { "\(tag)/\($0.id)" }
            list.sections[tag] = RailListSection(tag: tag, tokens: tokens, connectionIds: items.map(\.id),
                                                 firstEntryIndex: list.entries.count, top: y,
                                                 folderId: folderId, reorderOnly: reorderOnly)
            for (connection, token) in zip(items, tokens) {
                let model = RailRowModel(token: token, connection: connection, folderId: folderId, sectionTag: tag)
                list.append(.row(model), key: token, top: y, height: metrics.rowHeight)
                y += metrics.rowHeight
            }
        }

        var shownAnyRow = false
        for section in sections {
            let items = section.connections.filter {
                ConnectionSearch.matches(query: query, in: $0.name, $0.meta)
            }
            switch section.kind {
            case .favorites:
                guard !items.isEmpty else { continue }
                header(RailHeaderModel(kind: .favorites, count: items.count))
                rows(items, folderId: nil, tag: "fav", reorderOnly: true)
                y += metrics.sectionGap
                shownAnyRow = true

            case let .folder(id, name):
                let collapsed = collapsedFolderIds.contains(id)
                let bandTop = y
                let model = RailHeaderModel(kind: .folder(id: id, name: name, collapsed: collapsed),
                                            count: section.connections.count)
                header(model)
                if !collapsed {
                    rows(items, folderId: id, tag: id, reorderOnly: false)
                    shownAnyRow = shownAnyRow || !items.isEmpty
                }
                list.dropBands.append(RailDropBand(folderId: id, top: bandTop, bottom: y, headerKey: model.key))
                y += metrics.sectionGap

            case .ungrouped:
                if hasFolders {
                    let bandTop = y
                    let model = RailHeaderModel(kind: .ungrouped, count: section.connections.count)
                    header(model)
                    rows(items, folderId: nil, tag: "ung", reorderOnly: false)
                    list.dropBands.append(RailDropBand(folderId: nil, top: bandTop, bottom: y, headerKey: model.key))
                } else {
                    rows(items, folderId: nil, tag: "ung", reorderOnly: true)
                }
                y += metrics.sectionGap
                shownAnyRow = shownAnyRow || !items.isEmpty
            }
        }

        // A live query that matched nothing — distinct from the no-connections state above.
        let shown = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !shownAnyRow, !shown.isEmpty {
            placeHint("No connections match “\(shown)”.", tappable: false)
        }
        list.contentHeight = y
        return list
    }

    private mutating func append(_ entry: Entry, key: String, top: CGFloat, height: CGFloat) {
        indexByKey[key] = entries.count
        entries.append(entry)
        keys.append(key)
        spans.append(RailLayout.Span(top: Double(top), height: Double(height)))
    }
}
