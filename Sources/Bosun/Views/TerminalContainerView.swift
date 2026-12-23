import AppKit
import Application
import Domain

/// What a tab represents, so it can be reopened on relaunch: a plain local shell, or a saved
/// connection (keyed by `Connection.id`, re-resolved at restore). See `TerminalTabState`.
enum TabOrigin: Equatable {
    case local
    case connection(String)   // Connection.id.uuidString
}

/// One terminal tab: a live libghostty surface (or the unavailable placeholder) plus its label.
final class TerminalSession {
    /// Stable for the pane's life — including across a reconnect (#109), which swaps in a new session
    /// object with the same id so its tab, Mission Control tile and saved state stay put.
    let id: UUID
    let view: NSView
    var title: String
    var dot: NSColor
    /// Where this tab came from, used to persist + reopen it. See `TerminalContainerView.snapshotTabs`.
    let origin: TabOrigin
    /// When set, the server/OSC title is ignored so the tab keeps `title` (issue #29). True for
    /// named-connection tabs; `var` so a user-renamed local tab can lock too (#30).
    var lockTitle: Bool
    /// Ephemeral activity flag: this tab rang the bell / posted a notification while in the
    /// background (#74). Drives the amber badge in `tabView`; cleared on focus. Not persisted —
    /// kept out of `TerminalTabState` / `snapshotTabs`.
    var hasBell = false
    /// Ephemeral busy state: what the surface last reported (#93/#94). `.indeterminate` (an OSC 9;4
    /// progress report with no percentage, or our shell hook on a plain command) draws a spinner;
    /// `.determinate(percent)` draws a progress ring; `.idle` the normal dot. Drives the dot swap in
    /// `tabView` when `store.terminalBusySpinner` is on. Live state, *not* cleared on focus (unlike
    /// `hasBell`) and not persisted.
    var busy: TerminalBusyState = .idle
    /// Whether the *indeterminate* spinner is actually drawn. Lags `busy` by a short debounce so a
    /// fast command (e.g. `ls`) that flips busy for a few ms via the shell hook (#94) doesn't
    /// flicker the tab; `busyDebounce` is the pending "show" work item, cancelled if the command
    /// finishes first. A determinate ring ignores this — an explicit percentage shows immediately.
    var busyShown = false
    var busyDebounce: DispatchWorkItem?
    /// Last-resort backstop (#94): force-clears `busy` if a tab latches a progress report then goes
    /// silent without a REMOVE / command-finish (e.g. an `ssh` tool that dies mid-report, where our
    /// shell hook isn't installed). Re-armed on every signal, so an actively-reporting tab never
    /// fires it; disarmed when the tab goes idle. Made on the first busy signal; one per pane (#157).
    var busyBackstop: BusyBackstop?
    /// Ephemeral "finished while you looked elsewhere" flag (#103): set when visible work stops on a
    /// pane that isn't focused (`TerminalDonePolicy`), cleared when the pane gets focus or starts work
    /// again. Mission Control shows it only while "Highlight activity" is on. Not persisted.
    var isDone = false
    /// The connection color painted on this pane's surface and its tab (#102): the color whose tinted
    /// config was last pushed to the surface. Always nil for a local pane (including a split inside a
    /// connection tab — that shell runs on this Mac, not the remote host) and for an uncolored
    /// connection. `syncConnectionTints` compares against it so it only re-pushes on a real change.
    var tint: ConnectionColor?

    /// The connection dropped and the pane is waiting for, or running, a reconnect attempt (#109).
    /// Ephemeral, not persisted.
    var isReconnecting = false
    /// Where this connection pane's wrapper saves ssh's exit status (#109); nil for a local pane or
    /// with reconnecting off.
    var exitStatusFile: URL?

    /// The local shell's working directory as it last reported it (OSC 7); nil until it does, and
    /// always nil for an SSH pane. Ephemeral, not persisted.
    var cwd: String?
    /// The issue/PR this pane's git branch links to (`SessionBranchLinker`), shown on its Mission
    /// Control tile unless the user pinned another. Ephemeral, not persisted.
    var branchLink: BranchLink?
    /// How the agent-tap poller reaches this pane's Claude Code session (#137): `.local`, or `.ssh` through
    /// the control socket this pane's ssh serves. Nil when the pane was opened without the pane tag
    /// (Claude Code activity off at launch) — there is nothing to find, so it isn't polled.
    var agentTapTarget: AgentTapTarget?
    /// What the pane's Claude Code session is doing, as `AgentActivityMonitor` last read it (#137).
    /// Ephemeral, not persisted; kept across a reconnect.
    var agentActivity: AgentActivity = .none
    /// A restored local pane that hasn't been shown yet (#158): `view` is an empty stand-in, with no
    /// surface or shell behind it. The dock swaps in a live session under the same id when its tab is
    /// first shown, or when Mission Control borrows the panes.
    let isDormant: Bool

    init(id: UUID = UUID(), view: NSView, title: String, dot: NSColor, origin: TabOrigin, lockTitle: Bool = false,
         isDormant: Bool = false) {
        self.id = id
        self.view = view
        self.title = title
        self.dot = dot
        self.origin = origin
        self.lockTitle = lockTitle
        self.isDormant = isDormant
    }

    var surfaceView: GhosttySurfaceView? { view as? GhosttySurfaceView }
}

/// A resize grip between two panes of a split (#68): a `DragHandle` that also carries the split
/// node's `path` and along-axis `extent`, so the container's drag closures (set once) can turn the
/// gesture into a `SplitNode.setFraction` on the right node. Reuses `DragHandle`'s modal-loop drag,
/// which survives the mid-gesture relayout that re-positions this same handle each frame.
final class PaneDividerHandle: DragHandle {
    var path: [Int] = []
    var extent: Double = 1
}

/// A click-through overlay that outlines the focused pane when a tab is split (#68). `hitTest`
/// returns nil so it never steals clicks from the surface it sits over; the border is drawn on its
/// own layer (not the pane's `CAMetalLayer`, which a layer border would fight).
final class PaneFocusRingView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Terminal dock: live tab strip + the active tab's panes. A tab is a recursive `SplitNode` tree of
/// live libghostty surfaces (#68); order and active *tab* selection are delegated to the pure
/// `TerminalTabs` model (unit-tested in Domain), the per-tab pane layout/navigation to the pure
/// `SplitNode` (also in Domain). This view owns the pane(surface)→session map, the tab→tree map, and
/// the AppKit chrome (strip, dividers, focus ring). The detail↔terminal resize grip is a *separate*
/// split owned by `CenterColumnView` (#84). Closing the last pane of the last tab opens a fresh local
/// one so the dock is never empty and `exit` never quits the app.
final class TerminalContainerView: FlippedView {
    let store: Store
    private let ghostty: GhosttyApp
    private let available: Bool
    /// Picks an SSH connection's route — its main host, else its Tailscale address (#138) — before every
    /// open, reconnect and relaunch restore.
    private let resolveRoute: ResolveConnectionRouteUseCase

    /// Tab ordering + which *tab* is active — the tested rule lives in Domain. `tabs.ids` are tab ids,
    /// distinct from pane (surface) ids since #68 (one tab holds a tree of panes).
    private var tabs = TerminalTabs<UUID>()
    /// pane (surface) id → session (the surface view + label). One entry per pane across *all* tabs.
    private var views: [UUID: TerminalSession] = [:]
    /// tab id → its pane split layout; leaves are pane ids in `views`. The pure tree lives in Domain.
    private var trees: [UUID: SplitNode<UUID>] = [:]
    /// tab id → the focused pane id within that tab (drives the focus ring, the window title, and
    /// which pane a split / pane-zoom targets).
    private var focusedPane: [UUID: UUID] = [:]
    /// pane id → its owning tab id (the reverse of the trees' leaves), for routing per-surface
    /// callbacks (bell/title/close/focus) back to the right tab.
    private var paneToTab: [UUID: UUID] = [:]

    /// Resize grips for the active tab's split dividers, pooled by divider path so the one being
    /// dragged persists across the per-frame relayout. The single-overlay focus ring is reused too.
    private var dividerHandles: [String: PaneDividerHandle] = [:]
    private let focusRing = PaneFocusRingView()

    /// Live divider-drag state (one gesture at a time), captured on `onBegin` and held for the whole
    /// gesture so the direction can't flip mid-drag (#65, applied per pane node).
    private var dragTabId: UUID?
    private var dragPath: [Int] = []
    private var dragStartFraction: Double = 0.5
    private var dragExtent: Double = 1
    private var dragSign: Double = 1
    private var dragFloor: Double = SplitLayout.minPane

    /// True while `restoreTabs` rebuilds the dock, so the focus/relayout it does mid-rebuild doesn't
    /// persist a half-built snapshot — restore re-persists once at the end.
    private var isRestoring = false

    /// Connection panes whose link dropped, waiting for or running a reconnect attempt (#109).
    private var reconnects: [UUID: ReconnectState] = [:]
    /// Network reachability: a lost connection reconnects at once when the network comes back, and a
    /// fast failure while offline counts as "still offline", not as a bad host (`ConnectionExitPolicy`).
    private let network = NetworkWatch()

    /// Inline-rename state (#30). Lives on the container, not the tab row, because the strip can be
    /// rebuilt between two clicks — the row that received the first click may no longer exist by the
    /// second. `editingTabId` is the tab currently in edit mode; `editField` is its live editor;
    /// `lastTabClick*` time a double-click the same way `ConnectionRailView` does.
    private var editingTabId: UUID?
    private weak var editField: NSTextField?
    private var lastTabClickId: UUID?
    private var lastTabClickAt: TimeInterval = 0

    /// Whole-tab drag-reorder (#87), modelled on `ConnectionRailView`'s row drag (#79): a press past
    /// `tabDragThreshold` becomes a reorder; a release without a drag is a plain select/rename click.
    /// `dragTabOrder` is a live copy of `tabs.ids` mutated during the drag; `tabRows`/`tabDoc`
    /// are the current strip rows + their scrolling document, replaced whenever the strip is rebuilt.
    private var tabDownId: UUID?
    private var tabDownPoint: NSPoint = .zero
    private var tabDragging = false
    private let tabDragThreshold: CGFloat = 4
    private var draggingTabId: UUID?
    private var dragTabOrder: [UUID] = []
    private var dragTabGrabDX: CGFloat = 0
    private var tabRows: [UUID: TabRow] = [:]
    private weak var tabDoc: FlippedView?
    /// The strip's `+` button, moved when an in-place relabel changes the tabs' widths (#149).
    private weak var tabPlus: ClickRow?

    /// The tab strip as last built (#149). Weak — the container owns it as a subview. A layout pass
    /// keeps it unless `stripGate` says what it draws changed; see `layout()`.
    private weak var tabBar: FlippedView?
    private var stripGate = RebuildGate<StripInputs>()

    /// Horizontal-scroll state for the tab strip (#21). The scroll view is rebuilt with the strip;
    /// `tabScroll` is the live one (weak — it's owned by the bar) read when the strip is rebuilt to
    /// carry the user's manual scroll offset over to the new one. `lastFocusedTabId` is the tab we
    /// last auto-scrolled into view, so we only reveal the active tab when it actually changes (not on
    /// every rebuild) — the same shape as `RepoPanelView.focusedItemId`.
    private weak var tabScroll: NSScrollView?
    private var lastFocusedTabId: UUID?

    var onRelayout: (() -> Void)?
    /// Fired when the active tab changes or the active tab's label changes, so the App layer can
    /// retitle the window (#73). Lighter than `onRelayout` — it never triggers a parent relayout.
    var onActiveTitleChange: (() -> Void)?
    /// Fired when a pane opens or closes, or a pane's title / bell / busy state changes, so Mission
    /// Control can repaint its tiles. The dock's own strip repaints via `needsLayout` as before.
    var onSessionsChanged: (() -> Void)?
    /// Fired when a local pane's shell reports its folder (every prompt, every `cd`) or its work goes
    /// idle — the moments its git branch may have changed — so the branch linker re-checks that pane.
    /// A Claude Code session never returns to a prompt, so going idle is its only such moment.
    var onPaneSettled: ((UUID) -> Void)?

