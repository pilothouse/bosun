import AppKit
import Application
import Domain

/// One Mission Control session as the Owners side reads it: tile title, activity, linked item key.
struct OwnersSession: Equatable {
    let id: UUID
    let title: String
    let activity: MissionTileActivity
    let itemKey: String?

    /// The session as a Domain link (nil while unlinked); a ringing session needs you.
    var link: OwnersSessionLink? {
        itemKey.map { OwnersSessionLink(sessionID: id.uuidString, itemKey: $0, needsYou: activity == .attention) }
    }
}

/// Mission Control's Owners side, kept apart from the view: builds the board from the store's items
/// (the last load with pending blocker edits laid over it) and the sessions' links (memoized per minute, since layout runs on every title tick), maps
/// it onto `OwnersSidebarModel` for the sidebar, and answers the tiles' emphasis and "blocked by" pill.
/// Holds the sidebar's session-only state: the filter chip and the folded owners.
@MainActor
final class MissionOwnersModel {
    var filter: OwnersFilter = .all
    /// Folded owners, by lowercased login.
    var collapsed: Set<String> = []
    /// The blocker picked in each item's "Add blocker" popup (target key → candidate key).
    var chosenBlocker: [String: String] = [:]

    private struct BoardInputs: Equatable {
        let items: [OwnerItem]
        let viewer: String
        let followed: [String]
        let sessions: [OwnersSessionLink]
        let minute: Int
    }
    private var memo: (inputs: BoardInputs, board: OwnersBoard)?

    // MARK: Board

    /// The followed owners in panel order — the visible orgs' logins, then the viewer's own — which is
    /// both the board's scope and the owners' tie-break order.
    private func followedOwners(_ store: Store, viewer: String) -> [String] {
        store.visibleOrgs.map(\.login).filter { !$0.isEmpty } + [viewer]
    }

    /// The board now, or nil until the viewer's login is known (whose move it is depends on it).
    func board(store: Store, sessions: [OwnersSession], now: Date = Date()) -> OwnersBoard? {
        guard let viewer = store.currentUser?.login else { return nil }
        let minute = Int(now.timeIntervalSince1970 / 60)
        let inputs = BoardInputs(items: store.ownersItems, viewer: viewer,
                                 followed: followedOwners(store, viewer: viewer),
                                 sessions: sessions.compactMap(\.link), minute: minute)
        if let memo, memo.inputs == inputs { return memo.board }
        let board = OwnersBoard(items: OwnersScope.filter(inputs.items, followedOwners: inputs.followed),
                                viewer: viewer, sessions: inputs.sessions,
                                now: Date(timeIntervalSince1970: TimeInterval(minute * 60)))
        memo = (inputs, board)
        return board
    }

    // MARK: Tiles and status bar

    func tileEmphasis(board: OwnersBoard, selectedKey: String?, sessions: [OwnersSession]) -> OwnersTileEmphasisMap {
        OwnersRelation.tileEmphasis(selected: selectedKey.flatMap(board.item), sessions: sessions.compactMap(\.link),
                                    board: board)
    }

    /// "blocked by #480" for a tile whose item is blocked, keys shortened for the item's own repo.
    func blockedLabel(itemKey: String?, board: OwnersBoard) -> String? {
        guard let itemKey, let item = board.item(itemKey) else { return nil }
        for pill in board.pills(for: itemKey) {
            if case .blockedBy = pill { return pill.label(inRepo: item.repo) }
        }
        return nil
    }

    /// The status bar's tail while the sidebar shows: " · 3 ready · 2 blocked · 1 waiting".
    func statusSuffix(board: OwnersBoard) -> String {
        let counts = board.counts
        return " · \(counts.ready) ready · \(counts.blocked) blocked · \(counts.waiting) waiting"
    }

    // MARK: Sidebar

    /// Everything the sidebar shows besides the board: the selection, the focused session's pin, the time.
    struct Context {
        let store: Store
        let sessions: [OwnersSession]
        let selectedKey: String?
        /// The item the focused session is pinned to, if any.
        let focusedPin: String?
        let hasFocusedPane: Bool
        /// Whether the panel offers blocker edits (a write path exists in this app mode).
        let canEditBlockers: Bool
        let now: Date
    }

