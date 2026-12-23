import AppKit
import Application
import Domain

/// Everything one Mission Control layout pass renders from, computed once per pass: the panes, their
/// Domain tiles and item links, the issues/PRs in scope, and which tiles pass the filters (in order).
struct MissionSnapshot {
    let panes: [TerminalSession]
    let tiles: [MissionTile]
    let links: [UUID: String]
    /// Why each linked pane is linked (pinned / branch / tab title), for the tile chip.
    let linkReasons: [UUID: SessionLinkReason]
    /// The item the focused session is pinned to, if any — the Owners detail then offers "unpin".
    let focusedPin: String?
    /// Each colored pane's connection color (#102); uncolored and local panes are absent.
    let colors: [UUID: ConnectionColor]
    let items: [Item]
    let visible: [MissionTile]
    /// "Highlight activity" (#103): tiles and cards show working / done / quiet emphasis.
    let highlightActivity: Bool
    /// Highlight "needs you" (#112): waiting tiles and cards get an amber outline.
    let highlightAttention: Bool

    var visibleIds: [UUID] { visible.compactMap { UUID(uuidString: $0.id) } }
}

/// The Mission Control layout: open terminal panes as live tiles, in one of two views — **Grid** (one
/// page of tiles that exactly fills the area, in the chosen layout preset) or **Focus** (one large live
/// tile beside a list of session cards) — with the Owners sidebar (the viewer's issues/PRs by owner, on
/// the right, full height) or the issue/PR board along the bottom. It shows while
/// `store.workspaceLayout == .missionControl`; the dock lends it the terminal surfaces.
///
/// Design rules (docs/plans/…-mission-control-v3.md):
/// - The grid never scrolls; extra sessions go to further pages. Pages swap same-size tiles, so a flip
///   doesn't resize (reflow) terminals; off-page tiles are parked hidden at their last size.
/// - The page is *derived from keyboard focus*: it's always the page holding the active pane. Flipping
///   a page moves focus to that page's first tile, so the two can never disagree.
/// - Every region diffs its own inputs and rebuilds only when they change.
/// - The focused tile is never hidden; if it's filtered out, focus moves to the first visible tile.
final class MissionControlView: FlippedView {
    let store: Store
    private let terminal: TerminalContainerView
    private let data: GitHubDataController

    /// Session-only view state (not persisted).
    private var filter: MissionFilter = .all { didSet { needsLayout = true } }
    private var repoKey: String? { didSet { needsLayout = true } }
    /// Pins made with "attach focused session" (pane id → item key); they win over branch and title
    /// links. Unpinning a pane lets it follow its branch again.
    private var manualLinks: [UUID: String] = [:]
    /// The store's lists the links were last prepared from, the classic items in scope, and the
    /// catalog every pane links against — rebuilt only when those lists change (#154).
    private var linkSources: LinkSources?
    private var linkItems: [Item] = []
    private var linkCatalog = SessionLinkCatalog(items: [], fallback: [])
    /// Each pane's link and what it was resolved from; reused while neither changed.
    private var paneLinks: [UUID: (key: PaneLinkKey, link: SessionLink?)] = [:]
    /// The item selected in the Owners sidebar or on the board (item key `owner/name#n`).
    private var selectedItemKey: String?
    /// The Owners board, filter and folds; the board as of the last layout, for the sidebar's callbacks.
    private let ownersModel = MissionOwnersModel()
    private var ownersBoard: OwnersBoard?
    /// A card to scroll into view on the next sidebar update (picked from a tile or the keyboard).
    private var pendingReveal: String?
    /// The pane that had focus on the last layout (`.none` before the first): a change selects its item.
    private var lastFocusedPane: UUID?? = .none
    /// The Owners failure last flashed in the status bar, so each new one shows once.
    private var lastFlashedFailure: GitHubAPIError?
    /// The blocker-edit note last flashed (`OwnersEditNote.id`).
    private var lastFlashedNote = 0
    /// Ticks once a minute while the Owners sidebar shows and the window is seen (`keepOwnersClock`).
    private var ownersClock: Timer?
    /// Whether anyone can see the window (#154, #155), from `BosunView`'s `WindowPresenceMonitor`.
    private var presence = WindowPresence.assumedVisible
    /// Session changes (a title tick, a bell, a busy flip, a link, an agent label) lay out at most four
    /// times a second, and not at all while nobody can see the window (#154).
    private var sessionPacer = RepaintPacer(interval: 0.25)
    /// The panes, and the pane with the keyboard, as of the last layout: a change to either lays out
    /// at once, unpaced.
    private var laidOutPanes: [UUID] = []
    private var laidOutActivePane: UUID?
    /// Makes a blocker edit (action, blocker key, target key); set by `BosunView` when this app mode
    /// can write. Nil hides the panel's blocker controls.
    var onBlockerEdit: ((BlockerEdit.Action, String, String) -> Void)?

    private var tiles: [UUID: MissionTileView] = [:]
    /// Placeholders for a page's empty slots (pooled; "New session" on click).
    private var emptySlots: [MissionEmptySlotView] = []
    /// Visible tiles in display order, and the page size, from the last layout.
    private var visibleOrder: [UUID] = []
    /// The tiles the last layout put on screen: the page shown, or the Focus hero (#156).
    private var tilesOnScreen: Set<UUID> = []
    private var perPage = 1
    /// The page shown last, used while focus sits outside the visible tiles.
    private var lastPage = 0
    /// What `auto` resolved to on the last layout — the starting point for More / Fewer Tiles.
    private var resolvedPreset: MissionLayoutPreset = .twoByTwo

    /// The tile being dragged to reorder: its pane, and where in the tile the cursor grabbed it.
    private var drag: (pane: UUID, grab: NSPoint)?
    private var dropTarget: UUID?
    /// Spring-loaded page flip while a drag hovers a pager arrow: the pending flip and its direction.
    private var springFlip: DispatchWorkItem?
    private var springDirection: Int?
    /// The page chip the dragged tile is over (#111), and its pending flip to that page.
    private var dropPage: Int?
    private var chipFlip: DispatchWorkItem?
    /// The empty slot the dragged tile is over (#111): a drop there moves it to the end.
    private weak var dropSlot: MissionEmptySlotView?

    private let bar = MissionBarView()
    private let grid = MissionGridView()
    private let cards = MissionFocusCardsView()
    private let board = MissionBoardView()
    private let owners = OwnersSidebarView()
    private let status = MissionStatusView()