    /// While true, Mission Control has borrowed every pane surface into its tiles: `layout()` neither
    /// re-adds nor positions them. Turning it off hands them back — the next `layout()` re-adds each
    /// surface whose superview isn't the dock and lays out the active tab as usual.
    var lendingSurfaces = false {
        didSet {
            guard oldValue != lendingSurfaces else { return }
            if !lendingSurfaces { for session in views.values { session.view.alphaValue = 1 } }
            // Lending makes every pane a tile, so every restored pane still waiting starts now (#158).
            // Handing them back starts nothing new: every pane already runs.
            startShownDormantPanes()
            needsLayout = true
        }
    }

    /// Every pane in tab order (each tab's panes in split-tree order) — the sessions Mission
    /// Control shows as tiles.
    var missionPanes: [TerminalSession] {
        tabs.ids.flatMap { trees[$0]?.leafIDs ?? [] }.compactMap { views[$0] }
    }

    /// The focused pane of the active tab — the tile Mission Control rings as focused.
    var activePaneId: UUID? { focusedPaneId }

    /// Close a pane from Mission Control: same path as the shell's ⌘W — confirms while a process is
    /// still running, and closes the tab with its last pane. `alwaysConfirm` (Focus view's session list,
    /// #110) asks even when nothing runs: its × sits right next to the card you click to switch.
    func requestCloseLentPane(_ paneId: UUID, alwaysConfirm: Bool = false) {
        let alive = views[paneId]?.surfaceView?.needsConfirmQuit ?? false
        guard alwaysConfirm, let session = views[paneId] else {
            requestClosePane(id: paneId, processAlive: alive)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Close \(session.title)?"
        alert.informativeText = alive ? "A process is still running." : "The session ends and its tab closes."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        closePane(id: paneId)
    }

    /// A Mission Control tile drop: move the tab holding `paneId` into the slot of the tab holding
    /// `targetPaneId` (see `MissionTileReorder`). Same path and persistence as a strip drag (#87).
    func moveTab(ofPane paneId: UUID, toSlotOfPane targetPaneId: UUID) {
        guard let dragged = paneToTab[paneId], let target = paneToTab[targetPaneId],
              let move = MissionTileReorder.tabMove(tabOrder: tabs.ids, draggedTab: dragged, targetTab: target)
        else { return }
        commitTabReorder(from: move.from, to: move.to)
    }

    /// Move the tab holding `paneId` so that pane lands on page `page` of Mission Control's grid (#111):
    /// a drop on a page chip, an empty slot, or the header's "Move to page". `visiblePanes` is the grid's
    /// display order. Same path and persistence as a strip drag.
    func moveTab(ofPane paneId: UUID, toPage page: Int, visiblePanes: [UUID], perPage: Int) {
        let visibleTabs = visiblePanes.compactMap { paneToTab[$0] }
        guard visibleTabs.count == visiblePanes.count, let index = visiblePanes.firstIndex(of: paneId),
              let move = MissionTileReorder.tabMoveToPage(tabOrder: tabs.ids, visibleTabs: visibleTabs,
                                                          draggedIndex: index, page: page, perPage: perPage)
        else { return }
        commitTabReorder(from: move.from, to: move.to)
    }

    /// Focus a pane from a Mission Control tile: make its tab the active one (so switching back to
    /// the classic layout lands on it), then make its surface first responder.
    func focusLentPane(_ paneId: UUID) {
        guard let tabId = paneToTab[paneId] else { return }
        if tabs.activeID != tabId {
            tabs.select(tabId)
            onActiveTitleChange?()
            snapshotTabs()
        }
        focusPane(paneId)
    }

    /// The theme key, zoom level, and terminal options whose config was last pushed to libghostty.
    /// `syncTerminal` runs on every store notify (selection, data, …), so these let it skip the config
    /// rebuild unless the theme, the UI zoom, or a terminal setting (#67) actually changed. Seeded to
    /// the defaults the first surface is created with in `GhosttyApp.start()` (default palette, 100%
    /// zoom, default terminal options).
    private var lastThemeKey = "operator"
    private var lastZoomPercent = 100
    /// The terminal options last pushed to the surfaces (#67); seeded to the same defaults the first
    /// surface is built with, so it only rebuilds when the user actually changes a terminal setting.
    private var lastTerminalConfig = TerminalConfig()

    init(store: Store, ghostty: GhosttyApp, resolveRoute: ResolveConnectionRouteUseCase) {
        self.store = store
        self.ghostty = ghostty
        self.resolveRoute = resolveRoute
        self.available = ghostty.availability.isReady
        super.init(frame: .zero)
        wantsLayer = true
        focusRing.wantsLayer = true
        focusRing.layer?.backgroundColor = NSColor.clear.cgColor
        focusRing.isHidden = true

        network.onRestored = { [weak self] in self?.retryWaitingPanesNow() }

        // Seed the dock with one session. When libghostty is down, that's the error placeholder.
        // Persisted tabs (if any) replace this seed once connections load, via `restoreTabs`.
        if available {
            register(makeLocalSession())
        } else if case .unavailable(let stage) = ghostty.availability {
            register(TerminalSession(view: TerminalUnavailableView(stage: stage),
                                     title: "terminal", dot: Status.red, origin: .local))
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply() { needsLayout = true }

    /// Re-skin and re-size the live terminal to the current theme and UI zoom: rebuild the libghostty
    /// config (the palette *and* the zoom-scaled `font-size`, both baked in by `GhosttyApp.makeConfig`)
    /// and push it to the app + every open surface, so a ⌘+/⌘− re-syncs every terminal to the global
    /// zoom in lockstep with the rest of the GUI. A no-op unless the theme or the zoom changed since
    /// the last push, so it stays cheap on the general theme/relayout path (issue #9). The dock chrome
    /// re-reads the theme/zoom in `layout()`, so it updates separately via `apply()`.
    func syncTerminal() {
        let zoom = store.uiZoom.percent
        guard available, store.themeKey != lastThemeKey || zoom != lastZoomPercent
            || terminalConfig != lastTerminalConfig else { return }
        lastThemeKey = store.themeKey
        lastZoomPercent = zoom
        lastTerminalConfig = terminalConfig
        guard let cfg = ghostty.applyPalette(store.theme.terminalPalette) else { return }
        for session in views.values where session.tint == nil { session.surfaceView?.updateConfig(cfg) }
        // The app-wide push above resets every surface to the shared config, so colored connection
        // panes get their tinted config re-applied, rebuilt for the new theme/zoom/options (#102).
        pushTintedConfigs(to: Array(views.values))
        ghostty.tick()   // nudge a repaint with the new colors/size
    }

    /// Push each colored pane's tinted config to its surface (#102): one config per distinct color,
    /// for the current theme (and the current zoom/terminal options, like the app config). `GhosttyApp`
    /// builds each once and keeps it until the theme, zoom or options change (#158); the surface keeps
    /// its own copy. Uncolored panes are skipped; they run on the app config.
    private func pushTintedConfigs(to sessions: [TerminalSession]) {
        let colored = sessions.compactMap { session in session.tint.map { (color: $0, session: session) } }
        for (color, group) in Dictionary(grouping: colored, by: \.color) {
            guard let cfg = ghostty.surfaceConfig(store.theme.connectionTerminalPalette(color)) else { continue }
            for entry in group { entry.session.surfaceView?.updateConfig(cfg) }
        }
    }

    /// Keep every connection pane's terminal tint in step with its connection's color (#102): a color
    /// picked, changed, or cleared from the rail or the edit sheet lands here on the next store
    /// notify. Re-pushes only the panes whose color actually changed — a cleared color returns the
    /// surface to the app config — then repaints the tab strip. A no-op on the many notifies that
    /// change no color. Sibling of `relabelConnectionTabs`.
    func syncConnectionTints() {
        guard available else { return }
        let connections = connectionsById()
        var changed: [TerminalSession] = []
        for session in views.values {
            guard case let .connection(connId) = session.origin else { continue }
            let color = UUID(uuidString: connId).flatMap { connections[$0] }?.color
            guard color != session.tint else { continue }
            session.tint = color
            changed.append(session)
        }
        guard !changed.isEmpty else { return }
        if let base = ghostty.appConfig {
            for session in changed where session.tint == nil { session.surfaceView?.updateConfig(base) }
        }
        pushTintedConfigs(to: changed)
        ghostty.tick()
        needsLayout = true     // repaint the tab strip's tint and stripe
        onSessionsChanged?()   // Mission Control repaints the tiles' and cards' color
    }

    /// The store's connections by id, built once per sync: both syncs run on every store notify and
    /// look up every connection pane, so a scan per pane would cost panes × connections each time.
    /// The first of any duplicate id wins, as the scan it replaced did.
    private func connectionsById() -> [UUID: Domain.Connection] {
        Dictionary(store.domainConnections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The connection color a tab shows (#102): its first colored pane's, so the tab holds its color
    /// while focus moves to a local split inside it. Nil for a tab of local shells only.
    private func tabColor(_ tabId: UUID) -> ConnectionColor? {
        trees[tabId]?.leafIDs.lazy.compactMap { self.views[$0]?.tint }.first
    }

    /// The focused pane of the active tab — what keystrokes, the console zoom, and a split target.
    var activeSurfaceView: GhosttySurfaceView? {
        focusedPaneId.flatMap { views[$0]?.surfaceView }
    }

    /// The active tab's current label (its focused pane's title), for the macOS window title (#73).
    var activeTabTitle: String? {
        focusedPaneId.flatMap { views[$0]?.title }
    }

    /// The focused pane id of the active tab, falling back to the tree's first leaf.
    private var focusedPaneId: UUID? {
        guard let tab = tabs.activeID else { return nil }
        return focusedPane[tab] ?? trees[tab]?.firstLeaf
    }

    /// The representative session shown for a tab in the strip (title/dot): its focused pane.
    private func representativeSession(_ tabId: UUID) -> TerminalSession? {
        guard let pane = focusedPane[tabId] ?? trees[tabId]?.firstLeaf else { return nil }
        return views[pane]
    }

    /// Console-only font zoom (⌥⌘+ / ⌥⌘− / ⌥⌘0): adjust just the focused terminal's font via
    /// libghostty's native keybind action, independent of and layered over the global ⌘± zoom. A
    /// no-op when the active tab is the error placeholder (no live surface).
    func zoomActiveTerminalIn() { activeSurfaceView?.runBindingAction("increase_font_size:1") }
    func zoomActiveTerminalOut() { activeSurfaceView?.runBindingAction("decrease_font_size:1") }
    func resetActiveTerminalZoom() { activeSurfaceView?.runBindingAction("reset_font_size") }

    // MARK: Pane splits (#68)

    /// Split the focused pane of the active tab into two, with a fresh local shell as the new pane,
    /// and focus it. `.horizontal` lays them side by side (⌘D / Split Right), `.vertical` stacks them
    /// (⇧⌘D / Split Down). A no-op when libghostty is down.
    func splitFocusedPane(_ axis: SplitAxis) {
        guard available, let tabId = tabs.activeID, let tree = trees[tabId],
              let focused = focusedPane[tabId] ?? trees[tabId]?.firstLeaf else { return }
        let session = makeLocalSession()
        guard session.surfaceView != nil else { return }   // libghostty down → no live surface
        views[session.id] = session
        paneToTab[session.id] = tabId
        trees[tabId] = tree.insertSplit(focused: focused, axis: axis, newLeaf: session.id, newLeafTrailing: true)
        focusedPane[tabId] = session.id
        refresh()
        focusPane(session.id)
        snapshotTabs()
    }

    /// Move focus to the next/previous pane of the active tab (⌘] / ⌘[), cycling and wrapping.
    func focusNeighborPane(_ direction: PaneFocusDirection) {
        guard let tabId = tabs.activeID, let tree = trees[tabId],
              let focused = focusedPane[tabId], let neighbor = tree.focusNeighbor(of: focused, direction) else { return }
        focusedPane[tabId] = neighbor
        refresh()
        focusPane(neighbor)
        snapshotTabs()
    }

    // MARK: Tab lifecycle (public triggers: + button, tab clicks, native ghostty keybindings)

    /// Open a new local-shell tab and focus it (⌘T / the + button).
    func openLocalTab() {
        guard available else { return }
        add(makeLocalSession())
    }

    /// Open a console tab for a connection and focus it: an SSH connection runs `ssh …` in place of
    /// the shell; a local-folder connection starts the shell in that directory. The same builder is
    /// reused to reopen connection tabs on relaunch (`restoreTabs`). An SSH connection's route is
    /// picked first (#138), so the tab appears once that is known: at once without a Tailscale
    /// address, within `ConnectionRoutes.probeTimeout` with one. `opened` runs after the tab is added.
    func openConnection(_ conn: Domain.Connection, opened: (() -> Void)? = nil) {
        guard available else { return }
        let resolve = resolveRoute
        Task { @MainActor [weak self] in
            let route = await Self.route(for: conn, using: resolve)
            guard let self, let session = self.makeConnectionSession(conn, route: route) else { return }
            self.add(session)
            opened?()
        }
    }

    /// The route to dial an SSH connection at, walked through its chain (#138); `nil` for a folder.
    /// `nonisolated` so the launch restore can resolve several connections side by side.
    nonisolated private static func route(for conn: Domain.Connection,
                                          using resolve: ResolveConnectionRouteUseCase) async -> ConnectionRoute? {
        guard case let .ssh(host, port, _) = conn.kind else { return nil }
        let route = await resolve(host: host, tailscaleHost: conn.tailscaleHost, port: port)
        if conn.tailscaleHost != nil {
            Log.shell.notice("route for \(conn.id.uuidString, privacy: .public): \(route.via.rawValue, privacy: .public)")
        }
        return route
    }

    /// Routes for the SSH connections the saved tabs reopen, resolved side by side before
    /// `restoreTabs` builds them. Only a connection with a Tailscale address probes anything.
    func routesForSavedTabs(connections: [Domain.Connection]) async -> [UUID: ConnectionRoute] {
        let saved = store.terminalTabTrees.flatMap(\.leafIDs) + store.terminalTabs
        let savedIds = Set(saved.compactMap { state -> String? in
            if case let .connection(id) = state.kind { return id }
            return nil
        })
        let wanted = connections.filter { savedIds.contains($0.id.uuidString) }
        let resolve = resolveRoute
        return await withTaskGroup(of: (UUID, ConnectionRoute?).self) { group in
            for conn in wanted {
                group.addTask { (conn.id, await Self.route(for: conn, using: resolve)) }
            }
            var routes: [UUID: ConnectionRoute] = [:]
            for await (id, route) in group { routes[id] = route }
            return routes
        }
    }

    /// Build a (wired) session for a connection without inserting it — shared by `openConnection`
    /// and the relaunch restore. Tags the session with the connection id so it can be re-resolved.
    /// `id` is the pane's id: new for a new tab, the existing one when a reconnect (#109) replaces a
    /// dead session in place. `route` is the SSH route picked for it (#138); `nil` dials the main host.
    private func makeConnectionSession(_ conn: Domain.Connection, route: ConnectionRoute?,
                                       id: UUID = UUID()) -> TerminalSession? {
        guard let app = ghostty.app else { return nil }
        let command: String?
        let workingDirectory: String?
        // The busy shell hook reaches a local login shell (a folder tab) through the surface's `env`
        // (ZDOTDIR). SSH can't carry env to the remote shell, so a tmux tab gets the hook a different
        // way: the shim is shipped inside the `ssh` command itself (see `SSHCommand.command`, #96).
        var env: [(String, String)] = []
        var exitStatusFile: URL?
        var tapTarget: AgentTapTarget?
        switch conn.kind {
        case let .ssh(host, port, user):
            let dial = route ?? ConnectionRoute(host: host, via: .direct, hostKeyName: host)
            // Claude Code activity (#137): tag the pane and give its ssh a control socket of its own.
            let controlPath = store.claudeActivity ? Self.prepareControlPath(forPane: id) : nil
            if let controlPath {
                env.append(Self.paneTag(id))
                tapTarget = .ssh(controlPath: controlPath)
            }
            let ssh = SSHCommand.command(host: dial.host, port: port, user: user, custom: conn.customCommand,
                                         busyShim: BusyShellIntegration.remoteShim(enabled: store.terminalBusySpinner),
                                         keepAlive: store.autoReconnect, hostKeyAlias: dial.hostKeyAlias,
                                         controlPath: controlPath)
            if store.autoReconnect {
                // ghostty runs commands under login(1), which hides ssh's exit status; the wrapper
                // writes it to a per-pane file instead (#109).
                let file = Self.exitStatusFile(forPane: id)
                try? FileManager.default.removeItem(at: file)
                env.append((Self.exitStatusVariable, file.path))
                command = SSHCommand.reportingExitStatus(of: ssh, toFileIn: Self.exitStatusVariable)
                exitStatusFile = file
            } else {
                command = ssh
            }
            workingDirectory = nil
        case let .localFolder(path):
            command = nil
            workingDirectory = (path as NSString).expandingTildeInPath
            env = BusyShellIntegration.envVars(enabled: store.terminalBusySpinner, isLocalShell: true)
            if store.claudeActivity {
                env.append(Self.paneTag(id))
                tapTarget = .local
            }
        }
        let surface = GhosttySurfaceView(app: app, command: command,
                                         workingDirectory: workingDirectory, env: env)
        let session = wire(TerminalSession(id: id, view: surface, title: store.tabTitle(for: conn), dot: Status.green,
                                           origin: .connection(conn.id.uuidString), lockTitle: true),
                           surface: surface)
        // A new surface starts on the app config (libghostty clones it); a colored connection's
        // surface gets its tinted background right away (#102).
        session.tint = conn.color
        session.exitStatusFile = exitStatusFile
        session.agentTapTarget = tapTarget
        pushTintedConfigs(to: [session])
        return session
    }

    /// The environment pair that tags a pane for the agent-tap poller (#137); whatever runs in the pane
    /// inherits it, and an SSH pane forwards it to the host with `SendEnv`.
    private static func paneTag(_ id: UUID) -> (String, String) {
        (AgentTap.paneTagVariable, AgentTap.paneTagValue(id))
    }

    /// Where SSH panes' control sockets live (#137): a private folder under Application Support, not
    /// `$TMPDIR`, which macOS sweeps of files older than three days — a long-lived tab would lose its socket.
    private static let controlSocketDirectory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("bosun", isDirectory: true)
        .appendingPathComponent("ssh", isDirectory: true)

    /// The pane's control socket path, ready for a new ssh to listen on: the folder exists (0700) and no
    /// stale socket from a killed ssh blocks it (ssh would quietly skip sharing). Nil when the path would
    /// be too long for ssh (`AgentTap.controlPath`) or the folder can't be made — the pane then opens
    /// exactly as it would with the setting off.
    private static func prepareControlPath(forPane id: UUID) -> String? {
        let directory = controlSocketDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            Log.ghostty.error("claude activity: can't create \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let path = AgentTap.controlPath(directory: directory.path, pane: id) else {
            Log.ghostty.notice("claude activity: control path too long under \(directory.path, privacy: .public); SSH pane opens without it")
            return nil
        }
        try? FileManager.default.removeItem(atPath: path)
        return path
    }

    /// The environment variable naming the file a connection pane's wrapper writes ssh's status to.
    private static let exitStatusVariable = "BOSUN_EXIT_STATUS_FILE"

    private static func exitStatusFile(forPane id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bosun-exit-\(id.uuidString)")
    }

    /// ssh's exit status as the wrapper saved it, or nil when there is none (the wrapper itself was
    /// killed). Reading consumes the file, so a later exit never sees a stale status.
    private static func takeExitStatus(_ file: URL) -> UInt32? {
        defer { try? FileManager.default.removeItem(at: file) }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Jump to another tab (native ⌘1…9 / next / previous / last).
    func gotoTab(_ jump: TabJump) {
        let before = tabs.activeID
        tabs.goto(jump)
        guard tabs.activeID != before else { return }
        refresh()
        focusActive()
        snapshotTabs()
    }

    // MARK: Session plumbing

    /// A live local shell. `id` is the pane's id: new for a new pane, the existing one when a dormant
    /// restored pane starts (#158).
    private func makeLocalSession(id: UUID = UUID()) -> TerminalSession {
        guard let app = ghostty.app else {
            return TerminalSession(id: id, view: TerminalUnavailableView(stage: .application),
                                   title: "terminal", dot: Status.red, origin: .local)
        }
        var env = BusyShellIntegration.envVars(enabled: store.terminalBusySpinner, isLocalShell: true)
        if store.claudeActivity { env.append(Self.paneTag(id)) }   // #137
        let surface = GhosttySurfaceView(app: app, env: env)
        let session = wire(TerminalSession(id: id, view: surface, title: "zsh", dot: Status.green, origin: .local),
                           surface: surface)
        session.agentTapTarget = store.claudeActivity ? .local : nil
        return session
    }

    /// A restored local pane that waits for its first showing (#158, `TerminalRestorePolicy`): its tab,
    /// title and place in the saved layout, with no surface or shell yet. Saved again like any pane. Its
    /// dot is the quiet gray an idle tile shows, not the live green: no shell runs there yet.
    private func makeDormantLocalSession() -> TerminalSession {
        TerminalSession(view: NSView(), title: "zsh", dot: Status.dim, origin: .local, isDormant: true)
    }

    /// Start the waiting panes of every tab on screen (`TerminalRestorePolicy.tabsToStart`): the
    /// active tab in the dock, every tab while Mission Control borrows the panes.
    private func startShownDormantPanes() {
        TerminalRestorePolicy.tabsToStart(in: tabs, missionControl: lendingSurfaces).forEach(startDormantPanes(inTab:))
    }

    /// Start the dormant panes of `tabId` (#158): each gets a live local shell under its own pane id,
    /// keeping its title and title lock. Runs when the tab is shown in the dock (`layout`, `focusPane`)
    /// and, for every tab, when Mission Control borrows the panes. A no-op once every pane runs.
    private func startDormantPanes(inTab tabId: UUID) {
        for paneId in trees[tabId]?.leafIDs ?? [] {
            guard let dormant = views[paneId], dormant.isDormant else { continue }
            let live = makeLocalSession(id: paneId)
            live.title = dormant.title
            live.lockTitle = dormant.lockTitle
            dormant.view.removeFromSuperview()
            views[paneId] = live
        }
    }

    /// Hook a surface's lifecycle/native-action callbacks back to this dock, keyed by session id.
    /// Tab mutations fire from inside ghostty_app_tick, so they're deferred off the tick before
    /// creating/freeing surfaces or spinning a modal.
    private func wire(_ session: TerminalSession, surface: GhosttySurfaceView) -> TerminalSession {
        let id = session.id
        surface.onChildExit = { [weak self] processAlive in
            DispatchQueue.main.async { self?.requestClosePane(id: id, processAlive: processAlive) }
        }
        if surface.waitsOnExit {
            surface.onConnectionExit = { [weak self] exitCode, runtimeMs in
                self?.connectionExited(id: id, exitCode: exitCode, runtimeMs: runtimeMs) ?? false
            }
        }
        surface.onTitleChange = { [weak self] title in
            self?.updateTitle(id: id, title)
        }
        surface.onNewTab = { [weak self] in
            DispatchQueue.main.async { self?.openLocalTab() }
        }
        surface.onCloseTab = { [weak self, weak surface] in
            // ghostty's close-tab keybind (⌘W) acts on the focused *pane*: close it, and only when
            // it's the tab's last pane does the tab itself close (#68). `surface` must stay weak: this
            // closure is stored on that same surface, so a strong capture is a retain cycle that keeps
            // every closed pane's libghostty surface (Metal renderer, IOSurfaces, pty) alive forever.
            DispatchQueue.main.async {
                self?.requestClosePane(id: id, processAlive: surface?.needsConfirmQuit ?? false)
            }
        }
        surface.onGotoTab = { [weak self] jump in
            DispatchQueue.main.async { self?.gotoTab(jump) }
        }
        surface.onBell = { [weak self] in
            DispatchQueue.main.async { self?.bellRang(id: id) }
        }
        surface.onActivity = { [weak self] signal in
            DispatchQueue.main.async { self?.activityChanged(id: id, signal: signal) }
        }
        // An SSH command's folder is on another host (ghostty already drops remote OSC 7 reports), so
        // only local shells report one.
        if !surface.waitsOnExit {
            surface.onPwd = { [weak self] path in
                self?.pwdReported(id: id, path: path)
            }
        }
        surface.onFocus = { [weak self] in
            self?.paneFocused(id: id)
        }
        return session
    }

    /// A local shell reported its folder. Recorded even when unchanged: it arrives at every prompt,
    /// which is how a `git switch` in the same folder gets noticed.
    private func pwdReported(id: UUID, path: String) {
        guard let session = views[id] else { return }
        session.cwd = path
        onPaneSettled?(id)
    }

    /// The folder a pane's shell last reported, for the branch linker; nil for an SSH or closed pane.
    func directory(ofPane id: UUID) -> String? {
        views[id]?.cwd
    }

    /// Set a pane's branch link; Mission Control repaints only when it actually changed.
    func setBranchLink(_ link: BranchLink?, forPane id: UUID) {
        guard let session = views[id], session.branchLink != link else { return }
        session.branchLink = link
        onSessionsChanged?()
    }

    /// Set a pane's Claude Code activity (#137); Mission Control repaints only when what it shows changed.
    func setAgentActivity(_ activity: AgentActivity, forPane id: UUID) {
        guard let session = views[id], session.agentActivity != activity else { return }
        let shownBefore = (session.agentActivity.label, session.agentActivity.tooltip)
        session.agentActivity = activity
        if shownBefore != (activity.label, activity.tooltip) { onSessionsChanged?() }
    }

    /// Drop every pane's branch link (sign-out).
    func clearBranchLinks() {
        let linked = views.values.filter { $0.branchLink != nil }
        guard !linked.isEmpty else { return }
        linked.forEach { $0.branchLink = nil }
        onSessionsChanged?()
    }

    /// A surface rang the bell / posted a notification. Flag the tab only when it's in the
    /// background and the setting is on (the active tab is already on screen — see
    /// `TerminalBellPolicy`). The `!hasBell` guard coalesces a spammy background job into a single
    /// strip repaint; `needsLayout` (not `refresh()`) keeps it to the strip — no parent relayout
    /// or window retitle.
    private func bellRang(id: UUID) {
        guard let session = views[id], let tabId = paneToTab[id],
              TerminalBellPolicy.shouldFlag(isActiveTab: tabId == tabs.activeID && !lendingSurfaces,
                                            enabled: store.terminalBellBadge),
              !session.hasBell else { return }
        session.hasBell = true
        needsLayout = true
        onSessionsChanged?()
    }

    /// A pane became first responder (a click, or `focusPane`). Record it as its tab's focused pane,
    /// move the ring / window title when it's the active tab, and persist the new focus. The single
    /// choke point for "this pane has focus", reached via `GhosttySurfaceView.onFocus` (#68).
    private func paneFocused(id: UUID) {
        guard let tabId = paneToTab[id] else { return }
        // A click straight into a Mission Control tile focuses a pane of any tab: make that tab active.
        if lendingSurfaces, tabs.activeID != tabId {
            tabs.select(tabId)
            onActiveTitleChange?()
        }
        let changed = focusedPane[tabId] != id
        focusedPane[tabId] = id
        guard tabId == tabs.activeID else { return }
        clearBells(inTab: tabId)
        clearDone(paneId: id)
        if changed {
            needsLayout = true            // move the focus ring + relabel the strip's representative
            onActiveTitleChange?()        // the focused pane is the window/title-bar label
            if !isRestoring { snapshotTabs() }
        }
    }

    /// Clear the activity badge on every pane of a tab — the tab is now foreground, so the attention
    /// it asked for is satisfied (#74). Returns whether anything changed.
    @discardableResult
    private func clearBells(inTab tabId: UUID) -> Bool {
        var changed = false
        for paneId in trees[tabId]?.leafIDs ?? [] where views[paneId]?.hasBell == true {
            views[paneId]?.hasBell = false
            changed = true
        }
        if changed { needsLayout = true; onSessionsChanged?() }
        return changed
    }

    /// Clear the "done" mark on a pane that just got focus — you're looking at it now (#103). Per pane,
    /// unlike the bell: each Mission Control tile is one pane.
    private func clearDone(paneId: UUID) {
        guard let session = views[paneId], session.isDone else { return }
        session.isDone = false
        onSessionsChanged?()
    }

    /// How long a tab may stay busy with no further signal before the backstop force-clears it (#94).
    /// Far longer than any interactive command and re-armed on every signal, so it only ever fires
    /// for a genuinely abandoned indicator (a tool that latches busy then goes silent — typically an
    /// `ssh` tab, where our shell hook isn't installed to emit the REMOVE).
    private static let busyBackstop: TimeInterval = 600

    /// A surface reported an activity signal. Reduce it to a busy state via the shared
    /// `TerminalBusyPolicy` rule. Unlike the bell, busy is tracked regardless of the badge setting
    /// and on the active tab too — the `store.terminalBusySpinner` gate is applied at render time in
    /// `tabView`. An *indeterminate* spinner lags `busy` by a short debounce: with the shell hook
    /// (#94) every command flips busy, so a fast `ls` would otherwise flash a spinner; we only show
    /// it once a command has stayed busy past the delay. A *determinate* ring shows immediately — an
    /// explicit percentage is a meaningful report, not the flicker the debounce exists to swallow.
    /// `timedOut` marks the backstop's forced clear, which must not count as finished work (#103).
    private func activityChanged(id: UUID, signal: TerminalBusySignal, timedOut: Bool = false) {
        guard let session = views[id] else { return }
        let new = TerminalBusyPolicy.state(signal)
        rearmBusyTimeout(session, id: id, state: new)
        guard session.busy != new else { return }

        // Whether an indicator was actually on screen before this change — a still-debouncing
        // indeterminate isn't, so flipping it straight to idle (the fast-`ls` case) repaints nothing.
        let wasVisible: Bool
        switch session.busy {
        case .determinate: wasVisible = true
        case .indeterminate: wasVisible = session.busyShown
        case .idle: wasVisible = false
        }

        let wasDone = session.isDone
        let flipped = TerminalBusyPolicy.flipsWorking(from: session.busy, to: new)
        session.isDone = TerminalDonePolicy.next(isDone: session.isDone, wasVisiblyBusy: wasVisible,
                                                 isBusy: new != .idle, isFocused: id == activePaneId,
                                                 timedOut: timedOut)
        session.busy = new
        // Mission Control shows working / not working and the "done" mark; a progress step (OSC 9;4
        // percent) changes neither, and only the tab strip below redraws for it (#154).
        if flipped || session.isDone != wasDone { onSessionsChanged?() }
        if new == .idle { onPaneSettled?(id) }   // a turn ended — it may have switched branches
        session.busyDebounce?.cancel(); session.busyDebounce = nil
        session.busyShown = false

        switch new {
        case .determinate:
            needsLayout = true                       // explicit percentage → show / update at once
        case .indeterminate:
            let work = DispatchWorkItem { [weak self] in
                guard let self, let s = self.views[id], s.busy == .indeterminate, !s.busyShown else { return }
                s.busyShown = true
                self.needsLayout = true
            }
            session.busyDebounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
            if wasVisible { needsLayout = true }     // drop a prior ring now while the spinner debounces
        case .idle:
            if wasVisible { needsLayout = true }     // relayout only if something was on screen
        }
    }

    /// Re-arm (or, when idle, disarm) the stuck-indicator backstop for a session. Called on every
    /// signal — including identical re-pings — so an actively-reporting tab keeps pushing its
    /// deadline out and never trips it; only a tab that goes silent while still busy is force-cleared.
    /// Moves the deadline of the pane's one timer rather than queueing a block per signal (#157).
    private func rearmBusyTimeout(_ session: TerminalSession, id: UUID, state: TerminalBusyState) {
        guard state != .idle else { session.busyBackstop?.disarm(); return }
        let backstop = session.busyBackstop ?? BusyBackstop { [weak self] in
            guard let self, let s = self.views[id], s.busy != .idle else { return }
            self.activityChanged(id: id, signal: .progress(.remove), timedOut: true)   // force-clear via the idle path
        }
        session.busyBackstop = backstop
        backstop.arm(after: Self.busyBackstop, leeway: .seconds(30))
    }

    /// Insert a prepared session as a brand-new single-pane tab (no relayout, no persist); used to
    /// seed the first tab, to open a new tab, and for the never-empty-dock fallback.
    private func register(_ session: TerminalSession) {
        let tabId = UUID()
        views[session.id] = session
        paneToTab[session.id] = tabId
        trees[tabId] = .leaf(session.id)
        focusedPane[tabId] = session.id
        tabs.open(tabId)
    }

    // MARK: Reconnect in place (#109)

    /// A connection pane's `ssh` exited. Called inside the ghostty tick, so it only decides — through
    /// `ConnectionExitPolicy` — and defers the work. `true` means "reconnecting": ghostty skips its
    /// "Process exited" screen. `false` keeps today's behavior, and also ends a reconnect whose attempt
    /// exited normally (the user typed `exit` right after reconnecting).
    private func connectionExited(id: UUID, exitCode reported: UInt32, runtimeMs: UInt64) -> Bool {
        guard let session = views[id] else { return false }
        // ghostty's own code is login(1)'s (always 0); the wrapper's file has ssh's real status.
        let exitCode = session.exitStatusFile.flatMap(Self.takeExitStatus) ?? reported
        let retrying = reconnects[id] != nil
        let outcome = ConnectionExitPolicy.outcome(exitCode: exitCode, runtimeMs: runtimeMs,
                                                   autoReconnect: store.autoReconnect,
                                                   retrying: retrying, networkUp: network.isUp)
        Log.ghostty.notice("connection exit code=\(exitCode) runtimeMs=\(runtimeMs) retrying=\(retrying) network=\(self.network.isUp) → \(String(describing: outcome))")
        guard outcome == .reconnect else {
            if retrying { DispatchQueue.main.async { [weak self] in self?.endReconnect(id) } }
            return false
        }
        // From here the dead surface must never close the pane (ghostty's close callback, a key press).
        session.surfaceView?.onChildExit = nil
        DispatchQueue.main.async { [weak self] in self?.connectionLost(id: id) }
        return true
    }

    /// Keep the pane where it is, show the overlay over its last screen, and schedule the next attempt.
    private func connectionLost(id: UUID) {
        guard let session = views[id], let surface = session.surfaceView else { return }
        surface.detachCallbacks()   // the dead surface stays visible; a key press there must not close the pane
        session.busyDebounce?.cancel()
        session.busyBackstop?.disarm()
        session.busy = .idle
        session.busyShown = false
        session.isDone = false
        session.isReconnecting = true
        session.dot = Status.yellow
        let state = reconnects[id] ?? ReconnectState()
        reconnects[id] = state
        state.settle?.cancel()
        state.settle = nil
        state.pending?.cancel()
        let delay = ReconnectBackoff.delay(attempt: state.attempt)
        state.overlay.onRetry = { [weak self] in self?.attemptReconnect(id: id) }
        state.overlay.onClose = { [weak self] in self?.closePane(id: id) }
        state.overlay.show(on: surface, name: session.title,
                           phase: .waiting(attempt: state.attempt + 1, retryAt: Date().addingTimeInterval(delay)),
                           theme: store.theme)
        let work = DispatchWorkItem { [weak self] in self?.attemptReconnect(id: id) }
        state.pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        needsLayout = true
        onSessionsChanged?()
    }

    /// Start a fresh `ssh` for the pane and swap it in under the same pane id: same tab, same Mission
    /// Control tile and slot, same saved state. A connection deleted meanwhile just closes the pane.
    /// The route is picked again first (#138), so a Mac that moved between home and elsewhere
    /// reconnects over whichever address answers now.
    private func attemptReconnect(id: UUID) {
        guard let state = reconnects[id], !state.resolvingRoute, let old = views[id],
              case let .connection(connId) = old.origin else { return }
        state.pending?.cancel()
        state.pending = nil
        guard let conn = store.domainConnections.first(where: { $0.id.uuidString == connId }) else {
            Log.ghostty.notice("reconnect: connection \(connId, privacy: .public) is gone; closing the pane")
            closePane(id: id)
            return
        }
        if let surface = old.surfaceView {
            state.overlay.show(on: surface, name: old.title, phase: .connecting, theme: store.theme)
        }
        state.resolvingRoute = true
        let resolve = resolveRoute
        Task { @MainActor [weak self] in
            let route = await Self.route(for: conn, using: resolve)
            state.resolvingRoute = false
            // The pane may have been closed, or have stopped reconnecting, while the route was picked.
            guard let self, self.reconnects[id] === state, self.views[id] === old else { return }
            self.replaceReconnectingPane(id: id, old: old, conn: conn, route: route, state: state)
        }
    }

    /// The second half of `attemptReconnect`, once the route is known: build the fresh session and
    /// swap it in.
    private func replaceReconnectingPane(id: UUID, old: TerminalSession, conn: Domain.Connection,
                                         route: ConnectionRoute?, state: ReconnectState) {
        guard let fresh = makeConnectionSession(conn, route: route, id: id), let surface = fresh.surfaceView else {
            Log.ghostty.notice("reconnect: no surface for \(conn.id.uuidString, privacy: .public); closing the pane")
            closePane(id: id)
            return
        }
        state.attempt += 1
        fresh.title = old.title
        fresh.agentActivity = old.agentActivity
        fresh.isReconnecting = true
        fresh.dot = Status.yellow
        let wasFocused = focusedPaneId == id
        old.view.removeFromSuperview()   // the last strong ref after `views[id]` → the dead surface is freed
        views[id] = fresh
        state.overlay.show(on: surface, name: fresh.title, phase: .connecting, theme: store.theme)
        refresh()
        // The dock installs the new surface in layout; Mission Control re-hosts it in its tile and puts
        // keyboard focus back on the active pane itself (`ensureKeyboardFocus`).
        if wasFocused, !lendingSurfaces { focusPane(id) }
        // An attempt that stays up this long has connected (or is asking for a password): done.
        let settle = DispatchWorkItem { [weak self] in self?.endReconnect(id) }
        state.settle = settle
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reconnectSettleDelay, execute: settle)
    }

    /// How long a reconnect attempt must stay up before the overlay goes away.
    private static let reconnectSettleDelay: TimeInterval = 3

    /// The network is back: every pane waiting out its backoff tries now.
    private func retryWaitingPanesNow() {
        for (id, state) in reconnects where state.pending != nil { attemptReconnect(id: id) }
    }

    /// Stop reconnecting a pane — it reconnected, exited normally, or is closing.
    private func endReconnect(_ id: UUID) {
        guard let state = reconnects.removeValue(forKey: id) else { return }
        state.pending?.cancel()
        state.settle?.cancel()
        state.overlay.dismiss()
        if let session = views[id] {
            session.isReconnecting = false
            session.dot = Status.green
        }
        needsLayout = true
        onSessionsChanged?()
    }

    // MARK: Persistence (reopen tabs on relaunch)

    /// Save the open tabs (order + which is active) so they reopen next launch. Called after every
    /// tab mutation; `register` deliberately doesn't, so the launch seed never overwrites the saved
    /// set before `restoreTabs` runs.
    private func snapshotTabs() {
        guard available, !isRestoring else { return }
        var treeStates: [SplitNode<TerminalTabState>] = []
        var representatives: [TerminalTabState] = []
        for tabId in tabs.ids {
            guard let tree = trees[tabId] else { continue }
            treeStates.append(tree.mapLeaves { paneId in self.tabState(forPane: paneId) })
            // One representative (focused) leaf per tab so an older build still reopens the tabs.
            let repPane = focusedPane[tabId] ?? tree.firstLeaf
            representatives.append(tabState(forPane: repPane))
        }
        store.terminalTabTrees = treeStates
        store.terminalTabs = representatives
        // The active pane (and so the active tab) keyed by its leaf id.
        store.activeTerminalTabId = tabs.activeID.flatMap { focusedPane[$0]?.uuidString }
        store.persist()
    }

    /// The persisted shape of one pane (`TerminalTabState`) — local vs. connection, its title + lock.
    private func tabState(forPane paneId: UUID) -> TerminalTabState {
        let session = views[paneId]
        let id = paneId.uuidString
        switch session?.origin ?? .local {
        case .local:
            return TerminalTabState(id: id, kind: .local, title: session?.title ?? "", locked: session?.lockTitle ?? false)
        case .connection(let connId):
            return TerminalTabState(id: id, kind: .connection(id: connId),
                                    title: session?.title ?? "", locked: session?.lockTitle ?? false)
        }
    }

    /// Reopen the saved tabs at launch (called once connections are loaded). Local shells are
    /// re-seeded — in the classic layout only once their tab is first shown, until then they're
    /// dormant panes (#158); connection tabs are re-resolved by id and reconnected (re-running their SSH /
    /// folder command). Each tab's saved name is restored — a renamed local tab also restores its
    /// title lock so the shell can't overwrite it (#30); connection tabs stay locked (#29). The tab
    /// that was active is re-selected by its saved id, so a dropped earlier tab doesn't shift it. A
    /// tab whose connection was deleted is skipped, and an all-unresolved or never-saved set falls
    /// back to a single local shell so the dock is never empty.
    func restoreTabs(connections: [Domain.Connection], routes: [UUID: ConnectionRoute] = [:]) {
        guard available else { return }
        // Prefer the per-tab pane trees (#68); fall back to the legacy flat list (one un-split tab
        // per entry) from a pre-#68 build. Nothing saved → persist the seed.
        let savedTrees = store.terminalTabTrees
        let savedFlat = store.terminalTabs
        guard !savedTrees.isEmpty || !savedFlat.isEmpty else { snapshotTabs(); return }
        let persisted = savedTrees.isEmpty ? savedFlat.map { SplitNode.leaf($0) } : savedTrees

        isRestoring = true

        // Drop the seeded session(s) and rebuild from the saved layout.
        for session in views.values { session.view.removeFromSuperview() }
        views.removeAll(); paneToTab.removeAll(); trees.removeAll(); focusedPane.removeAll()
        tabs = TerminalTabs<UUID>()

        let savedActiveId = store.activeTerminalTabId
        var activeTab: UUID?
        let connById = Dictionary(connections.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })

        for stateTree in persisted {
            let tabId = UUID()
            var activePane: UUID?
            // Rebuild a live session per leaf; a leaf whose connection was deleted maps to nil and is
            // pruned by `compacted`, collapsing its sibling up (#68).
            let liveTree = stateTree.mapLeaves { state -> UUID? in
                let session: TerminalSession?
                // A local shell in the classic layout waits until its tab is shown (#158).
                let waits = TerminalRestorePolicy.defersSurface(kind: state.kind, missionControl: lendingSurfaces)
                switch state.kind {
                case .local: session = waits ? makeDormantLocalSession() : makeLocalSession()
                case .connection(let id): session = connById[id].flatMap { makeConnectionSession($0, route: routes[$0.id]) }
                }
                guard let session else { return nil }   // connection was deleted
                if !state.title.isEmpty { session.title = state.title }
                if case .local = state.kind { session.lockTitle = state.locked }   // connection tabs stay locked
                views[session.id] = session
                paneToTab[session.id] = tabId
                if state.id == savedActiveId { activePane = session.id }
                return session.id
            }.compacted()
            guard let liveTree else { continue }   // every pane's connection was deleted
            trees[tabId] = liveTree
            let focus = activePane.flatMap { liveTree.contains($0) ? $0 : nil } ?? liveTree.firstLeaf
            focusedPane[tabId] = focus
            tabs.open(tabId)
            if activePane != nil { activeTab = tabId }
        }
        if tabs.isEmpty { register(makeLocalSession()) }   // every saved connection was deleted

        // Re-select the tab that was active; if it was dropped, fall back to the first surviving tab.
        if let activeTab { tabs.select(activeTab) }
        else if let first = tabs.ids.first { tabs.select(first) }
        isRestoring = false
        refresh()
        focusActive()
        snapshotTabs()   // re-persist with fresh session ids, dropping any panes that couldn't be resolved
    }

    private func add(_ session: TerminalSession) {
        register(session)
        refresh()
        focusActive()
        snapshotTabs()
    }

    private func updateTitle(id: UUID, _ title: String) {
        guard let session = views[id],
              let resolved = TerminalTitlePolicy.resolved(incoming: title, current: session.title,
                                                          locked: session.lockTitle) else { return }
        session.title = resolved
        // The strip shows only each tab's representative pane (#149): a background split's title
        // (often a ticking agent spinner) reaches Mission Control alone and costs no layout pass.
        if let tabId = paneToTab[id], representativeSession(tabId) === session {
            needsLayout = true   // relabel the tab strip; no surface churn
        }
        onSessionsChanged?()
        // Only the active tab's *focused* pane drives the window/title-bar label.
        if let tabId = paneToTab[id], tabId == tabs.activeID, focusedPane[tabId] == id { onActiveTitleChange?() }
    }

    /// Recompute every open connection pane's title from the store — a connection rename, a folder
    /// rename, a connection moving between folders, or the folder-prefix preference toggling (#99).
    /// Connection tabs lock their title (#29), so the server/OSC path can't touch it; the composed
    /// "Folder/connection" (see `Store.tabTitle`) has to be pushed here directly. Idempotent — a
    /// no-op when nothing changed. Relabels the strip, re-titles the window, and re-persists so the
    /// label survives relaunch.
    func relabelConnectionTabs() {
        let connections = connectionsById()
        var changed = false
        for session in views.values {
            guard case let .connection(connId) = session.origin,
                  let conn = UUID(uuidString: connId).flatMap({ connections[$0] })
            else { continue }
            let title = store.tabTitle(for: conn)
            if session.title != title { session.title = title; changed = true }
        }
        guard changed else { return }
        needsLayout = true       // relabel the tab strip; no surface churn
        onActiveTitleChange?()   // the active pane may be one of these → re-title the window
        snapshotTabs()           // persist the new label
    }

    // MARK: Closing panes / tabs (#68)

    /// Close one pane (its ghostty ⌘W, or a shell exit). When it's the tab's last pane, the tab
    /// closes too. Confirms first when the pane's process is still running.
    private func requestClosePane(id paneId: UUID, processAlive: Bool) {
        guard views[paneId] != nil else { return }   // already gone
        if TerminalClosePolicy.shouldConfirmClose(processAlive: processAlive),
           !confirmClose(message: "Close this terminal?") { return }
        closePane(id: paneId)
    }

    /// Close a whole tab (its × button). Confirms when *any* of its panes has a running process.
    func requestCloseTab(id tabId: UUID) {
        guard trees[tabId] != nil else { return }
        let alive = (trees[tabId]?.leafIDs ?? []).contains { views[$0]?.surfaceView?.needsConfirmQuit == true }
        if TerminalClosePolicy.shouldConfirmClose(processAlive: alive),
           !confirmClose(message: "Close this terminal tab?") { return }
        closeTab(tabId)
    }

    private func confirmClose(message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "A process is still running."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func freePane(_ paneId: UUID) {
        endReconnect(paneId)
        if let file = views[paneId]?.exitStatusFile { try? FileManager.default.removeItem(at: file) }
        // A killed ssh leaves its control socket behind (#137).
        if case let .ssh(controlPath)? = views[paneId]?.agentTapTarget { try? FileManager.default.removeItem(atPath: controlPath) }
        views[paneId]?.view.removeFromSuperview()   // drops the last strong ref → deinit frees the surface
        views[paneId] = nil
        paneToTab[paneId] = nil
    }

    private func closePane(id paneId: UUID) {
        guard let tabId = paneToTab[paneId], let tree = trees[tabId] else { return }
        let wasFocused = (focusedPane[tabId] ?? tree.firstLeaf) == paneId
        let neighbor = tree.focusNeighbor(of: paneId, .next)   // a survivor, or nil if it was the only pane
        freePane(paneId)
        guard let newTree = tree.remove(paneId) else { finishCloseTab(tabId); return }   // last pane → close tab
        trees[tabId] = newTree
        let focus = wasFocused ? (neighbor ?? newTree.firstLeaf) : (focusedPane[tabId] ?? newTree.firstLeaf)
        focusedPane[tabId] = focus
        refresh()
        focusPane(focus)
        snapshotTabs()
    }

    private func closeTab(_ tabId: UUID) {
        for paneId in trees[tabId]?.leafIDs ?? [] { freePane(paneId) }
        finishCloseTab(tabId)
    }

    /// Drop a tab's remaining state and re-activate/refresh. Never leaves the dock empty (so the last
    /// `exit` never quits the app).
    private func finishCloseTab(_ tabId: UUID) {
        trees[tabId] = nil
        focusedPane[tabId] = nil
        tabs.close(tabId)   // picks the next active per the tested rule
        if tabs.isEmpty, available {
            add(makeLocalSession())   // `add` snapshots
            return
        }
        refresh()
        focusActive()
        snapshotTabs()
    }

    private func selectTab(_ tabId: UUID) {
        guard tabs.activeID != tabId else { return }
        tabs.select(tabId)
        refresh()
        focusActive()
        snapshotTabs()
    }

    // MARK: Inline rename (#30)

    /// A single click selects the tab; a second click on the same tab within the system
    /// double-click interval renames it. Timed here on the container (which survives the strip
    /// rebuild) rather than via the row's `clickCount`, the same reason as `ConnectionRailView`.
    private func handleTabClick(id: UUID) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastTabClickId == id, now - lastTabClickAt <= NSEvent.doubleClickInterval {
            lastTabClickId = nil
            beginRename(id: id)
        } else {
            lastTabClickId = id
            lastTabClickAt = now
            selectTab(id)
        }
    }

    /// Enter edit mode on a tab: rebuild the strip so `tabView` swaps that tab's label for an
    /// editable field (focused + select-all happens once it's in the view tree).
    private func beginRename(id tabId: UUID) {
        guard representativeSession(tabId) != nil else { return }
        lastTabClickId = nil
        editingTabId = tabId
        needsLayout = true
    }

    /// Commit the edited name: lock the tab so the shell/server can't overwrite it, persist, and
    /// rebuild. Idempotent — clears edit state first, so the end-editing notification that follows
    /// the rebuild is a no-op (no double-commit between Return/Esc and focus-loss).
    private func commitRename() {
        guard let id = editingTabId, let session = representativeSession(id) else { return }
        let draft = editField?.stringValue ?? ""
        editingTabId = nil
        editField = nil
        if let title = TerminalTitlePolicy.renamed(to: draft) {
            session.title = title
            session.lockTitle = true
            snapshotTabs()
        }
        refresh()
        focusActive()
    }

    /// Abandon the edit (Esc): keep the old title, leave the lock untouched, rebuild.
    private func cancelRename() {
        guard editingTabId != nil else { return }
        editingTabId = nil
        editField = nil
        refresh()
        focusActive()
    }

    /// Focus the active tab's focused pane (the common path for open/close/select/goto/restore/rename).
    private func focusActive() {
        guard let pane = focusedPaneId else { return }
        focusPane(pane)
    }

    /// Make `paneId`'s surface first responder, recording it as its tab's focused pane and clearing
    /// the tab's activity badge (#74). Used for both the active-tab focus paths and the split / focus-
    /// move actions (#68).
    private func focusPane(_ paneId: UUID) {
        // A restored pane shown for the first time starts here, before it can take focus (#158).
        if let tabId = paneToTab[paneId] { startDormantPanes(inTab: tabId) }
        guard let view = views[paneId]?.surfaceView else { return }
        if let tabId = paneToTab[paneId] { focusedPane[tabId] = paneId }
        // On the open-tab (#75), split, and restore paths the surface is attached to the window only
        // inside layout() (deferred to the display cycle), so it isn't in the window yet when we focus
        // it — and makeFirstResponder on an unattached view is a no-op, leaving the window with no
        // first responder, so the first keystroke beeps ("can't type until you click"). refresh() just
        // armed needsLayout; run that pending layout now so the surface is added + sized
        // (viewDidMoveToWindow) before we make it first responder. Deferring via DispatchQueue.main.async
        // does NOT work: CFRunLoop drains the main queue before the layout/CA-commit observer, so the
        // surface still wouldn't be installed.
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(view)
        // The single choke point every focus path funnels through, so clearing the tab's badge here
        // covers click / ⌘-number / next-prev / open / close / restore / rename / split (#74).
        if let tabId = paneToTab[paneId] { clearBells(inTab: tabId) }
        clearDone(paneId: paneId)
    }

    private func refresh() {
        needsLayout = true
        onRelayout?()
        onSessionsChanged?()   // a pane may have opened or closed → Mission Control re-tiles
        onActiveTitleChange?()   // active tab may have changed (open/close/select/goto/restore) → retitle window
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        // While Mission Control borrows the surfaces the dock is hidden: its strip and panes would be
        // rebuilt for nothing. Turning lending off sets `needsLayout`, so it catches up on switch-back.
        guard !lendingSurfaces else { return }
        let t = store.theme
        let w = bounds.width, h = bounds.height
        layer?.backgroundColor = t.termBg.cgColor
        // The active tab is on screen: any of its restored panes still waiting start (#158). Every
        // path that changes the active tab also focuses it, which already did; this is the backstop.
        startShownDormantPanes()

        // Keep every pane surface, the pooled divider grips + focus ring, and the tab strip, which
        // `layoutTabBar` replaces itself when it must rebuild. The detail↔terminal resize grip lives on
        // the split container (#84); the in-tab pane dividers are managed separately in `layoutPanes`.
        var keep = Set(views.values.map { ObjectIdentifier($0.view) })
        keep.insert(ObjectIdentifier(focusRing))
        for handle in dividerHandles.values { keep.insert(ObjectIdentifier(handle)) }
        if let tabBar { keep.insert(ObjectIdentifier(tabBar)) }
        subviews.filter { !keep.contains(ObjectIdentifier($0)) }.forEach { $0.removeFromSuperview() }
        var addedSurface = false
        for session in views.values where session.view.superview !== self {
            addSubview(session.view)
            addedSurface = true
        }

        // The dock fills its whole frame: tab bar across the top, the active tab's pane tree below. The
        // detail↔terminal divider is owned and drawn by `CenterColumnView` (#84), not carved off here.
        let content = NSRect(x: 0, y: 0, width: w, height: h)
        let barH: CGFloat = z(32)
        let paneArea = NSRect(x: 0, y: content.minY + barH, width: w, height: max(0, content.maxY - content.minY - barH))
        layoutPanes(in: paneArea)

        // The strip is rebuilt only when what it draws changed (#149). Layout runs on every store
        // notify, every shown title tick, bell, busy change and divider-drag frame; most change nothing
        // here, and a title change alone is re-texted in place by `relabelTabs`.
        let inputs = stripInputs(width: content.width)
        let changed = stripGate.shouldRebuild(for: inputs)
        if changed || tabBar?.superview !== self || !relabelTabs(barH: barH) {
            layoutTabBar(inputs, x: content.minX, y: content.minY, barH: barH)
        } else if addedSurface, let tabBar {
            addSubview(tabBar)   // re-add → frontmost: the strip stays above a surface added this pass
        }
    }

    // MARK: Tab strip gate (#149)

    /// One tab as the strip draws it, title aside: its representative pane's dot and busy indicator,
    /// whether any of its panes rang the bell, and its connection color (its first colored pane's).
    private struct StripTab: Equatable {
        let id: UUID
        let dot: NSColor
        let indicator: TerminalTabIndicator
        let hasBell: Bool
        let color: ConnectionColor?
    }

    /// Everything `layoutTabBar` draws from except the tabs' titles, which `relabelTabs` brings up to
    /// date in place. `layoutTabBar` and `tabView` read these values rather than the live state, so the
    /// strip can't show something the gate doesn't compare. A miss here is a stale-strip bug.
    private struct StripInputs: Equatable {
        /// Every color the strip paints (`Theme.named` is a pure function of the key).
        let themeKey: String
        /// `uiScale`: the bar height, every inset and font, and so every tab's width.
        let scale: CGFloat
        let width: CGFloat
        let available: Bool
        /// The tabs in strip order. A tab without a pane is left out, as the strip leaves it out.
        let tabs: [StripTab]
        let activeTabId: UUID?
        let editingTabId: UUID?
        /// The quick-snap chevron's glyph: the split axis and whether the terminal is at its large size.
        let splitAxis: SplitAxis
        let chevronLarge: Bool
    }

    private func stripInputs(width: CGFloat) -> StripInputs {
        let shown = tabs.ids.compactMap { tabId -> StripTab? in
            guard let session = representativeSession(tabId) else { return nil }
            let indicator = TerminalBusyPolicy.indicator(for: session.busy, spinnerShown: session.busyShown,
                                                         enabled: store.terminalBusySpinner)
            return StripTab(id: tabId, dot: session.dot, indicator: indicator,
                            hasBell: tabHasBell(tabId), color: tabColor(tabId))
        }
        return StripInputs(themeKey: store.themeKey, scale: uiScale, width: width, available: available,
                           tabs: shown, activeTabId: tabs.activeID, editingTabId: editingTabId,
                           splitAxis: store.splitAxis, chevronLarge: terminalIsLarge)
    }

    /// Whether the terminal is at its large size, which the quick-snap chevron toggles: past 500pt in a
    /// vertical split, past 60% of the width in a horizontal one.
    private var terminalIsLarge: Bool {
        store.splitAxis == .vertical ? store.terminalHeight > 500 : Double(store.terminalFraction) > 0.6
    }

    /// One built strip tab: its row, the views whose frames follow the tab's width (see `placeTab`),
    /// and the title it was laid out for, which `relabelTabs` compares against.
    private struct TabRow {
        let row: ClickRow
        /// The tab's label, or its rename editor (#30) while `renaming`.
        let name: NSTextField
        let renaming: Bool
        let wash: NSView?
        let stripe: NSView?
        let underline: NSView
        let grip: NSView?
        let close: NSView
        let separator: NSView
        var title: String
    }

    /// Bring the strip's titles up to date without rebuilding it (#149): re-text each tab whose shown
    /// title changed, then re-place every tab at its width, and the `+` button after them. A rename
    /// editor keeps its draft. Returns false, changing nothing, when a title changed mid-drag: the drag
    /// owns the rows' positions, so the caller rebuilds the strip, as every pass did before #149.
    private func relabelTabs(barH: CGFloat) -> Bool {
        let retitled = tabRows.compactMap { tabId, built -> (UUID, String)? in
            guard let title = representativeSession(tabId)?.title, title != built.title else { return nil }
            return (tabId, title)
        }
        guard !retitled.isEmpty else { return true }
        guard draggingTabId == nil, let doc = tabDoc, let plus = tabPlus else { return false }
        for (tabId, title) in retitled {
            tabRows[tabId]?.title = title
            if let built = tabRows[tabId], !built.renaming { built.name.stringValue = title }
        }
        var x: CGFloat = 0
        for tabId in tabs.ids {
            guard let built = tabRows[tabId] else { continue }
            let tw = tabWidth(for: built.title)
            placeTab(built, x: x, width: tw, barH: barH)
            x += tw
        }
        placePlus(plus, doc: doc, tabsEnd: x, barH: barH)
        return true
    }

    /// Lay out the active tab's panes within `area` from its `SplitNode` tree, host one resize grip
    /// per divider, and outline the focused pane. Every other tab's panes are hidden in place so their
    /// libghostty Metal layers survive the switch (#68).
    private func layoutPanes(in area: NSRect) {
        let activeTab = tabs.activeID
        for (paneId, session) in views where paneToTab[paneId] != activeTab { session.view.isHidden = true }

        guard let activeTab, let tree = trees[activeTab] else { focusRing.isHidden = true; return }
        let rect = SplitRect(minX: Double(area.minX), minY: Double(area.minY),
                             width: Double(area.width), height: Double(area.height))
        let gap = Double(z(6))
        // Dim the unfocused panes of a split tab (Ghostty's `unfocused-split-opacity`), unless turned
        // off or the tab has a single pane (then everything is at full opacity).
        let multiPane = tree.leafCount > 1
        let focused = focusedPane[activeTab] ?? tree.firstLeaf
        let dim = multiPane && store.terminalDimUnfocused

        var framesByPane: [UUID: NSRect] = [:]
        for (paneId, frame) in tree.frames(in: rect, divider: gap) {
            guard let session = views[paneId] else { continue }
            let rect = NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)
            session.view.isHidden = false
            session.view.frame = rect
            session.view.alphaValue = (dim && paneId != focused) ? Self.unfocusedPaneOpacity : 1.0
            framesByPane[paneId] = rect
        }

        layoutDividers(tree.dividers(in: rect, divider: gap))
        layoutFocusRing(tabId: activeTab, multiPane: multiPane, framesByPane: framesByPane)
    }

    /// The opacity of an unfocused pane when dimming is on — Ghostty's `unfocused-split-opacity`
    /// default (#68).
    private static let unfocusedPaneOpacity: CGFloat = 0.7

    /// Pool one `PaneDividerHandle` per divider (keyed by path so the dragged one persists across the
    /// per-frame relayout), position its fat seam-centered hit-zone, and draw the thin visible seam.
    private func layoutDividers(_ dividers: [SplitDivider]) {
        let t = store.theme
        let hit = z(12)
        var live = Set<String>()
        for divider in dividers {
            let key = pathKey(divider.path)
            live.insert(key)
            let handle = dividerHandles[key] ?? {
                let new = PaneDividerHandle(); configureDividerHandle(new); dividerHandles[key] = new; return new
            }()
            handle.path = divider.path
            handle.extent = divider.extent
            handle.axis = divider.axis
            let seam = divider.rect
            switch divider.axis {
            case .horizontal:
                let cx = CGFloat(seam.minX + seam.width / 2)
                handle.frame = NSRect(x: cx - hit / 2, y: CGFloat(seam.minY), width: hit, height: CGFloat(seam.height))
            case .vertical:
                let cy = CGFloat(seam.minY + seam.height / 2)
                handle.frame = NSRect(x: CGFloat(seam.minX), y: cy - hit / 2, width: CGFloat(seam.width), height: hit)
            }
            addSubview(handle)   // re-add → frontmost, above the surfaces
            handle.subviews.forEach { $0.removeFromSuperview() }
            let line = BoxView(bg: t.line2)
            switch divider.axis {
            case .horizontal: line.frame = NSRect(x: (hit - z(1)) / 2, y: 0, width: z(1), height: handle.frame.height)
            case .vertical: line.frame = NSRect(x: 0, y: (hit - z(1)) / 2, width: handle.frame.width, height: z(1))
            }
            handle.addSubview(line)
            window?.invalidateCursorRects(for: handle)
        }
        for (key, handle) in dividerHandles where !live.contains(key) {
            handle.removeFromSuperview(); dividerHandles[key] = nil
        }
    }

    /// Set the drag closures on a freshly-pooled divider grip once. They read the grip's current
    /// `path`/`extent`/`axis` (refreshed each layout) and capture the gesture's start fraction once so
    /// the direction can't flip mid-drag (#65); the seam moves live and persists on release.
    private func configureDividerHandle(_ handle: PaneDividerHandle) {
        handle.onBegin = { [weak self, weak handle] in
            guard let self, let handle, let tab = self.tabs.activeID else { return }
            self.dragTabId = tab
            self.dragPath = handle.path
            self.dragExtent = max(1, handle.extent)
            self.dragSign = (handle.axis == .horizontal) ? 1 : -1
            self.dragFloor = (handle.axis == .horizontal) ? SplitLayout.minPane : SplitLayout.minTerminalHeight
            self.dragStartFraction = self.trees[tab]?.fraction(at: handle.path) ?? 0.5
        }
        handle.onDrag = { [weak self] delta in
            guard let self, let tab = self.dragTabId, let tree = self.trees[tab] else { return }
            let raw = self.dragStartFraction + self.dragSign * Double(delta) / self.dragExtent
            let clamped = SplitLayout.clampFraction(raw, total: self.dragExtent, minPane: self.dragFloor)
            self.trees[tab] = tree.setFraction(at: self.dragPath, to: clamped)
            self.needsLayout = true
        }
        handle.onEnd = { [weak self] in self?.snapshotTabs() }
    }

    /// Outline the focused pane when a tab is split; hide the ring for a single-pane tab so the
    /// common case looks unchanged. The ring is click-through (`PaneFocusRingView`) so it never
    /// blocks the surface beneath it.
    private func layoutFocusRing(tabId: UUID, multiPane: Bool, framesByPane: [UUID: NSRect]) {
        guard store.terminalFocusRing, multiPane, let focused = focusedPane[tabId] ?? trees[tabId]?.firstLeaf,
              let frame = framesByPane[focused] else { focusRing.isHidden = true; return }
        focusRing.isHidden = false
        focusRing.frame = frame
        focusRing.layer?.borderColor = Status.green.cgColor
        focusRing.layer?.borderWidth = z(1.5)
        focusRing.layer?.cornerRadius = z(2)
        addSubview(focusRing)   // re-add → frontmost
    }

    private func pathKey(_ path: [Int]) -> String { path.map(String.init).joined(separator: ".") }

    /// Build the tab strip from `inputs` and swap it in for the old one.
    private func layoutTabBar(_ inputs: StripInputs, x: CGFloat, y: CGFloat, barH: CGFloat) {
        // Carry the strip's horizontal scroll offset over to the new one. Read before the old bar (and
        // its scroll view) goes — mirrors `RepoPanelView`'s `priorListOffset`.
        let priorOffset = tabScroll?.contentView.bounds.origin
        tabBar?.removeFromSuperview()

        let t = store.theme
        let w = inputs.width
        let bar = FlippedView(frame: NSRect(x: x, y: y, width: w, height: barH))
        bar.wantsLayer = true
        bar.layer?.backgroundColor = t.panel.cgColor
        let topB = BoxView(bg: t.line); topB.frame = NSRect(x: 0, y: 0, width: w, height: z(1)); bar.addSubview(topB)
        let botB = BoxView(bg: t.line2); botB.frame = NSRect(x: 0, y: barH - z(1), width: w, height: z(1)); bar.addSubview(botB)

        if inputs.available {
            // Tabs + the `+` button live in a scrolling document so they stay reachable when they
            // overflow the window width (#21). The doc is inset to clear the pinned resize chevron.
            // `AutoHideScrollView` floats its own slim indicator instead of an AppKit scroller (which
            // would reserve a band that clips each tab's bottom underline). It stays hidden at rest and
            // reveals only while scrolling, fading ~1s after. (#21 follow-up)
            let scroll = AutoHideScrollView(frame: NSRect(x: 0, y: 0, width: w - z(36), height: barH))
            scroll.drawsBackground = false
            scroll.knobColor = t.txt4
            scroll.horizontalScrollElasticity = .allowed
            scroll.verticalScrollElasticity = .none

            let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: w - z(36), height: barH))
            var x: CGFloat = 0
            var activeRect: NSRect?
            tabRows.removeAll()   // rebuilt with the strip; keyed by tab id for the drag reflow (#87)
            for tab in inputs.tabs {
                let title = representativeSession(tab.id)?.title ?? ""
                let tw = tabWidth(for: title)
                let built = tabView(tab, title: title, inputs: inputs, x: x, width: tw, barH: barH)
                tabRows[tab.id] = built
                doc.addSubview(built.row)
                if tab.id == inputs.activeTabId { activeRect = NSRect(x: x, y: 0, width: tw, height: barH) }
                x += tw
            }
            tabDoc = doc
            // New local tab. Trailing slack keeps the `+` off the right edge of the document.
            let plus = ClickRow(bg: nil)
            plus.hoverColor = t.hover
            plus.onClick = { [weak self] in self?.openLocalTab() }
            placePlus(plus, doc: doc, tabsEnd: x, barH: barH)
            let pl = label("+", sys(15), t.txt4, align: .center)
            pl.frame = plus.bounds; plus.addSubview(pl)
            doc.addSubview(plus)
            tabPlus = plus
            scroll.documentView = doc
            bar.addSubview(scroll)
            tabScroll = scroll

            // Restore the user's manual scroll across a plain repaint (e.g. an OSC title relabel), then
            // bring the active tab into view only when it actually changed — so manual scrolling sticks.
            if let off = priorOffset {
                let maxX = max(0, doc.frame.width - scroll.contentView.bounds.width)
                scroll.contentView.scroll(to: NSPoint(x: min(off.x, maxX), y: 0))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            if let active = inputs.activeTabId, let rect = activeRect, active != lastFocusedTabId {
                lastFocusedTabId = active
                DispatchQueue.main.async { [weak doc] in doc?.scrollToVisible(rect.insetBy(dx: -z(24), dy: 0)) }
            } else if inputs.activeTabId == nil {
                lastFocusedTabId = nil
            }
            // Resting state: the indicator is invisible until the user actually scrolls (the programmatic
            // scrolls above don't go through `scrollWheel`, so they leave it hidden).
            scroll.hideKnobNow()
        } else {
            let nm = label("terminal unavailable", sys(11.5), t.txt3)
            nm.frame = NSRect(x: z(14), y: z(8), width: w - z(28), height: z(16)); bar.addSubview(nm)
        }

        // Quick-snap chevron pinned at the far right, OUTSIDE the scroll view so it's never scrolled
        // off. There's no duplicate status text here anymore — each tab already carries its own title,
        // and the old right-aligned status label sat on top of the rightmost tab's × button. The glyph
        // and the snap target follow the active split axis: grow/shrink the height in a vertical split,
        // the width fraction in a horizontal one.
        let wideFraction = 0.7
        let isLarge = inputs.chevronLarge
        // An SF Symbol chevron, not a Unicode arrowhead: ⌃/⌄ sit at the top/bottom of their line box
        // (so ⌄ always reads low), whereas the symbol's glyph is centered in its own bounds and an
        // NSImageView then centers that in the button — the same way the titlebar icons align.
        let symbol = inputs.splitAxis == .vertical ? (isLarge ? "chevron.down" : "chevron.up")
                                                   : (isLarge ? "chevron.right" : "chevron.left")
        // Mirror the `+` new-tab button: a 22×(barH-10) hit target at y=5 with the same hover fill.
        let chevBtn = ClickRow(bg: nil)
        chevBtn.hoverColor = t.hover
        chevBtn.frame = NSRect(x: w - z(30), y: z(5), width: z(22), height: barH - z(10))
        let chev = NSImageView(frame: chevBtn.bounds)
        chev.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        chev.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: z(11), weight: .semibold)
        chev.contentTintColor = t.txt3
        chev.imageScaling = .scaleNone            // render at the configured size, centered in the button
        chevBtn.addSubview(chev)
        chevBtn.onClick = { [weak self] in
            guard let self else { return }
            switch self.store.splitAxis {
            case .vertical:
                self.store.terminalHeight = self.store.terminalHeight > 500 ? 240 : 700
            case .horizontal:
                self.store.terminalFraction = Double(self.store.terminalFraction) > 0.6
                    ? CGFloat(Domain.SplitLayout.defaultFraction) : CGFloat(wideFraction)
            }
            self.onRelayout?()
            self.store.persist()
        }
        bar.addSubview(chevBtn)
        addSubview(bar)
        tabBar = bar
    }

    /// Place the `+` button after the tabs (`tabsEnd`) and size the scrolling document to span them
    /// both, on build and when an in-place relabel changes the tabs' widths (#149). The document's
    /// height must equal the clip height exactly — a taller flipped doc anchors to the top and can spawn
    /// a stray vertical scroller. Trailing slack keeps the `+` off the right edge of the document.
    private func placePlus(_ plus: NSView, doc: NSView, tabsEnd x: CGFloat, barH: CGFloat) {
        plus.frame = NSRect(x: x + z(4), y: z(5), width: z(22), height: barH - z(10))
        doc.frame = NSRect(x: 0, y: 0, width: x + z(4) + z(22) + z(4), height: barH)
    }

    private func tabWidth(for title: String) -> CGFloat {
        // Glyph dot + label + close button, clamped so long titles (ssh hosts) don't dominate.
        min(z(200), max(z(86), fitW(title, sys(11.5, .semibold)) + z(56)))
    }

    /// Whether any pane in the tab has a pending activity badge (#74) — the strip flags the whole tab.
    private func tabHasBell(_ tabId: UUID) -> Bool {
        (trees[tabId]?.leafIDs ?? []).contains { views[$0]?.hasBell == true }
    }

    /// The view for a tab's busy indicator (#94), or `nil` for the plain dot.
    private func indicatorView(_ indicator: TerminalTabIndicator) -> NSProgressIndicator? {
        switch indicator {
        case .ring(let percent): return makeProgressRing(size: z(14), percent: percent)
        case .spinner: return makeSpinner(size: z(14))
        case .dot: return nil
        }
    }

    /// Build one tab of the strip from its `StripTab` and current title. Everything it draws comes
    /// from `tab`, `title` and `inputs`, which keeps the strip gate's comparison complete (#149).
    private func tabView(_ tab: StripTab, title: String, inputs: StripInputs,
                         x: CGFloat, width tw: CGFloat, barH: CGFloat) -> TabRow {
        let t = store.theme
        let tabId = tab.id
        let active = tabId == inputs.activeTabId
        let color = tab.color
        // The active tab reads as a continuation of the surface below it, so it shares the terminal bg
        // — tinted the same way when the tab's connection has a color (#102).
        let row = ClickRow(bg: active ? t.connectionTerminalBackground(color) : nil)
        row.hoverColor = active ? nil : t.hover
        // A colored connection's tab (#102): a faint wash on an inactive tab (beneath everything, so
        // the hover fill still shows) and a solid stripe along the top edge. The bottom underline
        // keeps its meaning — green for active, amber for a bell. Local tabs draw neither.
        var wash: BoxView?
        var stripe: BoxView?
        if let color {
            if !active, let tint = t.connectionTint(color, on: .tab) {
                let view = BoxView(bg: tint)
                row.addSubview(view)
                wash = view
            }
            let view = BoxView(bg: t.swatch(color))
            row.addSubview(view)
            stripe = view
        }
        // Click/rename is routed through the drag grip below (so a press can become a drag); the
        // bare `ClickRow` keeps only its hover fill.

        // A background tab where *any* pane rang/notified reads as "wants attention": amber underline +
        // dot, mirroring the active tab's green underline (#74). The active tab never flags.
        let flagged = tab.hasBell && !active
        let underline = BoxView(bg: active ? Status.green : (flagged ? Status.yellow : .clear))
        row.addSubview(underline)
        // A busy surface swaps the status dot for a spinner (indeterminate progress) or a ring
        // (determinate 0–99%) while the user has the setting on (#93/#94). The indicator is centered
        // on the dot's slot; a spinner keeps animating while the strip is kept (#149) and stops when a
        // rebuild removes it (see `makeSpinner` / `makeProgressRing`). Busy is independent of
        // `flagged`, so a busy tab spins even if it also rang the bell. Without an indicator the
        // existing amber/normal dot is drawn.
        if let indicator = indicatorView(tab.indicator) {
            indicator.frame.origin = NSPoint(x: z(13) + (z(7) - z(14)) / 2, y: (barH - z(14)) / 2)
            row.addSubview(indicator)
        } else {
            let d = Dot(flagged ? Status.yellow : tab.dot, z(7)); d.frame.origin = NSPoint(x: z(13), y: (barH - z(7)) / 2); row.addSubview(d)
        }
        let renaming = tabId == inputs.editingTabId
        let name = renaming ? renameEditor(title, t: t)
                            : label(title, sys(11.5, active ? .semibold : .regular), active ? t.txt : t.txt3)
        row.addSubview(name)

        // Whole-tab drag handle (#87): a press becomes a reorder past the threshold, else a plain
        // select/rename click. Added over the label/dot but *under* the close × (added next), so
        // close stays clickable; skipped while renaming so the inline editor keeps the clicks.
        var grip: DragGrip?
        if !renaming {
            let view = DragGrip()
            view.onDown = { [weak self] e in self?.tabMouseDown(id: tabId, event: e) }
            view.onDrag = { [weak self] e in self?.tabMouseDragged(event: e) }
            view.onUp = { [weak self] _ in self?.tabMouseUp(id: tabId) }
            row.addSubview(view)
            grip = view
        }

        // Per-tab close (×) — closes the whole tab (all its panes). Sits above the tab, so its click
        // closes without also selecting.
        let close = ClickRow(radius: z(4))
        close.hoverColor = t.hover
        close.onClick = { [weak self] in self?.requestCloseTab(id: tabId) }
        let xl = label("×", sys(13), t.txt3, align: .center)
        close.addSubview(xl)
        row.addSubview(close)

        let sep = BoxView(bg: t.line); row.addSubview(sep)

        let built = TabRow(row: row, name: name, renaming: renaming, wash: wash, stripe: stripe,
                           underline: underline, grip: grip, close: close, separator: sep, title: title)
        placeTab(built, x: x, width: tw, barH: barH)
        xl.frame = close.bounds
        return built
    }

    /// Frames of a tab's views that follow its width: the one place they are computed, for a new tab
    /// and when an in-place relabel changes its width (#149). The dot / indicator sit at a fixed inset.
    private func placeTab(_ tab: TabRow, x: CGFloat, width tw: CGFloat, barH: CGFloat) {
        tab.row.frame = NSRect(x: x, y: 0, width: tw, height: barH)
        tab.wash?.frame = NSRect(x: 0, y: 0, width: tw, height: barH)
        tab.stripe?.frame = NSRect(x: 0, y: 0, width: tw, height: z(2))
        tab.underline.frame = NSRect(x: 0, y: barH - z(2), width: tw, height: z(2))
        tab.name.frame = NSRect(x: z(28), y: z(8), width: tw - z(28) - z(24), height: z(16))
        tab.grip?.frame = NSRect(x: 0, y: 0, width: tw, height: barH)
        tab.close.frame = NSRect(x: tw - z(22), y: (barH - z(18)) / 2, width: z(18), height: z(18))
        tab.separator.frame = NSRect(x: tw - z(1), y: 0, width: z(1), height: barH)
    }

    // MARK: Drag — reorder tabs by dragging (#87)

    /// The whole tab is a drag handle (browser/Terminal.app style). A press records the start; a
    /// drag past the threshold begins the gesture; a release without a drag is a plain
    /// select/rename click. Mirrors `ConnectionRailView`'s row drag (#79), adapted from a vertical
    /// fixed-height list to this horizontal, variable-width strip.
    private func tabMouseDown(id: UUID, event: NSEvent) {
        tabDownId = id
        tabDownPoint = event.locationInWindow
        tabDragging = false
    }

    private func tabMouseDragged(event: NSEvent) {
        guard tabDownId != nil else { return }
        if !tabDragging {
            let moved = max(abs(event.locationInWindow.x - tabDownPoint.x),
                            abs(event.locationInWindow.y - tabDownPoint.y))
            guard moved >= tabDragThreshold else { return }
            tabDragging = true
            beginTabDrag(event: event)
        }
        updateTabDrag(event: event)
    }

    private func tabMouseUp(id: UUID) {
        if tabDragging { endTabDrag() } else { handleTabClick(id: id) }
        tabDownId = nil
        tabDragging = false
    }

    /// A tab's rendered width is a pure function of its (representative pane's) title, so it's stable
    /// across a drag.
    private func tabWidth(forId id: UUID) -> CGFloat { tabWidth(for: representativeSession(id)?.title ?? "") }

    private func beginTabDrag(event: NSEvent) {
        guard let id = tabDownId, let doc = tabDoc, let row = tabRows[id]?.row else { return }
        draggingTabId = id
        dragTabOrder = tabs.ids
        let p = doc.convert(event.locationInWindow, from: nil)
        dragTabGrabDX = p.x - row.frame.origin.x
        doc.addSubview(row)                 // raise above siblings for the shadow
        row.layer?.shadowColor = NSColor.black.cgColor
        row.layer?.shadowOpacity = 0.35
        row.layer?.shadowRadius = z(8)
        row.layer?.shadowOffset = CGSize(width: 0, height: z(2))
        row.layer?.masksToBounds = false
        row.setBase(store.theme.card)       // show the tab as "picked up"
    }

    private func updateTabDrag(event: NSEvent) {
        guard let id = draggingTabId, let doc = tabDoc, let row = tabRows[id]?.row else { return }
        let p = doc.convert(event.locationInWindow, from: nil)
        let dw = tabWidth(forId: id)
        let total = dragTabOrder.reduce(CGFloat(0)) { $0 + tabWidth(forId: $1) }
        // The dragged tab follows the cursor, clamped to the strip's span.
        let newX = max(0, min(total - dw, p.x - dragTabGrabDX))
        row.frame.origin.x = newX
        // Drop index = how many *other* tabs have their midpoint left of the dragged tab's centre.
        // Walking cumulative widths (not dividing by a fixed slot) is what handles variable widths.
        let center = newX + dw / 2
        var acc: CGFloat = 0
        var target = 0
        for tid in dragTabOrder where tid != id {
            let w = tabWidth(forId: tid)
            if center > acc + w / 2 { target += 1 }
            acc += w
        }
        if let cur = dragTabOrder.firstIndex(of: id), cur != target {
            dragTabOrder.remove(at: cur)
            dragTabOrder.insert(id, at: target)
        }
        // Reflow the other tabs into their slots, reserving (skipping over) the dragged tab's gap.
        var ax: CGFloat = 0
        for tid in dragTabOrder {
            if tid != id { tabRows[tid]?.row.frame.origin.x = ax }
            ax += tabWidth(forId: tid)
        }
    }

    private func endTabDrag() {
        guard let id = draggingTabId else { return }
        draggingTabId = nil
        // The drag lifted and moved the live rows itself, which the strip's inputs can't see: rebuild
        // even when the order didn't change (#149).
        stripGate.invalidate()
        // `from` is the tab's index before the drag (tabs.ids is untouched until we commit); `to`
        // is where it landed in the live order. A real move commits via the Domain rule; otherwise
        // a rebuild settles the lifted row back into place.
        if let from = tabs.ids.firstIndex(of: id),
           let to = dragTabOrder.firstIndex(of: id), from != to {
            commitTabReorder(from: from, to: to)
        } else {
            refresh()
        }
    }

    /// Commit a drag-reorder: apply the tested Domain rule, rebuild the strip from the new order,
    /// and persist so it survives relaunch. The active tab (and its mounted surface) is untouched.
    private func commitTabReorder(from: Int, to: Int) {
        tabs.reorder(from: from, to: to)
        refresh()
        snapshotTabs()
    }

    /// The editable field shown in place of a tab's label while it's being renamed (#30). Borderless
    /// and on the terminal bg so it reads like the active label it replaces; styled like that label
    /// (semibold, primary text). Focus + select-all is deferred to the next runloop turn, once the
    /// field is in the view tree (the strip is built mid-`layout`). `placeTab` sets its frame.
    private func renameEditor(_ value: String, t: Theme) -> NSTextField {
        let tf = NSTextField(string: value)
        tf.font = sys(11.5, .semibold)
        tf.textColor = t.txt
        tf.isBordered = false
        tf.isBezeled = false
        tf.drawsBackground = true
        tf.backgroundColor = t.termBg
        tf.focusRingType = .none
        tf.usesSingleLineMode = true
        tf.lineBreakMode = .byTruncatingTail
        tf.cell?.isScrollable = true
        tf.appearance = NSAppearance(named: t.key == "light" ? .aqua : .darkAqua)
        tf.delegate = self
        editField = tf
        DispatchQueue.main.async { [weak tf] in
            guard let tf, let window = tf.window else { return }
            window.makeFirstResponder(tf)
            tf.currentEditor()?.selectAll(nil)
        }
        return tf
    }
}

extension TerminalContainerView: NSTextFieldDelegate {
    /// Return commits the rename, Esc abandons it. Returning `true` consumes the key so AppKit
    /// doesn't also beep or insert a newline into the (now-gone) editor.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === editField else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            commitRename()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelRename()
            return true
        default:
            return false
        }
    }

    /// Clicking away (focus loss) commits whatever was typed. Guarded by `editingTabId` so the
    /// strip rebuild that follows a Return/Esc commit — which also ends editing — doesn't re-fire.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard editingTabId != nil, (obj.object as? NSTextField) === editField else { return }
        commitRename()
    }
}

/// One pane's reconnect bookkeeping (#109): how many attempts ran, the scheduled next one, the timer
/// that ends a successful attempt, and the overlay shown over the pane.
private final class ReconnectState {
    var attempt = 0
    /// True while an attempt is picking its route (#138): a "Retry now" or a network-restored retry in
    /// that second must not start a second attempt.
    var resolvingRoute = false
    var pending: DispatchWorkItem?
    var settle: DispatchWorkItem?
    let overlay = ReconnectOverlayView()
}