    func sidebar(board: OwnersBoard?, _ c: Context) -> OwnersSidebarModel {
        let snapshot = c.store.ownersSnapshot
        let counts = board?.counts
        let chips = OwnersFilter.allCases.map {
            OwnersChipSpec(filter: $0, count: counts?.count(for: $0) ?? 0, active: $0 == filter)
        }
        let followed = board.map { followedOwners(c.store, viewer: $0.viewer) } ?? []
        let ownerCount = Set(followed.map { $0.lowercased() }).count
        func model(_ body: OwnersSidebarModel.Body, cards: [String] = []) -> OwnersSidebarModel {
            OwnersSidebarModel(ownerCount: ownerCount, chips: chips, body: body,
                               footer: footer(snapshot, now: c.now), cardKeys: cards, selectedKey: c.selectedKey)
        }
        guard c.store.authState == .signedIn else { return model(.message("Sign in to GitHub to see your owners")) }
        guard let board, snapshot.fetchedAt != nil else {
            if let failure = snapshot.failure {
                return model(.message("Couldn't load your items. " + GitHubDataController.message(for: failure)))
            }
            return model(.message("Loading your items…"))
        }
        guard !board.items.isEmpty else { return model(.message("Nothing open is yours right now.")) }
        let sections = OwnersLayout.sections(board, filter: filter, ownerOrder: followed)
        let rows = listRows(sections, board: board, c)
        let cards = rows.compactMap { row -> String? in
            if case .card(let card) = row { return card.key }
            return nil
        }
        guard !cards.isEmpty || filter == .all else {
            return model(.message("No items match \u{201C}\(filter.label.lowercased())\u{201D} right now."))
        }
        return model(.rows(rows), cards: cards)
    }

    private func footer(_ snapshot: OwnersSnapshot, now: Date) -> [OwnersFooterLine] {
        var lines = [OwnersFooterLine(text: "↑ ↓ move · blocked items sit under their blocker", isError: false)]
        guard let fetchedAt = snapshot.fetchedAt else { return lines }
        let age = OwnersAge.compact(now.timeIntervalSince(fetchedAt))
        if snapshot.failure != nil {
            lines.append(OwnersFooterLine(text: "Couldn't refresh · showing items from \(age) ago", isError: true))
        } else {
            let cap = MineSearch.pageSize * MineSearch.maxPages
            let truncated = snapshot.truncated.isEmpty ? "" : " · a search stopped at \(cap), so some may be missing"
            lines.append(OwnersFooterLine(text: "Updated \(age) ago" + truncated, isError: false))
        }
        return lines
    }

    // MARK: Rows

    private func listRows(_ sections: [OwnersSection], board: OwnersBoard, _ c: Context) -> [OwnersListRow] {
        let names = ownerNames(c.store, viewer: board.viewer)
        let selected = c.selectedKey.flatMap(board.item)
        var rows: [OwnersListRow] = []
        for (index, section) in sections.enumerated() {
            let owner = section.owner.lowercased()
            let expanded = !collapsed.contains(owner)
            let name = names[owner] ?? (section.owner, false)
            rows.append(.owner(OwnerRowSpec(owner: owner, name: name.name, isPersonal: name.personal,
                                            initials: Self.initials(name.name, personal: name.personal),
                                            tone: Self.tone(owner), counts: section.counts.summaryParts,
                                            ball: section.ball, expanded: expanded, isFirst: index == 0)))
            guard expanded else { continue }
            for group in section.groups {
                rows.append(.group(OwnersGroupSpec(owner: section.owner, repo: Self.repoName(group.repo),
                                                   openCount: group.openCount)))
                for row in group.rows {
                    switch row {
                    case .item(let key, let depth):
                        guard let item = board.item(key) else { continue }
                        rows.append(.card(card(item, depth: depth, repo: group.repo, board: board, selected: selected,
                                               sessions: c.sessions)))
                        if item.key == selected?.key {
                            rows.append(.detail(detail(item, depth: depth, repo: group.repo, board: board, c)))
                        }
                    case .ghost(let key, let host):
                        let text = "\(OwnersKeyFormat.short(key, inRepo: group.repo)) sits under "
                            + OwnersKeyFormat.short(host, inRepo: group.repo)
                        rows.append(.ghost(OwnersGhostSpec(key: key, text: text)))
                    }
                }
            }
        }
        return rows
    }