    init(store: Store, terminal: TerminalContainerView, data: GitHubDataController) {
        self.store = store
        self.terminal = terminal
        self.data = data
        super.init(frame: .zero)
        wantsLayer = true
        [grid, cards, board, owners, bar, status].forEach(addSubview)
        wireRegions()
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply() { needsLayout = true }

    /// Whether the pane's tile is on screen: on the page shown (or the Focus hero) and passing the filters.
    /// Off-page tiles are polled for Claude Code activity no faster than idle ones (#156).
    func showsTile(_ pane: UUID) -> Bool { tilesOnScreen.contains(pane) }

    /// A terminal session changed (`TerminalContainerView.onSessionsChanged` / `onActiveTitleChange`).
    /// A pane that opened or closed, or the keyboard moving to another pane, lays out at once — a
    /// closed pane's tile must go and the focus ring follows the keyboard. Anything else (titles,
    /// bells, busy flips, links, agent labels) is paced by `sessionPacer`: the first at once, then at
    /// most one pass per quarter second picking up everything meanwhile; out of view it waits for the
    /// window's return, which lays out in full (`presenceChanged`).
    func sessionsChanged() {
        guard terminal.lendingSurfaces else { return }   // the switch into Mission Control lays out in full
        if terminal.activePaneId != laidOutActivePane || terminal.missionPanes.map(\.id) != laidOutPanes {
            needsLayout = true
            return
        }
        switch sessionPacer.changed(at: CACurrentMediaTime(), seen: presence.isSeen) {
        case .now:
            needsLayout = true
        case .after(let delay):
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.sessionPacer.timerFired(seen: self.presence.isSeen) else { return }
                self.needsLayout = true
            }
        case .wait:
            break
        }
    }

    /// The window came into view or left it (#154, #155). Out of view the minute clock stops and the
    /// animations pause; back in view one full pass brings everything up to date.
    func presenceChanged(_ next: WindowPresence) {
        let wasSeen = presence.isSeen
        presence = next
        applyAnimates()
        if !next.isSeen { keepOwnersClock(running: false) }
        if next.isSeen, !wasSeen { needsLayout = true }
    }

    /// Spinners and pulses run only while the window is seen (#155), whichever app is frontmost; hidden
    /// tiles and rings (another page, the classic layout) hold still on their own.
    private func applyAnimates() {
        let animates = presence.isSeen
        tiles.values.forEach { $0.animates = animates }
        cards.animates = animates
        owners.animates = animates
    }

    /// Back to the classic layout: nothing here shows, so the minute clock stops (the next layout in
    /// Mission Control starts it again).
    override func viewDidHide() {
        super.viewDidHide()
        keepOwnersClock(running: false)
    }

    private func wireRegions() {
        bar.onView = { [weak self] view in self?.store.missionView = view }
        bar.onPreset = { [weak self] preset in self?.store.missionLayout = preset }
        bar.onFilter = { [weak self] filter in self?.filter = filter }
        bar.onPage = { [weak self] delta in self?.flipPage(delta) }
        bar.onClearRepo = { [weak self] in self?.setRepo(nil) }
        bar.onOptions = { [weak self] anchor in self?.showOptionsMenu(from: anchor) }
        bar.onJump = { [weak self] id in self?.jump(to: id) }
        bar.onJumpNext = { [weak self] in self?.jumpToNextWaiting() }
        cards.onFocus = { [weak self] id in self?.focusTile(id) }
        cards.onClose = { [weak self] id in self?.terminal.requestCloseLentPane(id, alwaysConfirm: true) }
        board.onSelect = { [weak self] item in self?.selectItem(item) }
        wireOwners()
    }

    private func wireOwners() {
        owners.onSelect = { [weak self] key in self?.selectOwnersItem(key) }
        owners.onClickCard = { [weak self] key in
            guard let self else { return }
            self.selectOwnersItem(self.selectedItemKey == key ? nil : key)
        }
        owners.onFilter = { [weak self] filter in
            self?.ownersModel.filter = filter
            self?.needsLayout = true
        }
        owners.onToggleOwner = { [weak self] owner in
            guard let self else { return }
            if self.ownersModel.collapsed.remove(owner) == nil { self.ownersModel.collapsed.insert(owner) }
            self.needsLayout = true
        }
        owners.onActivate = { [weak self] in self?.focusSelectedItemSession() }
        owners.onEscape = { [weak self] in
            guard let self, let active = self.terminal.activePaneId else { return }
            self.focusTile(active)
        }
        owners.onFocusSession = { [weak self] id in self?.jump(to: id) }
        owners.onPin = { [weak self] in self?.attachFocusedSession() }
        // An edit can move the item (a new blocker folds it elsewhere), so keep it in view.
        owners.onRemoveBlocker = { [weak self] blocker, target in
            self?.pendingReveal = target
            self?.onBlockerEdit?(.remove, blocker, target)
        }
        owners.onAddBlocker = { [weak self] blocker, target in
            self?.pendingReveal = target
            self?.onBlockerEdit?(.add, blocker, target)
        }
        owners.onChooseBlocker = { [weak self] blocker, target in
            self?.ownersModel.chosenBlocker[target] = blocker
            self?.needsLayout = true
        }
        owners.onOpenOnGitHub = { key in Self.openOnGitHub(key) }
    }

    // MARK: Actions (menu / shortcuts / regions)

    /// The page holding the active pane, or the last page shown while focus is elsewhere.
    private var currentPage: Int {
        guard let active = terminal.activePaneId, let index = visibleOrder.firstIndex(of: active) else {
            return MissionPagePolicy.clampPage(lastPage, count: visibleOrder.count, perPage: perPage)
        }
        return MissionPagePolicy.page(ofIndex: index, perPage: perPage)
    }

    /// Move keyboard focus to the next (`+1`) or previous (`-1`) visible tile — across pages.
    func cycleFocus(_ delta: Int) {
        guard !visibleOrder.isEmpty else { return }
        let current = terminal.activePaneId.flatMap { visibleOrder.firstIndex(of: $0) } ?? 0
        focusTile(visibleOrder[MissionTilePolicy.cycle(focus: current, delta: delta, count: visibleOrder.count)])
    }

    /// ⌃⌘J (#135): focus the next session waiting for the user after the focused one, in tile order —
    /// flipping the page or widening the filter/scope as needed. Does nothing while nobody waits.
    func jumpToNextWaiting() {
        let tiles = makeSnapshot().tiles
        guard let next = MissionAttentionPolicy.nextWaiting(after: terminal.activePaneId?.uuidString, in: tiles),
              let id = UUID(uuidString: next) else { return }
        jump(to: id)
    }