    private func card(_ item: OwnerItem, depth: Int, repo: String, board: OwnersBoard, selected: OwnerItem?,
                      sessions: [OwnersSession]) -> OwnersCardSpec {
        let linked = sessions.filter { $0.itemKey == item.key }
        return OwnersCardSpec(key: item.key, depth: depth, badge: Self.badge(item),
                              shortKey: OwnersKeyFormat.short(item.key, inRepo: repo),
                              pills: board.pills(for: item.key).map { Self.pill($0, inRepo: repo) },
                              title: item.title, isBlocked: board.status(item.key)?.state == .blocked,
                              sessions: linked.count, sessionNeedsYou: linked.contains { $0.activity == .attention },
                              selected: item.key == selected?.key,
                              related: selected.map { OwnersRelation.of(item.key, toSelected: $0, board: board) != nil } ?? false)
    }

    private func detail(_ item: OwnerItem, depth: Int, repo: String, board: OwnersBoard,
                        _ c: Context) -> OwnersDetailSpec {
        let explanation = OwnersExplanation.explain(item.key, board: board)
        let text = explanation?.text(inRepo: repo) ?? ""
        let short = { (key: String) in OwnersKeyFormat.short(key, inRepo: repo) }
        let own = c.sessions.filter { $0.itemKey == item.key }.map {
            OwnersSessionRowSpec(id: $0.id, activity: $0.activity, title: $0.title, label: "works on it")
        }
        let related = c.sessions.compactMap { session -> OwnersSessionRowSpec? in
            guard let key = session.itemKey, let relation = OwnersRelation.of(key, toSelected: item, board: board) else {
                return nil
            }
            return OwnersSessionRowSpec(id: session.id, activity: session.activity, title: session.title,
                                        label: "\(short(key)) · \(relation.label)")
        }
        let row = { (ref: OwnerItemRef, kind: GitHubItemKind) in self.relationRow(ref, kind: kind, repo: repo, board: board) }
        let subIssues = item.subIssues.map { summary -> OwnersSubIssuesSpec in
            let keys = board.subIssues(of: item.key)
            return OwnersSubIssuesSpec(done: summary.completed, total: summary.total, openOnBoard: keys.count,
                                       moreOnGitHub: board.openSubIssuesOffBoard(of: item.key),
                                       rows: keys.compactMap(board.item).map { relationRow($0, repo: repo, board: board) })
        }
        let pin = c.focusedPin == item.key ? "unpin focused session" : "pin focused session"
        let note = c.store.ownersEditNote.flatMap { note in
            note.itemKey == item.key ? OwnersFormNote(text: note.text, isError: note.isError) : nil
        }
        return OwnersDetailSpec(key: item.key, depth: depth, explanation: text,
                                strongPrefix: Self.strongPrefix(explanation, text: text),
                                ownSessions: own.count, sessions: own + related,
                                pinTitle: c.hasFocusedPane ? pin : nil,
                                blockedBy: item.isEpic ? nil : (board.status(item.key)?.openBlockers ?? []).map { row($0, .issue) },
                                blocks: item.isEpic ? nil : item.openBlocking.map { row($0, .issue) },
                                subIssues: item.isEpic ? subIssues : nil,
                                partOf: item.parent.map { row($0, .issue) },
                                linked: item.closes.map { row($0, item.closesKind) },
                                canEditBlockers: c.canEditBlockers,
                                editing: c.store.ownersPendingEdits.contains { $0.target.key == item.key },
                                blockerForm: c.canEditBlockers ? blockerForm(item, repo: repo, board: board) : nil,
                                note: note)
    }

    /// The "Add blocker" choices (`BlockerEditPolicy.candidates`, in board order) and the one picked,
    /// or nil when the item can't take a blocker. Loop-making candidates stay: adding one explains why not.
    private func blockerForm(_ item: OwnerItem, repo: String, board: OwnersBoard) -> OwnersBlockerFormSpec? {
        let keys = board.ranked(BlockerEditPolicy.candidates(for: item.key, in: board.items))
        guard let first = keys.first else { return nil }
        let options = keys.compactMap(board.item).map {
            OwnersBlockerOption(key: $0.key, text: OwnersKeyFormat.short($0.key, inRepo: repo) + "  " + $0.title)
        }
        let picked = chosenBlocker[item.key].flatMap { keys.contains($0) ? $0 : nil }
        return OwnersBlockerFormSpec(options: options, chosen: picked ?? first)
    }

    /// A related item: drawn from the board when it is there, else from the ref (with `kind` for its badge).
    private func relationRow(_ ref: OwnerItemRef, kind: GitHubItemKind, repo: String,
                             board: OwnersBoard) -> OwnersRelationRowSpec {
        if let item = board.item(ref.key) { return relationRow(item, repo: repo, board: board) }
        return OwnersRelationRowSpec(key: ref.key, badge: kind == .pullRequest ? .pullRequest : .issue,
                                     shortKey: OwnersKeyFormat.short(ref.key, inRepo: repo), title: ref.title,
                                     pill: ref.isOpen ? nil : OwnersPillSpec(text: "closed", style: .closed),
                                     onBoard: false)
    }

    private func relationRow(_ item: OwnerItem, repo: String, board: OwnersBoard) -> OwnersRelationRowSpec {
        OwnersRelationRowSpec(key: item.key, badge: Self.badge(item),
                              shortKey: OwnersKeyFormat.short(item.key, inRepo: repo), title: item.title,
                              pill: board.pills(for: item.key).first.map { Self.pill($0, inRepo: repo) }, onBoard: true)
    }

    // MARK: Presentation mapping

    /// Display name per lowercased owner login: the org's name, or the login for the viewer's own.
    private func ownerNames(_ store: Store, viewer: String) -> [String: (name: String, personal: Bool)] {
        var names: [String: (name: String, personal: Bool)] = [viewer.lowercased(): (viewer, true)]
        for org in store.visibleOrgs where !org.login.isEmpty && org.id != Org.personalID {
            names[org.login.lowercased()] = (org.name, false)
        }
        return names
    }

    static func badge(_ item: OwnerItem) -> OwnersBadgeKind {
        if item.isEpic { return .epic }
        return item.kind == .pullRequest ? .pullRequest : .issue
    }

    static func pill(_ pill: OwnersPill, inRepo repo: String) -> OwnersPillSpec {
        let style: OwnersPillStyle
        switch pill {
        case .blockedBy: style = .blocked
        case .yourMove: style = .yourMove
        case .waiting(_, let isStale): style = isStale ? .stale : .waiting
        case .epic: style = .epic
        case .draft: style = .draft
        case .ready: style = .ready
        case .frees: style = .frees
        }
        return OwnersPillSpec(text: pill.label(inRepo: repo), style: style)
    }

    /// How much of the sentence reads strong, in UTF-16 units (it becomes an `NSRange`): the "Yours:" /
    /// "harborworks's:" lead, or the "Held by …." sentence.
    private static func strongPrefix(_ explanation: OwnersExplanation?, text: String) -> Int {
        let ns = text as NSString
        switch explanation {
        case .yours?, .theirs?:
            let colon = ns.range(of: ":")
            return colon.location == NSNotFound ? 0 : colon.location + 1
        case .blocked?:
            let stop = ns.range(of: ". ")
            return stop.location == NSNotFound ? ns.length : stop.location + 1
        default:
            return 0
        }
    }

    /// "HW" for "Harbor Works", "LI" for "lighthouse"; the personal account's in lower case, as in the demo.
    private static func initials(_ name: String, personal: Bool) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        let letters = words.count >= 2 ? String(words[0].prefix(1) + words[1].prefix(1)) : String((words.first ?? "").prefix(2))
        return personal ? letters.lowercased() : letters.uppercased()
    }

    /// A stable palette index per login (scalar sum, not `hashValue`, which changes every launch).
    private static func tone(_ login: String) -> Int {
        login.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
    }

    private static func repoName(_ repo: String) -> String {
        repo.split(separator: "/").last.map(String.init) ?? repo
    }
}