    /// Show the next / previous page: focus its first tile (the page follows focus). Stops at the ends.
    func flipPage(_ delta: Int) {
        guard store.missionView == .grid else { return }
        let target = MissionPagePolicy.clampPage(currentPage + delta, count: visibleOrder.count, perPage: perPage)
        let range = MissionPagePolicy.range(page: target, perPage: perPage, count: visibleOrder.count)
        guard target != currentPage, let first = range.first else { return }
        focusTile(visibleOrder[first])
    }

    /// More (`+1`) or fewer (`-1`) tiles per page, stepping from the shape on screen.
    func stepLayout(_ delta: Int) {
        let base = store.missionLayout == .auto ? resolvedPreset : store.missionLayout
        store.missionLayout = MissionPagePolicy.step(from: base, by: delta)
    }

    /// Focus the active pane's tile — called right after the layout switches in.
    func focusActiveTile() {
        layoutSubtreeIfNeeded()
        guard let pane = MissionTilePolicy.focusAfterFilter(
            current: terminal.activePaneId?.uuidString, visible: visibleOrder.map(\.uuidString))
            .flatMap(UUID.init(uuidString:)) else { return }
        focusTile(pane)
    }

    private func focusTile(_ paneId: UUID) {
        // A hidden view can't take the keyboard: show the tile first (it may be parked on another page).
        tiles[paneId]?.isHidden = false
        terminal.focusLentPane(paneId)
        needsLayout = true
    }

    /// A tile header's double-click (#106): a grid tile opens in Focus as the hero, and the hero goes
    /// back to the grid. Focus picks its hero from keyboard focus, and the grid shows the page holding
    /// it, so focusing the tile first is all either direction needs.
    private func switchViewFromHeader(_ paneId: UUID) {
        focusTile(paneId)
        store.missionView = store.missionView.afterHeaderDoubleClick
    }

    /// Jump to a session (a waiting chip, the "Needs you" menu, ⌃⌘J, the Owners sidebar) — widening
    /// the filter/scope first if it hides it.
    private func jump(to paneId: UUID) {
        if !visibleOrder.contains(paneId) {
            filter = .all
            repoKey = nil
            layoutSubtreeIfNeeded()
        }
        focusTile(paneId)
    }

    private func selectItem(_ item: Item) {
        selectedItemKey = selectedItemKey == item.missionKey ? nil : item.missionKey
        if selectedItemKey != nil { data.selectItem(item) }   // loads the detail (checks)
        needsLayout = true
    }

    private func setRepo(_ key: String?) {
        repoKey = key
        if let key, let slash = key.firstIndex(of: "/") {
            data.selectRepo(owner: String(key[..<slash]), name: String(key[key.index(after: slash)...]))
        } else {
            data.selectOrg(id: Org.allOrgsID)
        }
    }

    private func showOptionsMenu(from anchor: NSView) {
        let menu = NSMenu()
        let repoItem = NSMenuItem(title: "Repo", action: nil, keyEquivalent: "")
        let repoMenu = NSMenu(title: "Repo")
        repoMenu.addItem(menuItem("All repos", #selector(pickRepo(_:)), state: repoKey == nil))
        repoMenu.addItem(.separator())
        for repo in store.allOrgRepos {
            let key = "\(repo.owner)/\(repo.name)"
            let item = menuItem(key, #selector(pickRepo(_:)), state: repoKey == key)
            item.representedObject = key
            repoMenu.addItem(item)
        }
        repoItem.submenu = repoMenu
        menu.addItem(repoItem)
        menu.addItem(menuItem("Group by repo", #selector(toggleGroupByRepo), state: store.missionGroupByRepo))
        menu.addItem(menuItem("Highlight activity", #selector(toggleHighlightActivity),
                              state: store.missionHighlightActivity))
        menu.addItem(menuItem("Highlight \u{201C}needs you\u{201D}", #selector(toggleHighlightAttention),
                              state: store.missionHighlightAttention))
        menu.addItem(.separator())
        let trackerTitles: [(MissionTrackerStyle, String)] = [(.off, "Tracker off"), (.list, "Owners"),
                                                             (.board, "Tracker as board")]
        for (style, title) in trackerTitles {
            let item = menuItem(title, #selector(pickTracker(_:)), state: store.missionTracker == style)
            item.representedObject = style.rawValue
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + z(4)), in: anchor)
    }

    private func menuItem(_ title: String, _ action: Selector, state: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = state ? .on : .off
        return item
    }

    @objc private func pickRepo(_ sender: NSMenuItem) { setRepo(sender.representedObject as? String) }
    @objc private func toggleGroupByRepo() { store.missionGroupByRepo.toggle() }
    @objc private func toggleHighlightActivity() { store.missionHighlightActivity.toggle() }
    @objc private func toggleHighlightAttention() { store.missionHighlightAttention.toggle() }
    @objc private func pickTracker(_ sender: NSMenuItem) {
        store.missionTracker = MissionTrackerStyle.stored(sender.representedObject as? String)
    }

    /// Pin the focused session to the selected item, or unpin it when it's already pinned there.
    private func attachFocusedSession() {
        guard let pane = terminal.activePaneId, let key = selectedItemKey else { return }
        manualLinks[pane] = manualLinks[pane] == key ? nil : key
        needsLayout = true
    }

    // MARK: Owners sidebar

    /// Select an Owners item (nil clears): unfold its owner, turn the filter chip to one that shows it,
    /// and scroll its card into view. The tiles' emphasis follows on the next layout — or, with
    /// `relayout` off, later in the layout pass that is running (`followFocus`), which reads it all.
    private func selectOwnersItem(_ key: String?, relayout: Bool = true) {
        // The message line belongs to the item an edit was made on; picking another lets it go.
        if store.ownersEditNote.map({ $0.itemKey != key }) == true { store.ownersEditNote = nil }
        selectedItemKey = key
        if let key, let board = ownersBoard, let item = board.item(key), let status = board.status(key) {
            ownersModel.filter = ownersModel.filter.revealing(status)
            ownersModel.collapsed.remove(item.owner.lowercased())
            pendingReveal = key
        }
        if relayout { needsLayout = true }
    }

    /// Focusing a tile (a click, ⌃⌘←→, Return on a card) selects its item in the sidebar, so the focus
    /// ring and the highlight agree; a tile on no item (or one that isn't yours) clears the selection.
    /// Only when focus moves, so an item picked by hand in the sidebar stays picked. Runs inside
    /// `layout()` before the sidebar and the tiles are drawn, so it asks for no second pass (#154).
    private func followFocus(_ snap: MissionSnapshot, board: OwnersBoard?) {
        let active = terminal.activePaneId
        guard active != lastFocusedPane else { return }
        lastFocusedPane = active
        guard let board else { return }
        let key = active.flatMap { snap.links[$0] }.flatMap { board.item($0)?.key }
        guard key != selectedItemKey else { return }
        selectOwnersItem(key, relayout: false)
    }

    /// Return on a card: put the keyboard in the selected item's first session (widening the tile
    /// filters if they hide it).
    private func focusSelectedItemSession() {
        guard let key = selectedItemKey else { return }
        let snap = makeSnapshot()
        guard let pane = snap.panes.first(where: { snap.links[$0.id] == key }) else {
            NSSound.beep()
            return
        }
        jump(to: pane.id)
    }

    /// An item that isn't on the board opens on GitHub (`/issues/n` redirects to a pull request).
    private static func openOnGitHub(_ key: String) {
        guard let hash = key.lastIndex(of: "#"),
              let url = URL(string: "https://github.com/\(key[..<hash])/issues/\(key[key.index(after: hash)...])") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Render the sidebar from the board as of now. The sessions' titles and activity go in as live
    /// info, applied in place; the rest rebuilds only where it changed (see `OwnersSidebarView`).
    private func updateOwners(_ snap: MissionSnapshot, sessions: [OwnersSession], theme t: Theme) {
        let context = MissionOwnersModel.Context(store: store, sessions: sessions, selectedKey: selectedItemKey,
                                                 focusedPin: snap.focusedPin,
                                                 hasFocusedPane: terminal.activePaneId != nil,
                                                 canEditBlockers: onBlockerEdit != nil, now: Date())
        let live = Dictionary(sessions.map { ($0.id, $0.live) }, uniquingKeysWith: { first, _ in first })
        owners.update(ownersModel.sidebar(board: ownersBoard, context), live: live, theme: t, reveal: pendingReveal)
        pendingReveal = nil
    }

    /// While the sidebar shows, refresh it — and only it — once a minute, so relative times ("Updated
    /// 3m ago", "waiting 12m") move on without relaying the window out. The tolerance lets the system
    /// batch the wake-up with others; a minute label a few seconds late reads the same.
    private func keepOwnersClock(running: Bool) {
        guard running != (ownersClock != nil) else { return }
        ownersClock?.invalidate()
        ownersClock = nil
        guard running else { return }
        let clock = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshOwnersSidebar() }
        }
        clock.tolerance = 5
        ownersClock = clock
    }

    private func refreshOwnersSidebar() {
        guard terminal.lendingSurfaces, !owners.isHidden else { return }
        let snap = makeSnapshot()
        let sessions = Self.ownersSessions(snap)
        ownersBoard = ownersModel.board(store: store, sessions: sessions)
        updateOwners(snap, sessions: sessions, theme: store.theme)
    }

    /// The sessions as the Owners side reads them: title, activity and linked item per pane.
    private static func ownersSessions(_ snap: MissionSnapshot) -> [OwnersSession] {
        let activity = Dictionary(snap.tiles.map { ($0.id, $0.activity) }, uniquingKeysWith: { first, _ in first })
        return snap.panes.map { pane in
            OwnersSession(id: pane.id, title: pane.title, activity: activity[pane.id.uuidString] ?? .idle,
                          itemKey: snap.links[pane.id])
        }
    }

    /// Every session waiting for the user, in tile order, for the bar's chips and "Needs you" menu —
    /// including ones the filter, the repo scope or the page hides (a click jumps there anyway).
    private static func waiting(_ tiles: [MissionTile]) -> [MissionBarView.Waiting] {
        tiles.filter { $0.activity == .attention }.compactMap { tile in
            UUID(uuidString: tile.id).map { MissionBarView.Waiting(id: $0, title: tile.title.isEmpty ? "session" : tile.title) }
        }
    }

    /// Show each new Owners refresh failure once in the status bar (the footer keeps a short note), and
    /// each blocker edit GitHub turned down (the panel's line keeps it too).
    private func flashOwnersFailure() {
        let failure = store.ownersSnapshot.failure
        if failure != lastFlashedFailure {
            lastFlashedFailure = failure
            if let failure { status.flash("Owners: " + GitHubDataController.message(for: failure)) }
        }
        if let note = store.ownersEditNote, note.flash, note.id != lastFlashedNote {
            lastFlashedNote = note.id
            status.flash(note.text)
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        // Only while borrowing: once the dock takes its surfaces back, a stray layout must not steal them.
        guard terminal.lendingSurfaces else { return }
        let t = store.theme
        layer?.backgroundColor = t.win.cgColor
        let snap = makeSnapshot()
        // This pass shows every session change so far, whatever asked for it.
        sessionPacer.repainted(at: CACurrentMediaTime())
        laidOutPanes = snap.panes.map(\.id)
        laidOutActivePane = terminal.activePaneId
        let view = store.missionView
        let barH = z(40), statusH = z(28)
        status.frame = NSRect(x: 0, y: bounds.height - statusH, width: bounds.width, height: statusH)
        var main = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - statusH))

        // The Owners sidebar runs full height beside the bar and tiles; the status bar spans both.
        let sessions = Self.ownersSessions(snap)
        let ownersOn = store.missionTracker == .list
        ownersBoard = ownersOn ? ownersModel.board(store: store, sessions: sessions) : nil
        followFocus(snap, board: ownersBoard)
        owners.isHidden = !ownersOn
        keepOwnersClock(running: ownersOn && presence.isSeen)
        if ownersOn {
            let width = min(z(344), max(z(280), bounds.width * 0.34))
            owners.frame = NSRect(x: main.maxX - width, y: 0, width: width, height: main.height)
            updateOwners(snap, sessions: sessions, theme: t)
            main.size.width -= width
        }
        bar.frame = NSRect(x: 0, y: 0, width: main.width, height: barH)
        var area = NSRect(x: 0, y: barH, width: main.width, height: max(0, main.height - barH))

        let trackerStyle = store.missionTracker
        board.isHidden = trackerStyle != .board
        if trackerStyle == .board {
            let height = min(z(220), area.height * 0.4)
            board.frame = NSRect(x: area.minX, y: area.maxY - height, width: area.width, height: height)
            board.update(snap: snap, selectedKey: selectedItemKey, repoKey: repoKey, theme: t)
            area.size.height -= height
        }
        let hero = view == .focus ? MissionTilePolicy.focusAfterFilter(
            current: terminal.activePaneId?.uuidString, visible: snap.visible.map(\.id)).flatMap(UUID.init(uuidString:)) : nil
        // Focus view's session list sits at the right edge of `area`, which already ends left of the Owners
        // sidebar, so the two show side by side.
        cards.isHidden = view != .focus || snap.visible.count < 2
        if !cards.isHidden {
            let width = min(z(260), area.width * 0.3)
            cards.frame = NSRect(x: area.maxX - width, y: area.minY, width: width, height: area.height)
            cards.update(snap: snap, hero: hero, theme: t)
            area.size.width -= width
        }
        grid.frame = area.insetBy(dx: z(8), dy: z(8))
        let page = layoutTiles(snap, hero: hero, sessions: sessions, theme: t)

        let counts = MissionTilePolicy.counts(snap.tiles)
        let pageCount = MissionPagePolicy.pageCount(count: snap.visible.count, perPage: perPage)
        bar.update(MissionBarView.State(view: view, preset: store.missionLayout, resolved: resolvedPreset,
                                        filter: filter, counts: [counts.all, counts.working, counts.attention],
                                        waiting: Self.waiting(snap.tiles),
                                        page: page, pageCount: pageCount, cramped: crampedPresets(),
                                        repoTitle: repoKey,
                                        themeKey: t.key, scale: uiScale), theme: t)
        let ownersCounts = ownersBoard.map(ownersModel.statusSuffix) ?? ""
        status.update(position: positionText(snap, page: page, pageCount: pageCount, hero: hero) + ownersCounts,
                      hints: view == .grid
                          ? "⌃⌘←→ tile · ⌃⌘↑↓ page · ⌃⌘J needs you · ⌃⌘= − tiles · double-click header focus · ⌃⌘T owners · ⌃⌘M classic"
                          : "⌃⌘←→ session · ⌃⌘J needs you · ⌃⌘1 / double-click header grid · ⌃⌘T owners · ⌃⌘M classic",
                      theme: t)
        flashOwnersFailure()
        ensureKeyboardFocus()
    }

    /// Fixed presets that would shrink terminals below the usable minimum in the current grid area.
    private func crampedPresets() -> Set<MissionLayoutPreset> {
        let area = grid.bounds.size, minimum = minimumTileSize()
        return Set(MissionLayoutPreset.fixed.filter { preset in
            guard let s = preset.shape else { return false }
            return !MissionPagePolicy.fits(columns: s.columns, rows: s.rows, areaWidth: area.width, areaHeight: area.height,
                                           minTileWidth: minimum.width, minTileHeight: minimum.height,
                                           gap: z(MissionTileMetrics.forColumns(s.columns).gap))
        })
    }

    /// "Sessions 5–8 of 12 · page 2/3 · 2×2" — where you are, always visible.
    private func positionText(_ snap: MissionSnapshot, page: Int, pageCount: Int, hero: UUID?) -> String {
        let total = snap.visible.count
        let hidden = snap.tiles.count - total
        let suffix = hidden > 0 ? "  (\(hidden) hidden by filter)" : ""
        guard total > 0 else { return "No sessions match" + suffix }
        if let hero, let index = visibleOrder.firstIndex(of: hero) {
            return "Focus · session \(index + 1) of \(total)" + suffix
        }
        let range = MissionPagePolicy.range(page: page, perPage: perPage, count: total)
        let shown = range.count == 1 ? "Session \(range.lowerBound + 1)" : "Sessions \(range.lowerBound + 1)–\(range.upperBound)"
        let layout = store.missionLayout == .auto ? "auto \(resolvedPreset.title)" : resolvedPreset.title
        return "\(shown) of \(total) · page \(page + 1)/\(pageCount) · \(layout)" + suffix
    }

    private func makeSnapshot() -> MissionSnapshot {
        let panes = terminal.missionPanes
        prepareLinks(panes)
        let items = linkItems
        var links: [UUID: String] = [:]
        var reasons: [UUID: SessionLinkReason] = [:]
        let highlight = store.missionHighlightActivity
        let domainTiles = panes.map { pane -> MissionTile in
            let resolved = link(for: pane)
            let link = resolved?.key
            links[pane.id] = link
            reasons[pane.id] = resolved?.reason
            // "Done" only exists while the highlight is on, so with it off every tile looks as before.
            return MissionTile(id: pane.id.uuidString, title: pane.title,
                               activity: MissionTilePolicy.activity(busy: pane.busy != .idle, bell: pane.hasBell,
                                                                    done: highlight && pane.isDone),
                               linkedItemKey: link, repoKey: link.flatMap(SessionItemLink.repo(ofKey:)))
        }
        var visible = MissionTilePolicy.visible(domainTiles, filter: filter, repoKey: repoKey)
        if store.missionGroupByRepo {
            visible = MissionTilePolicy.orderedByRepo(visible, repoOrder: store.allOrgRepos.map { "\($0.owner)/\($0.name)" })
        }
        // A pane's `tint` is its connection's color, kept current by `syncConnectionTints`.
        let colors = Dictionary(panes.compactMap { pane in pane.tint.map { (pane.id, $0) } },
                                uniquingKeysWith: { first, _ in first })
        return MissionSnapshot(panes: panes, tiles: domainTiles, links: links, linkReasons: reasons,
                               focusedPin: terminal.activePaneId.flatMap { manualLinks[$0] },
                               colors: colors, items: items,
                               visible: visible, highlightActivity: highlight,
                               highlightAttention: store.missionHighlightAttention)
    }

    /// The store's lists a link can point into. The store hands back the same arrays until a load
    /// changes them, so comparing these is cheap on every pass.
    private struct LinkSources: Equatable {
        let prs: [Item]
        let issues: [Item]
        let prStates: Set<GitHubItemState>
        let issueStates: Set<GitHubItemState>
        let owners: [OwnerItem]
    }

    /// What a pane's link is resolved from.
    private struct PaneLinkKey: Equatable {
        let title: String
        let manual: String?
        let branch: BranchLink?
    }

    /// Rebuild the catalog when the store's lists changed (then every pane links anew). A tab title
    /// links to the classic panel's items first, then to the Owners items, so a session named after
    /// one of your items links whichever repo the classic panel shows.
    private func prepareLinks(_ panes: [TerminalSession]) {
        let sources = LinkSources(prs: store.prs, issues: store.issues, prStates: store.prStates,
                                  issueStates: store.issueStates, owners: store.ownersSnapshot.items)
        if sources != linkSources {
            linkSources = sources
            linkItems = store.visiblePRs + store.visibleIssues
            linkCatalog = SessionLinkCatalog(items: linkItems.map { MissionItemRef(repo: $0.repo, number: $0.number) },
                                             fallback: sources.owners.map { MissionItemRef(repo: $0.repo, number: $0.number) })
            paneLinks = [:]
        }
        // Closed panes' entries go once they outnumber the open panes.
        if paneLinks.count > panes.count {
            let live = Set(panes.map(\.id))
            paneLinks = paneLinks.filter { live.contains($0.key) }
        }
    }

    /// The pane's link: its pin, its branch, or what its title names — resolved again only when one of
    /// those changed (a title tick that names no item costs a comparison).
    private func link(for pane: TerminalSession) -> SessionLink? {
        let key = PaneLinkKey(title: pane.title, manual: manualLinks[pane.id], branch: pane.branchLink)
        if let known = paneLinks[pane.id], known.key == key { return known.link }
        let link = linkCatalog.resolve(manual: key.manual, branch: key.branch, title: key.title)
        paneLinks[pane.id] = (key, link)
        return link
    }

    // MARK: Tiles

    /// Place the tiles for the current view and return the page shown.
    private func layoutTiles(_ snap: MissionSnapshot, hero: UUID?, sessions: [OwnersSession], theme t: Theme) -> Int {
        let live = Set(snap.panes.map(\.id))
        for (id, tile) in tiles where !live.contains(id) {   // pane closed; the dock freed its surface
            tile.removeFromSuperview()
            tiles[id] = nil
        }
        visibleOrder = snap.visibleIds
        let area = grid.bounds.size

        let minimum = minimumTileSize()
        let shape = MissionPagePolicy.shape(preset: store.missionLayout, count: visibleOrder.count,
                                            areaWidth: area.width, areaHeight: area.height,
                                            minTileWidth: minimum.width, minTileHeight: minimum.height,
                                            gap: z(MissionTileMetrics.forColumns(3).gap))
        resolvedPreset = shape.preset
        perPage = shape.perPage
        let page = currentPage
        lastPage = page

        let shown: [UUID]
        let frames: [UUID: NSRect]
        let metrics: MissionTileMetrics
        if let hero {
            shown = [hero]
            frames = [hero: NSRect(origin: .zero, size: area)]
            metrics = .forColumns(1)
        } else {
            shown = Array(visibleOrder[MissionPagePolicy.range(page: page, perPage: perPage, count: visibleOrder.count)])
            metrics = .forColumns(shape.columns)
            frames = pageFrames(shown, shape: shape, area: area, gap: z(metrics.gap))
        }
        layoutEmptySlots(hero == nil ? MissionPagePolicy.emptySlots(count: shown.count, shape: shape) : 0,
                         after: shown.count, shape: shape, area: area, gap: z(metrics.gap), theme: t)

        // Every live pane keeps a tile hosting its surface; ones not shown are parked hidden at their
        // last size (no resize → no terminal reflow).
        let shownSet = Set(shown)
        tilesOnScreen = shownSet
        for pane in snap.panes {
            let tile = tiles[pane.id] ?? makeTile(pane.id)
            tile.host(pane.view)
            // The dragged tile stays visible across a spring-loaded page flip.
            if !shownSet.contains(pane.id), pane.id != drag?.pane, !tile.isHidden { tile.isHidden = true }
        }
        let focusedPane = terminal.activePaneId
        let emphasis = tileEmphasis(snap, sessions: sessions)
        let tilesById = Dictionary(snap.visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in shown {
            guard let tile = tiles[id], let frame = frames[id], let domain = tilesById[id.uuidString] else { continue }
            let link = snap.links[id]
            let reason = snap.linkReasons[id]
            tile.configure(MissionTileView.Content(
                title: domain.title, activity: domain.activity,
                linkLabel: link.map { Self.linkLabel(key: $0, pinned: reason == .pinned) },
                linkRef: link,
                linkTooltip: reason.map(Self.linkTooltip),
                repoLabel: store.missionGroupByRepo ? (domain.repoKey.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "unlinked") : nil,
                emphasis: emphasis.emphasis(forSession: id.uuidString),
                blockedLabel: ownersBoard.flatMap { ownersModel.blockedLabel(itemKey: link, board: $0) },
                focused: id == focusedPane,
                color: snap.colors[id],
                highlightActivity: snap.highlightActivity,
                treatment: MissionHighlightPolicy.treatment(activity: domain.activity, focused: id == focusedPane,
                                                            enabled: snap.highlightActivity,
                                                            highlightAttention: snap.highlightAttention),
                reconnecting: snap.panes.first { $0.id == id }?.isReconnecting ?? false,
                agentLabel: snap.panes.first { $0.id == id }?.agentActivity.label,
                agentTooltip: snap.panes.first { $0.id == id }?.agentActivity.tooltip),
                geometry: metrics, theme: t)
            // Grouping decides the order while it's on, so a reorder drag would appear to do nothing.
            tile.dragEnabled = hero == nil && !store.missionGroupByRepo
            // Unchanged frame → no surface resize. The dragged tile follows the cursor, not the grid.
            if id != drag?.pane, tile.frame != frame { tile.frame = frame }
            if tile.isHidden { tile.isHidden = false }
        }
        return page
    }

    /// Which tiles stand out for the selected item: with the Owners sidebar, its sessions and those on
    /// related items (Domain's `OwnersRelation`); on the board, the sessions linked to it.
    private func tileEmphasis(_ snap: MissionSnapshot, sessions: [OwnersSession]) -> OwnersTileEmphasisMap {
        if let ownersBoard {
            return ownersModel.tileEmphasis(board: ownersBoard, selectedKey: selectedItemKey, sessions: sessions)
        }
        let own = selectedItemKey.map { key in Set(snap.panes.filter { snap.links[$0.id] == key }.map(\.id.uuidString)) }
        return OwnersTileEmphasisMap(ownSessions: own ?? [], relatedSessions: [])
    }

    /// Frames for one page: every slot has the preset's exact size (`MissionPagePolicy.slot`), the same
    /// on every page — so the grid matches its icon and a flip never resizes a terminal.
    private func pageFrames(_ ids: [UUID], shape: MissionPageShape, area: CGSize, gap: CGFloat) -> [UUID: NSRect] {
        var frames: [UUID: NSRect] = [:]
        for (index, id) in ids.enumerated() { frames[id] = slotFrame(index, shape: shape, area: area, gap: gap) }
        return frames
    }

    private func slotFrame(_ index: Int, shape: MissionPageShape, area: CGSize, gap: CGFloat) -> NSRect {
        let slot = MissionPagePolicy.slot(indexOnPage: index, shape: shape)
        let tileW = (area.width - gap * CGFloat(shape.columns - 1)) / CGFloat(shape.columns)
        let tileH = (area.height - gap * CGFloat(shape.rows - 1)) / CGFloat(shape.rows)
        return NSRect(x: CGFloat(slot.column) * (tileW + gap), y: CGFloat(slot.row) * (tileH + gap),
                      width: tileW, height: tileH).integral
    }

    /// Dashed "New session" placeholders in a page's empty slots — the grid keeps its shape, and the
    /// gap invites the obvious next action instead of looking broken.
    private func layoutEmptySlots(_ count: Int, after filled: Int, shape: MissionPageShape, area: CGSize,
                                  gap: CGFloat, theme t: Theme) {
        while emptySlots.count < count {
            let slot = MissionEmptySlotView()
            slot.onClick = { [weak self] in self?.terminal.openLocalTab() }
            grid.addSubview(slot, positioned: .below, relativeTo: nil)
            emptySlots.append(slot)
        }
        for (index, slot) in emptySlots.enumerated() {
            slot.isHidden = index >= count
            guard index < count else { continue }
            slot.frame = slotFrame(filled + index, shape: shape, area: area, gap: gap)
            slot.showsLabel = index == 0
            slot.apply(theme: t)
        }
    }

    private func makeTile(_ id: UUID) -> MissionTileView {
        let tile = MissionTileView(sessionId: id)
        tile.animates = presence.isSeen
        tile.onFocus = { [weak self] in self?.focusTile(id) }
        tile.onDoubleClick = { [weak self] in self?.switchViewFromHeader(id) }
        tile.onClose = { [weak self] in self?.terminal.requestCloseLentPane(id) }
        tile.onDragBegin = { [weak self] event in self?.beginDrag(id, event) }
        tile.onDragMove = { [weak self] event in self?.moveDrag(id, event) }
        tile.onDragEnd = { [weak self] in self?.endDrag(id) }
        tile.menuProvider = { [weak self] in self?.tileMenu(id) }
        grid.addSubview(tile)
        tiles[id] = tile
        return tile
    }

    /// What `minimumTileSize` is measured from, and the size it measured last.
    private struct TileSizeInputs: Equatable {
        let fontFamily: String
        let fontSize: Double
        let scale: CGFloat
        let paddingX: Int
        let paddingY: Int
    }
    private var measuredTileSize: (inputs: TileSizeInputs, size: CGSize)?

    /// The smallest tile Auto accepts: a 64×16-cell terminal at the configured terminal font, plus the
    /// (tallest) header. Fixed presets ignore it — what the user picks is what they get. Measured once
    /// per font, zoom and padding: a font lookup and a text measurement every pass added up (#154).
    private func minimumTileSize() -> CGSize {
        let inputs = TileSizeInputs(fontFamily: terminalConfig.fontFamily, fontSize: terminalConfig.fontSize,
                                    scale: uiScale, paddingX: terminalConfig.paddingX, paddingY: terminalConfig.paddingY)
        if let measuredTileSize, measuredTileSize.inputs == inputs { return measuredTileSize.size }
        let size = CGFloat(inputs.fontSize) * inputs.scale
        let font = NSFont(name: inputs.fontFamily, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let cellW = ("M" as NSString).size(withAttributes: [.font: font]).width
        let cellH = ceil(font.ascender - font.descender + font.leading)
        let padX = CGFloat(inputs.paddingX) * 2, padY = CGFloat(inputs.paddingY) * 2
        let minimum = CGSize(width: 64 * cellW + padX, height: 16 * cellH + padY + z(MissionTileMetrics.tallestHeader))
        measuredTileSize = (inputs, minimum)
        return minimum
    }

    // MARK: Drag to reorder

    /// Lift the tile: draw it above the others, slightly translucent, and remember where it was grabbed
    /// so it stays under the cursor. Moving only its origin never resizes the terminal.
    private func beginDrag(_ id: UUID, _ event: NSEvent) {
        guard let tile = tiles[id] else { return }
        let point = grid.convert(event.locationInWindow, from: nil)
        drag = (id, NSPoint(x: point.x - tile.frame.minX, y: point.y - tile.frame.minY))
        tile.layer?.zPosition = 10
        tile.layer?.opacity = 0.85
        // With more than one page, the bar offers numbered page chips as drop targets (#111).
        if pageCount > 1 { bar.showDropPages(pageCount, current: currentPage) }
    }

    private var pageCount: Int { MissionPagePolicy.pageCount(count: visibleOrder.count, perPage: perPage) }

    /// Follow the cursor and outline the tile it's over.
    private func moveDrag(_ id: UUID, _ event: NSEvent) {
        guard let drag, drag.pane == id, let tile = tiles[id] else { return }
        let point = grid.convert(event.locationInWindow, from: nil)
        tile.setFrameOrigin(NSPoint(x: point.x - drag.grab.x, y: point.y - drag.grab.y))
        let barPoint = bar.convert(event.locationInWindow, from: nil)
        armSpringFlip(bar.pageArrow(at: barPoint))
        let chip = bar.dropPage(at: barPoint)
        if chip != dropPage {
            dropPage = chip
            bar.highlightDropPage(chip)
            armChipFlip(chip)
        }
        let slot = emptySlots.first { !$0.isHidden && $0.frame.contains(point) }
        if slot !== dropSlot {
            dropSlot?.isDropTarget = false
            slot?.isDropTarget = true
            dropSlot = slot
        }
        let target = visibleOrder.first { other in
            other != id && (tiles[other].map { !$0.isHidden && $0.frame.contains(point) } ?? false)
        }
        guard target != dropTarget else { return }
        dropTarget.flatMap { tiles[$0] }?.isDropTarget = false
        target.flatMap { tiles[$0] }?.isDropTarget = true
        dropTarget = target
    }

    /// Hovering a pager arrow mid-drag flips the page after 0.6 s (and keeps flipping while held), so a
    /// tile can be carried to another page and dropped on a tile there. Leaving the arrow cancels it.
    private func armSpringFlip(_ direction: Int?) {
        guard direction != springDirection else { return }
        springFlip?.cancel()
        springFlip = nil
        springDirection = direction
        bar.highlightArrow(direction)
        guard let direction else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.drag != nil, self.springDirection == direction else { return }
            self.flipPageKeepingDrag(direction)
            self.springDirection = nil          // re-arm so holding the cursor there flips again
            self.armSpringFlip(direction)
        }
        springFlip = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Hovering a page chip mid-drag flips to that page after 0.4 s, so the tile can also be dropped on
    /// a tile there (#111). Leaving the chip cancels it.
    private func armChipFlip(_ page: Int?) {
        chipFlip?.cancel()
        chipFlip = nil
        guard let page, page != currentPage else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.drag != nil, self.dropPage == page else { return }
            self.flipPageKeepingDrag(page - self.currentPage)
            self.bar.showDropPages(self.pageCount, current: self.currentPage)
            self.bar.highlightDropPage(page)
        }
        chipFlip = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Move a tile to page `page` (#111) and follow it there.
    private func moveTile(_ id: UUID, toPage page: Int) {
        terminal.moveTab(ofPane: id, toPage: page, visiblePanes: visibleOrder, perPage: perPage)
        DispatchQueue.main.async { [weak self] in self?.focusTile(id) }
    }

    /// A tile header's right-click menu: "Unpin #N" when the session is pinned (it then follows its
    /// branch again), and "Move to page ▸" (#111). Nil when neither applies.
    private func tileMenu(_ id: UUID) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let key = manualLinks[id] {
            let unpin = NSMenuItem(title: "Unpin " + Self.linkLabel(key: key, pinned: false),
                                   action: #selector(unpinTile(_:)), keyEquivalent: "")
            unpin.target = self
            unpin.representedObject = id.uuidString
            menu.addItem(unpin)
        }
        if let move = movePageItem(id) { menu.addItem(move) }
        return menu.items.isEmpty ? nil : menu
    }

    @objc private func unpinTile(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        manualLinks[id] = nil
        needsLayout = true
    }

    /// `#108`, or `pin #108` when the user pinned the session to the item.
    private static func linkLabel(key: String, pinned: Bool) -> String {
        let number = "#" + (key.split(separator: "#").last.map(String.init) ?? "")
        return pinned ? "pin " + number : number
    }

    /// Why a tile links to its item, shown on hover of its chip.
    private static func linkTooltip(_ reason: SessionLinkReason) -> String {
        switch reason {
        case .pinned: return "pinned"
        case .branch(let name): return "follows branch \(name)"
        case .title: return "tab title"
        }
    }

    /// "Move to page ▸" with every page but the tile's own. Only in Grid with 2+ pages, and not while
    /// grouping by repo decides the order.
    private func movePageItem(_ id: UUID) -> NSMenuItem? {
        guard store.missionView == .grid, !store.missionGroupByRepo, pageCount > 1,
              let index = visibleOrder.firstIndex(of: id) else { return nil }
        let own = MissionPagePolicy.page(ofIndex: index, perPage: perPage)
        let pages = NSMenu(title: "Move to page")
        for page in 0..<pageCount {
            let item = NSMenuItem(title: "Page \(page + 1)", action: page == own ? nil : #selector(pickMovePage(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = [id.uuidString, String(page)]
            item.isEnabled = page != own
            pages.addItem(item)
        }
        pages.autoenablesItems = false
        let move = NSMenuItem(title: "Move to page", action: nil, keyEquivalent: "")
        move.submenu = pages
        return move
    }

    @objc private func pickMovePage(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 2,
              let id = UUID(uuidString: parts[0]), let page = Int(parts[1]) else { return }
        moveTile(id, toPage: page)
    }

    /// Flip the page during a drag: focus the new page's first tile that isn't the one being carried.
    private func flipPageKeepingDrag(_ delta: Int) {
        let target = MissionPagePolicy.clampPage(currentPage + delta, count: visibleOrder.count, perPage: perPage)
        let range = MissionPagePolicy.range(page: target, perPage: perPage, count: visibleOrder.count)
        guard target != currentPage, let first = range.map({ visibleOrder[$0] }).first(where: { $0 != drag?.pane })
        else { return }
        focusTile(first)
        layoutSubtreeIfNeeded()
    }

    /// Drop: move the dragged session's tab into the target's slot (the dock re-tiles on the change);
    /// with no target the tile just settles back into the grid.
    private func endDrag(_ id: UUID) {
        springFlip?.cancel()
        springFlip = nil
        springDirection = nil
        bar.highlightArrow(nil)
        if let tile = tiles[id] {
            tile.layer?.zPosition = 0
            tile.layer?.opacity = 1
        }
        dropTarget.flatMap { tiles[$0] }?.isDropTarget = false
        let target = dropTarget
        dropTarget = nil
        drag = nil
        // Page chips and empty slots (#111) win over a tile under the cursor: the cursor is on them.
        let chip = dropPage
        let toEmptySlot = dropSlot != nil
        chipFlip?.cancel()
        chipFlip = nil
        dropPage = nil
        dropSlot?.isDropTarget = false
        dropSlot = nil
        bar.showDropPages(nil, current: 0)
        if let chip {
            moveTile(id, toPage: chip)
        } else if toEmptySlot {
            moveTile(id, toPage: pageCount - 1)   // empty slots only exist on the last page
        } else if let target {
            terminal.moveTab(ofPane: id, toSlotOfPane: target)
            // Follow the tile: focus it so the page shown is the one it landed on.
            DispatchQueue.main.async { [weak self] in self?.focusTile(id) }
        }
        needsLayout = true
    }

    // MARK: Keyboard focus

    /// Keep the keyboard on a shown tile: if the active pane is filtered out, move focus to the first
    /// visible tile; if focus fell to the window (a tile was hidden or removed under it, or the Owners
    /// sidebar holding it was hidden), put it back on the active pane. Never steals focus from a text
    /// field or another view, the shown Owners sidebar included.
    private func ensureKeyboardFocus() {
        guard let window else { return }
        let active = terminal.activePaneId
        if let active, !visibleOrder.contains(active) {
            guard let first = visibleOrder.first else { return }
            DispatchQueue.main.async { [weak self] in self?.focusTile(first) }
            return
        }
        let responder = window.firstResponder
        // A hidden Owners sidebar (⌃⌘T while it had the keyboard) counts as nobody holding it.
        let lost = responder == nil || responder === window || (responder === owners && owners.isHidden)
        if lost, let active {
            DispatchQueue.main.async { [weak self] in self?.focusTile(active) }
        }
    }
}
