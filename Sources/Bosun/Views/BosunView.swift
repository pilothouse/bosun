import AppKit
import Application
import Domain

/// Drag-to-resize grip centered on the detail↔terminal seam. It straddles the boundary with a fat
/// hit-zone that sits above *both* panes, so the resize target is centered on the seam rather than
/// carved off one pane and a press from either side starts a drag (#84). `onDrag` reports the signed
/// move along the split axis (window points), which the container turns into a height or a fraction.
/// Subclassed by `PaneDividerHandle` (#68) to carry a split-node path for the in-tab pane dividers.
class DragHandle: FlippedView {
    /// Which edge this grip lives on — set by the container's `layout()` from `store.splitAxis`.
    var axis: Domain.SplitAxis = .vertical
    var onBegin: (() -> Void)?
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .vertical ? .resizeUpDown : .resizeLeftRight)
    }

    /// Run the resize as a modal tracking loop, pulling the gesture's events straight off the window
    /// queue, instead of relying on AppKit to route `mouseDragged`/`mouseUp` back to this view. A
    /// container that relayouts on drag may tear this view's siblings down and rebuild them
    /// mid-gesture (the orgs/issues panel does, #91); once the hierarchy is mutated AppKit stops
    /// delivering the rest of the gesture to the original mouse-down view, so an event-method
    /// implementation freezes after the first frame. Owning the loop keeps the gesture intact
    /// regardless, and flushing layout each frame gives live feedback while the loop holds the runloop.
    /// (The detail↔terminal split doesn't tear down, so its behaviour is unchanged — just sturdier.)
    override func mouseDown(with e: NSEvent) {
        onBegin?()
        guard let window else { onEnd?(); return }
        let start = e.locationInWindow
        while let ev = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                        until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            if ev.type == .leftMouseUp { break }
            // A frame's relayout can throw away whole view trees (the detail pane re-lays its document
            // mid-drag); drain them each frame, or every one stays alive until the mouse comes up and
            // each later layout gets slower (#159).
            autoreleasepool {
                let p = ev.locationInWindow
                onDrag?(axis == .vertical ? p.y - start.y : p.x - start.x)
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }
        onEnd?()
    }
}

/// Center column: scrollable detail + docked terminal. Connection name/type live in the
/// macOS titlebar (see TitlebarView), so the center column carries no header of its own.
final class CenterColumnView: FlippedView {
    let store: Store
    let detail: DetailView
    let terminal: TerminalContainerView

    /// The resize grip lives here, on the split container, not inside the terminal — only a sibling
    /// of both panes can host a hit-zone that straddles the seam and catches a press that lands on
    /// the detail side (#84). Drag state is captured at `onBegin` and held for the whole gesture so
    /// the direction can't flip mid-drag (#65).
    private let handle = DragHandle()
    private var startHeight: CGFloat = 240
    private var startFraction: CGFloat = CGFloat(SplitLayout.defaultFraction)
    private var dragSign: CGFloat = 1

    init(store: Store, ghostty: GhosttyApp, resolveRoute: ResolveConnectionRouteUseCase) {
        self.store = store
        self.detail = DetailView(store: store)
        // The dock owns its terminal sessions (local shells + SSH connection tabs) and their
        // close/title lifecycle; closing the last tab reopens a local one rather than quitting.
        self.terminal = TerminalContainerView(store: store, ghostty: ghostty, resolveRoute: resolveRoute)

        super.init(frame: .zero)
        wantsLayer = true
        addSubview(detail)
        addSubview(terminal)
        addSubview(handle)   // last → frontmost, so its seam-centered hit-zone wins hit-testing (#84)
        terminal.onRelayout = { [weak self] in self?.needsLayout = true }

        handle.onBegin = { [weak self] in
            guard let self else { return }
            self.startHeight = self.store.terminalHeight
            self.startFraction = self.store.terminalFraction
            // The sign that turns the drag into "grow the terminal" flips with the pane order (see
            // SplitLayout). Capture it once for the whole gesture so the direction can't flip
            // mid-drag (#65).
            self.dragSign = CGFloat(SplitLayout.dragGrowsTerminal(axis: self.store.splitAxis,
                                                                  terminalLeading: self.store.terminalLeading))
            self.detail.setSplitDragging(true)
        }
        handle.onDrag = { [weak self] delta in
            guard let self else { return }
            let sign = self.dragSign
            switch self.store.splitAxis {
            case .vertical:
                // Container-relative: the terminal grows until the detail pane hits its floor, so a
                // tall display isn't capped by a fixed ceiling (#65).
                let total = Double(self.bounds.height)
                self.store.terminalHeight = CGFloat(SplitLayout.clampExtent(
                    Double(self.startHeight + sign * delta), total: total))
            case .horizontal:
                // Convert the pixel move to a fraction of the whole column width.
                let total = Double(self.bounds.width)
                let fraction = Double(self.startFraction) + Double(sign * delta) / max(1, total)
                self.store.terminalFraction = CGFloat(SplitLayout.clampFraction(fraction, total: total))
            }
            self.needsLayout = true
        }
        // Persist the final size once the drag ends, not on every frame; the detail pane lays its
        // content out at the final width (it re-lays it at most 10×/s during the drag, #159).
        handle.onEnd = { [weak self] in
            self?.store.persist()
            self?.detail.setSplitDragging(false)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply() { needsLayout = true }

    override func layout() {
        super.layout()
        let t = store.theme
        layer?.backgroundColor = t.win.cgColor
        let w = bounds.width, h = bounds.height

        // `terminalLeading` puts the terminal first (top/left) instead of the default trailing
        // (bottom/right); the detail pane takes the remaining space. The drag grip straddles the
        // shared seam either way (positioned below).
        let leading = store.terminalLeading
        var terminalExtent: CGFloat = 0
        switch store.splitAxis {
        case .vertical:
            // Stacked: the terminal is sized in pixels and the detail pane fills the rest. The same
            // Domain clamp the drag uses keeps both panes above their floor, so neither collapses to
            // zero and the terminal isn't capped on a tall display (#65).
            let termH = CGFloat(SplitLayout.clampExtent(Double(store.terminalHeight), total: Double(h)))
            terminalExtent = termH
            let termY = leading ? 0 : h - termH
            let detailY = leading ? termH : 0
            terminal.frame = NSRect(x: 0, y: termY, width: w, height: termH)
            detail.frame = NSRect(x: 0, y: detailY, width: w, height: h - termH)
        case .horizontal:
            // Side by side: the terminal is sized as a fraction of the width (clamped by SplitLayout)
            // so it tracks the column's width as the sidebar/orgs panel collapse.
            let termW = CGFloat(SplitLayout.terminalExtent(total: Double(w), fraction: Double(store.terminalFraction)))
            terminalExtent = termW
            let termX = leading ? 0 : w - termW
            let detailX = leading ? termW : 0
            terminal.frame = NSRect(x: termX, y: 0, width: termW, height: h)
            detail.frame = NSRect(x: detailX, y: 0, width: max(0, w - termW), height: h)
        }

        // The drag grip: a fat, seam-centered hit-zone straddling the detail↔terminal boundary, above
        // both panes, so a press near the seam starts a drag from either side (#84). The visible pill
        // stays as thin as before and centered on the seam; the wider catch zone is invisible.
        let gripT: CGFloat = z(14)
        let vertical = store.splitAxis == .vertical
        handle.axis = store.splitAxis
        let seam = CGFloat(SplitLayout.seamPosition(total: Double(vertical ? h : w),
                                                    terminalExtent: Double(terminalExtent),
                                                    terminalLeading: leading))
        handle.frame = vertical ? NSRect(x: 0, y: seam - gripT / 2, width: w, height: gripT)
                                : NSRect(x: seam - gripT / 2, y: 0, width: gripT, height: h)
        window?.invalidateCursorRects(for: handle)   // re-query the cursor rect against the new frame
        let grip = BoxView(bg: t.txt5, radius: z(1.5))
        grip.frame = vertical ? NSRect(x: (w - z(34)) / 2, y: (gripT - z(3)) / 2, width: z(34), height: z(3))
                              : NSRect(x: (gripT - z(3)) / 2, y: (h - z(34)) / 2, width: z(3), height: z(34))
        handle.subviews.forEach { $0.removeFromSuperview() }
        handle.addSubview(grip)

        detail.apply()
        terminal.apply()
    }
}

/// Root content view: titlebar + three columns + sign-in / connection / org sheets.
final class BosunView: NSView {
    let store: Store
    let ghostty: GhosttyApp
    private let connections: ConnectionServices
    private let auth: GitHubAuthController
    private let data: GitHubDataController
    private let titlebar: TitlebarView
    private let stallNotice = StallNoticeView()
    private let rail: ConnectionRailView
    private let center: CenterColumnView
    private let repoPanel: RepoPanelView
    /// The alternate Mission Control layout, shown instead of the rail / center / panel while
    /// `store.workspaceLayout == .missionControl`. It borrows the dock's terminal surfaces.
    private let missionControl: MissionControlView
    /// The layout last laid out, so `onChange` can tell a layout switch apart from other notifies.
    private var layoutShown: Domain.WorkspaceLayout = .classic
    private var newConn: NewConnectionSheet?
    private var manageOrgs: ManageOrgsSheet?
    private var deviceFlow: DeviceFlowSheet?
    /// Mirrors `store.railCollapsed` so `onChange` can tell a sidebar toggle apart from every other
    /// notify (theme, selection, data) and animate only that transition. Seeded from the store so a
    /// restored collapsed state on launch lays out instantly rather than sliding in.
    private var railShown: Bool
    /// Twin of `railShown` for the right organizations panel — see `slidePanel()`.
    private var panelShown: Bool
    /// Whether anyone can see this window (#154, #155): Mission Control pauses its animations and
    /// defers live-title relayouts on it. Other work worth doing only while seen can observe it too.
    let windowPresence = WindowPresenceMonitor()

    override var isFlipped: Bool { true }

    init(store: Store, ghostty: GhosttyApp, connections: ConnectionServices,
         auth: GitHubAuthController, data: GitHubDataController, branchLinker: SessionBranchLinker?,
         owners: OwnersController?, agentActivity: AgentActivityMonitor?) {
        self.store = store
        self.ghostty = ghostty
        self.connections = connections
        self.auth = auth
        self.data = data
        self.titlebar = TitlebarView(store: store)
        self.rail = ConnectionRailView(store: store)
        let center = CenterColumnView(store: store, ghostty: ghostty, resolveRoute: connections.resolveRoute)
        self.center = center
        self.repoPanel = RepoPanelView(store: store)
        self.missionControl = MissionControlView(store: store, terminal: center.terminal, data: data)
        self.railShown = store.railCollapsed
        self.panelShown = store.repoPanelCollapsed
        super.init(frame: NSRect(x: 0, y: 0, width: 1340, height: 880))
        wantsLayer = true

        // Rail sits above the center/repo columns (but below the titlebar) so that when it slides in/out
        // it passes over them instead of being clipped behind. They never overlap when docked, so the
        // order is cosmetic except during the slide.
        addSubview(center)
        addSubview(repoPanel)
        addSubview(missionControl)
        addSubview(rail)
        addSubview(titlebar)
        addSubview(stallNotice)
        missionControl.isHidden = true
        stallNotice.isHidden = true
        stallNotice.onQuit = { NSApp.terminate(nil) }

        titlebar.onToggleSidebar = { [weak self] in self?.store.railCollapsed.toggle() }
        // The right icon: the Owners sidebar in Mission Control, the organizations panel otherwise.
        titlebar.onTogglePanel = { [weak self] in
            guard let self else { return }
            if self.isMissionControl { self.toggleMissionTracker() } else { self.store.repoPanelCollapsed.toggle() }
        }
        titlebar.onToggleSplitAxis = { [weak self] in
            guard let self else { return }
            self.store.splitAxis = self.store.splitAxis.toggled
        }
        titlebar.onSwapSides = { [weak self] in self?.store.terminalLeading.toggle() }
        // Blocker edits from the Owners panel go through the controller (only where it can write).
        if owners?.canEditBlockers == true {
            missionControl.onBlockerEdit = { [weak owners] action, blocker, target in
                owners?.editBlocker(action, blocker: blocker, target: target)
            }
        }
        // ⟳ also forces an Owners refresh (a no-op unless the sidebar shows).
        titlebar.onRefresh = { [weak self, weak owners] in
            self?.data.refresh()
            owners?.refresh(force: true)
        }

        rail.onAdd = { [weak self] in self?.openSheet(editingId: nil) }
        rail.onEdit = { [weak self] id in self?.openSheet(editingId: id) }
        rail.onDuplicate = { [weak self] id in self?.duplicateConnection(id) }
        rail.onDelete = { [weak self] id in self?.deleteConnection(id) }
        rail.onToggleFavorite = { [weak self] id in self?.toggleFavorite(id) }
        rail.onConnect = { [weak self] id in self?.connect(id) }
        rail.onReorder = { [weak self] ids, from, to in self?.reorderConnections(ids, from, to) }
        rail.onCreateFolder = { [weak self] in self?.createFolder() }
        rail.onRenameFolder = { [weak self] id, name in self?.renameFolder(id, name) }
        rail.onDeleteFolder = { [weak self] id in self?.deleteFolder(id) }
        rail.onMoveConnection = { [weak self] id, folderId in self?.moveConnection(id, folderId) }
        rail.onSetColor = { [weak self] id, color in self?.setConnectionColor(id, color) }

        repoPanel.onSelectRepo = { [weak self] owner, name in self?.data.selectRepo(owner: owner, name: name) }
        repoPanel.onSelectOrg = { [weak self] id in self?.data.selectOrg(id: id) }
        repoPanel.onSelectItem = { [weak self] item in self?.data.selectItem(item) }
        repoPanel.onManageOrgs = { [weak self] in self?.store.manageOrgsOpen = true }
        repoPanel.onChangeFilter = { [weak self] in self?.data.reloadCurrentItems() }
        center.detail.onSubmitComment = { [weak self] body, done in self?.data.submitComment(body: body, completion: done) }
        center.detail.onRefreshDetail = { [weak self] in self?.data.refreshDetail() }
        center.detail.onMergePullRequest = { [weak self] merge, done in self?.data.mergePullRequest(merge, completion: done) }
        center.detail.onClosePullRequest = { [weak self] deleteBranch, done in self?.data.closePullRequest(deleteBranch: deleteBranch, completion: done) }
        center.detail.onCloseIssue = { [weak self] reason, dup, done in
            self?.data.closeIssue(reason: reason, duplicateOf: dup, completion: done)
        }
        center.detail.onSearchIssues = { [weak self] query, done in self?.data.searchIssues(query: query, completion: done) }
        center.detail.onEditItem = { [weak self] edit, done in self?.data.editItem(edit, completion: done) }
        center.detail.onLoadEditChoices = { [weak self] done in self?.data.loadEditChoices(completion: done) }
        center.detail.onManageReviewers = { [weak self] action, logins, done in
            self?.data.manageReviewers(action, logins: logins, completion: done)
        }

        // Reflect the active console tab — or its label — wherever it's shown whenever it changes (#73).
        center.terminal.onActiveTitleChange = { [weak self] in
            self?.updateActiveConsoleTitle()
            // The focus ring follows the active pane at once; the focused pane's title tick is paced.
            self?.missionControl.sessionsChanged()
        }
        center.terminal.onSessionsChanged = { [weak self] in self?.missionControl.sessionsChanged() }
        windowPresence.observe { [weak self] presence in self?.missionControl.presenceChanged(presence) }
        // Branch links (Mission Control): the linker re-checks a pane whenever it settles.
        branchLinker?.terminals = center.terminal
        agentActivity?.terminals = center.terminal   // Claude Code activity in tiles (#137)
        // Polls stop while nobody can see the window and slow down for tiles off the page (#156).
        windowPresence.observe { [weak agentActivity] presence in agentActivity?.presenceChanged(presence) }
        agentActivity?.isTileShown = { [weak self] pane in self?.missionControl.showsTile(pane) ?? false }
        center.terminal.onPaneSettled = { [weak branchLinker] id in branchLinker?.paneSettled(id) }

        store.observe { [weak self] in self?.onChange() }
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowPresence.attach(to: window)
    }

    // MARK: Connection flow

    private func openSheet(editingId: String?) {
        store.editingConnId = editingId
        store.newConnectionOpen = true
    }

    private func upsert(_ connection: Domain.Connection) {
        if let idx = store.domainConnections.firstIndex(where: { $0.id == connection.id }) {
            store.domainConnections[idx] = connection
            // Any open console tab's label follows the edit (a rename, or a folder change) via the
            // store observer → `onChange` → `relabelConnectionTabs`, which recomposes the locked
            // "Folder/connection" title (#29, #99); the mutation above already notified.
        } else {
            store.domainConnections.append(connection)
        }
        store.selectedConnId = connection.id.uuidString
    }

    /// Duplicate a connection from the rail's context menu (#101): a full copy under a fresh id,
    /// named "<original> (copy)", placed directly below the row it was copied from and selected.
    ///
    /// Unlike `toggleFavorite`/`moveConnection` this can't update optimistically — the copy's id and
    /// name are minted inside the use case (the naming rule is a Domain rule that needs every existing
    /// name), so there's nothing to pre-insert. It takes the same await-then-place shape as the sheet's
    /// save (`NewConnectionSheet.submit` → `onSaved` → `upsert`); the write is local, so it lands at
    /// once. `.notFound` — the row vanished between the click and the read — simply does nothing.
    private func duplicateConnection(_ id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        let run = connections.duplicate
        Task { @MainActor [weak self] in
            guard let outcome = try? await run(id: uuid), case let .duplicated(copy) = outcome,
                  let self else { return }
            let below = store.domainConnections.firstIndex { $0.id == uuid }.map { $0 + 1 }
            store.domainConnections.insert(copy, at: below ?? store.domainConnections.count)
            store.selectedConnId = copy.id.uuidString   // didSet → notify → rail rebuild
        }
    }

    /// Delete a connection. Confirms first with an `NSAlert` (mirrors `deleteFolder`) since the
    /// removal is permanent; on confirm the optimistic store update runs, then the use case persists.
    private func deleteConnection(_ id: String) {
        guard let uuid = UUID(uuidString: id),
              let conn = store.domainConnections.first(where: { $0.id == uuid }) else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete connection “\(conn.name)”?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete")   // first button = default (Return)
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        store.domainConnections.removeAll { $0.id == uuid }
        if store.selectedConnId == id {
            store.selectedConnId = store.domainConnections.first?.id.uuidString ?? ""
        }
        let remove = connections.remove
        Task { try? await remove(id: uuid) }
    }

    /// Persist a drag-reorder of one rail section. The rail repositions its live rows during the
    /// drag and reports the move; here we apply the same pure rule to `domainConnections` so the
    /// settling rebuild lands in the new order, then write it through the use case. Mirrors
    /// `toggleFavorite`: optimistic store update first, best-effort persist after.
    private func reorderConnections(_ sectionIDs: [UUID], _ from: Int, _ to: Int) {
        let current = store.domainConnections.map(\.id)
        let next = ConnectionOrdering.reorder(current, sectionIDs: sectionIDs, from: from, to: to)
        guard next != current else { return }
        let byID = Dictionary(store.domainConnections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        store.domainConnections = next.compactMap { byID[$0] }   // triggers notify → rail rebuild
        let reorder = connections.reorder
        Task { try? await reorder(sectionIDs: sectionIDs, from: from, to: to) }
    }

    private func toggleFavorite(_ id: String) {
        guard let uuid = UUID(uuidString: id),
              let idx = store.domainConnections.firstIndex(where: { $0.id == uuid }) else { return }
        var connection = store.domainConnections[idx]
        connection.isFavorite.toggle()
        store.domainConnections[idx] = connection
        let save = connections.save
        let draft = ConnectionDraft(connection)   // every field, so the star never erases one
        Task { _ = try? await save(draft) }
    }

    // MARK: Folder flow (#82)

    /// Create a folder with a de-duplicated default name, optimistically show it, persist it, then
    /// drop the user straight into inline rename of its header (Finder-style).
    private func createFolder() {
        let base = "New Folder"
        let existing = Set(store.domainFolders.map(\.name))
        var name = base
        var n = 2
        while existing.contains(name) { name = "\(base) \(n)"; n += 1 }
        let folder = Domain.Folder(id: UUID(), name: name)
        store.domainFolders.append(folder)   // optimistic → rail rebuild
        let save = connections.saveFolder
        Task { _ = try? await save(FolderDraft(id: folder.id, name: name)) }
        rail.beginRenamingFolder(folder.id.uuidString)
    }

    /// Commit an inline folder rename. Empty input is ignored (the previous name stays); a no-op
    /// change writes nothing. Optimistic store update first, best-effort persist after.
    private func renameFolder(_ id: String, _ name: String) {
        guard !name.isEmpty, let uuid = UUID(uuidString: id),
              let idx = store.domainFolders.firstIndex(where: { $0.id == uuid }),
              store.domainFolders[idx].name != name else { return }
        var folder = store.domainFolders[idx]
        folder.name = name
        store.domainFolders[idx] = folder
        let save = connections.saveFolder
        Task { _ = try? await save(FolderDraft(id: uuid, name: name)) }
    }

    /// Delete a folder. Per the confirmed behavior (overriding the issue's move-to-Ungrouped),
    /// this cascades: an `NSAlert` warns that the folder's connections go too, and on confirm both
    /// the folder and its members are removed. A no-member folder still confirms (it's a delete).
    private func deleteFolder(_ id: String) {
        guard let uuid = UUID(uuidString: id),
              let folder = store.domainFolders.first(where: { $0.id == uuid }) else { return }
        let members = store.domainConnections.filter { $0.folderId == uuid }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete folder “\(folder.name)”?"
        if members.isEmpty {
            alert.informativeText = "This folder is empty. This cannot be undone."
        } else {
            let n = members.count
            alert.informativeText =
                "This will also delete its \(n) connection\(n == 1 ? "" : "s"). This cannot be undone."
        }
        alert.addButton(withTitle: "Delete")   // first button = default (Return)
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // Optimistic cascade: drop the members and the folder, reconcile a dangling selection.
        let memberIds = Set(members.map(\.id))
        store.domainConnections.removeAll { memberIds.contains($0.id) }
        store.domainFolders.removeAll { $0.id == uuid }
        store.collapsedFolderIds.remove(id)
        if let selected = UUID(uuidString: store.selectedConnId), memberIds.contains(selected) {
            store.selectedConnId = store.domainConnections.first?.id.uuidString ?? ""
        }
        let removeFolder = connections.removeFolder
        Task { _ = try? await removeFolder(id: uuid) }
    }

    /// Move a connection into a folder (or out to Ungrouped with `folderId == nil`), from a drag or
    /// the row's "Move to folder…" menu. Optimistic `folderId` update first, persist after — mirrors
    /// `toggleFavorite`.
    private func moveConnection(_ id: String, _ folderId: String?) {
        guard let uuid = UUID(uuidString: id),
              let idx = store.domainConnections.firstIndex(where: { $0.id == uuid }) else { return }
        let target = folderId.flatMap { UUID(uuidString: $0) }
        guard store.domainConnections[idx].folderId != target else { return }
        var connection = store.domainConnections[idx]
        connection.folderId = target
        store.domainConnections[idx] = connection   // optimistic → rail rebuild
        let move = connections.moveToFolder
        Task { try? await move(connectionId: uuid, folderId: target) }
    }

    /// Set or clear a connection's color from the row's "Color" menu (#102). Optimistic update first
    /// (the rail, its open tabs and Mission Control tiles all repaint from `domainConnections` on the
    /// notify), persist after — mirrors `moveConnection`.
    private func setConnectionColor(_ id: String, _ color: ConnectionColor?) {
        guard let uuid = UUID(uuidString: id),
              let idx = store.domainConnections.firstIndex(where: { $0.id == uuid }),
              store.domainConnections[idx].color != color else { return }
        var connection = store.domainConnections[idx]
        connection.color = color
        store.domainConnections[idx] = connection   // optimistic → rail/tabs/tiles repaint
        let setColor = connections.setColor
        Task { try? await setColor(connectionId: uuid, color: color) }
    }

    private func applyTheme() {
        layer?.backgroundColor = store.theme.win.cgColor
        titlebar.apply(); rail.apply()
        stallNotice.isHidden = !store.dispatchStalled
        if store.dispatchStalled { stallNotice.apply(store.theme) }
        // The classic center + repo panel are hidden under Mission Control; rebuilding them on every
        // notify (a full issue list, a markdown detail) is wasted work, so they catch up on switch-back.
        if store.workspaceLayout == .missionControl {
            missionControl.apply()
        } else {
            center.apply(); repoPanel.apply()
        }
        // Re-skin and re-size the live libghostty surfaces too; the dock chrome repaints via
        // center.apply(). Guarded internally so notifies that change neither the theme nor the zoom
        // (selection, data) are a cheap no-op.
        center.terminal.syncTerminal()
        needsLayout = true
    }

    /// Animate *only* the connection rail. We commit the final layout with no animation — the center
    /// column and repo panel reflow once to their final size and never animate — then translate just the
    /// rail view between its docked position (x = 0) and its off-screen position (x = -railWidth). The
    /// rail keeps a constant width, so sliding it moves the whole panel as one unit without reflowing its
    /// contents. (Wrapping the whole subtree in `allowsImplicitAnimation` instead animated every column
    /// and cross-faded their rebuilt contents — the "everything re-renders" behaviour we don't want.)
    private func slideRail() {
        let from = rail.frame
        layoutSubtreeIfNeeded()
        let to = rail.frame
        guard from != to else { return }
        rail.frame = from
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            rail.animator().frame = to
        }
    }

    /// Mirror of `slideRail()` for the right organizations panel: commit the final layout (the center
    /// column reflows once to its new width), then translate only the panel between its docked
    /// position (x = w - width) and its off-screen position (x = w).
    private func slidePanel() {
        let from = repoPanel.frame
        layoutSubtreeIfNeeded()
        let to = repoPanel.frame
        guard from != to else { return }
        repoPanel.frame = from
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            repoPanel.animator().frame = to
        }
    }

    private func onChange() {
        applyWorkspaceLayout()
        applyTheme()
        // Keep open connection tabs' "Folder/connection" labels (#99) in step with the store: the
        // folder-prefix pref toggling, a folder rename, or a connection moving folders all land here.
        // Idempotent — a no-op when no title actually changed.
        center.terminal.relabelConnectionTabs()
        // Likewise keep open connection panes' terminal tint (#102) in step with their color.
        center.terminal.syncConnectionTints()
        // Slide only the rail when the sidebar is toggled. Gated on the actual collapse flip so
        // theme/selection/data notifies and window resizes still lay out instantly.
        if store.railCollapsed != railShown {
            railShown = store.railCollapsed
            slideRail()
        }
        if store.repoPanelCollapsed != panelShown {
            panelShown = store.repoPanelCollapsed
            slidePanel()
        }
        // Device-flow sign-in sheet show/hide. Active for every non-terminal auth state.
        let authActive: Bool
        switch store.authState {
        case .authenticatingPending, .authenticating, .authError: authActive = true
        case .signedOut, .signedIn: authActive = false
        }
        if authActive, deviceFlow == nil {
            let sheet = DeviceFlowSheet(store: store, auth: auth)
            sheet.onClose = { [weak self] in self?.auth.cancel() }
            sheet.frame = bounds
            addSubview(sheet)
            deviceFlow = sheet
        } else if !authActive, let sheet = deviceFlow {
            sheet.removeFromSuperview()
            deviceFlow = nil
            focusTerminal()
        }
        deviceFlow?.needsLayout = true

        // New-connection sheet show/hide.
        if store.newConnectionOpen, newConn == nil {
            let editing = store.editingConnId.flatMap { id in
                store.domainConnections.first { $0.id.uuidString == id }
            }
            let sheet = NewConnectionSheet(store: store, save: connections.save, editing: editing)
            sheet.onSaved = { [weak self] connection in
                self?.upsert(connection)
                self?.store.newConnectionOpen = false
            }
            sheet.onClose = { [weak self] in self?.store.newConnectionOpen = false }
            sheet.frame = bounds
            addSubview(sheet)
            newConn = sheet
        } else if !store.newConnectionOpen, let sheet = newConn {
            sheet.removeFromSuperview()
            newConn = nil
            focusTerminal()
        }
        newConn?.needsLayout = true

        // Manage-organizations sheet show/hide.
        if store.manageOrgsOpen, manageOrgs == nil {
            let sheet = ManageOrgsSheet(store: store)
            sheet.onClose = { [weak self] in self?.store.manageOrgsOpen = false }
            // Open the OAuth app's connections page so the user can grant/revoke org access (#81).
            sheet.onChangeAccess = { NSWorkspace.shared.open(CompositionRoot.githubConnectionsURL()) }
            // Re-fetch the org set with the current token; the open sheet repaints from store.orgs.
            sheet.onSyncOrgs = { [weak self] in self?.data.syncOrgs() }
            // Reconnect closes the sheet first so the device-flow sheet takes over cleanly.
            sheet.onReconnect = { [weak self] in
                self?.store.manageOrgsOpen = false
                self?.auth.reconnect()
            }
            sheet.frame = bounds
            addSubview(sheet)
            manageOrgs = sheet
        } else if !store.manageOrgsOpen, let sheet = manageOrgs {
            sheet.removeFromSuperview()
            manageOrgs = nil
            focusTerminal()
        }
        manageOrgs?.needsLayout = true
    }

    /// Show either the classic columns or Mission Control, lending the dock's surfaces to Mission
    /// Control while it's up. On an actual switch, focus the active pane in the new arrangement once
    /// it has been laid out (a surface outside the window can't take first responder).
    private func applyWorkspaceLayout() {
        let mission = store.workspaceLayout == .missionControl
        center.terminal.lendingSurfaces = mission
        missionControl.isHidden = !mission
        // The connection rail stays available in Mission Control (sidebar toggle / ⌘K / ⌘N) so the
        // user can open new connections; Mission Control's own repo rail + tracker replace the rest.
        center.isHidden = mission
        repoPanel.isHidden = mission
        guard store.workspaceLayout != layoutShown else { return }
        layoutShown = store.workspaceLayout
        needsLayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutSubtreeIfNeeded()
            if mission { self.missionControl.focusActiveTile() } else { self.focusTerminal() }
        }
    }

    // MARK: Mission Control actions (Layout menu)

    func toggleWorkspaceLayout() { store.workspaceLayout = store.workspaceLayout.toggled }
    var isMissionControl: Bool { store.workspaceLayout == .missionControl }

    func setMissionView(_ digit: Int) {
        guard isMissionControl, let view = MissionView.forShortcut(digit) else { return }
        store.missionView = view
    }
    func cycleMissionFocus(_ delta: Int) { if isMissionControl { missionControl.cycleFocus(delta) } }
    func flipMissionPage(_ delta: Int) { if isMissionControl { missionControl.flipPage(delta) } }
    func jumpToNextWaiting() { if isMissionControl { missionControl.jumpToNextWaiting() } }
    func stepMissionLayout(_ delta: Int) { if isMissionControl { missionControl.stepLayout(delta) } }
    /// ⌃⌘T ("Toggle Owners") and the titlebar's right icon in Mission Control: the Owners sidebar on or
    /// off. The board is picked from the options menu.
    func toggleMissionTracker() {
        guard isMissionControl else { return }
        store.missionTracker = store.missionTracker.ownersToggled
    }

    func focusTerminal() {
        // Only the live libghostty surface takes keystrokes; the error placeholder must not grab focus.
        guard let term = center.terminal.activeSurfaceView else { return }
        window?.makeFirstResponder(term)
    }

    /// Forward a window mouse-down (from `DismissingWindow` via the composition root) to the detail
    /// pane so an open label/assignee picker closes on a click outside it — the libghostty-hosted
    /// window doesn't deliver these to app-level `NSEvent` monitors, so the window hook is the path.
    func windowMouseDown(at pointInWindow: NSPoint) {
        center.detail.dismissPickers(forWindowClickAt: pointInWindow)
    }

    /// Reflect the active console tab's label (#73) in both places it shows: the macOS window title
    /// (`NSWindow.title`, for Mission Control / the Dock window list) and the titlebar breadcrumb's
    /// last segment. The label already identifies the console — the connection name for a connection
    /// tab (locked, so the server's OSC title can't overwrite it, per `TerminalTitlePolicy` / #29), or
    /// the shell/cwd for a local tab — so switching or renaming the active tab updates both. The
    /// titlebar is relaid out directly (not via `store.notify`) to avoid a full UI rebuild per update.
    private func updateActiveConsoleTitle() {
        let console = center.terminal.activeTabTitle
        store.onWindowTitle?(Domain.WindowTitlePolicy.title(console: console))
        store.activeConsoleTitle = console ?? ""
        titlebar.apply()
    }

    /// Focus the connection-rail search field (the ⌘K target). The field exists only when the rail is
    /// expanded, so expand it first; the rebuild that follows happens on the next runloop tick, so we
    /// defer the focus until the field has been recreated.
    func focusConnectionSearch() {
        if store.railCollapsed { store.railCollapsed = false }
        DispatchQueue.main.async { [weak self] in self?.rail.focusSearch() }
    }

    /// Open a console tab for a connection. SSH connections launch `ssh [user@]host`; local-folder
    /// connections open a shell in that directory. The dock builds the command from the connection.
    private func connect(_ id: String) {
        guard let uuid = UUID(uuidString: id),
              let conn = store.domainConnections.first(where: { $0.id == uuid }) else { return }
        store.selectedConnId = id
        // The tab is added once its route is picked (#138). The new pane only joins the window once
        // Mission Control tiles it, so focus it after that.
        center.terminal.openConnection(conn) { [weak self] in
            guard let self, self.isMissionControl else { return }
            DispatchQueue.main.async { [weak self] in self?.missionControl.focusActiveTile() }
        }
    }

    /// Reopen the terminal tabs saved from the last session (called once connections are loaded).
    /// Routes of the saved SSH tabs are picked first (#138), side by side.
    func restoreTerminalTabs() async {
        let connections = store.domainConnections
        let routes = await center.terminal.routesForSavedTabs(connections: connections)
        center.terminal.restoreTabs(connections: connections, routes: routes)
    }

    /// Console-only terminal font zoom (⌥⌘+ / ⌥⌘− / ⌥⌘0), routed from the View menu to the focused
    /// surface — independent of the global ⌘± zoom, which scales the whole UI and the terminal together.
    func zoomTerminalIn() { center.terminal.zoomActiveTerminalIn() }
    func zoomTerminalOut() { center.terminal.zoomActiveTerminalOut() }
    func zoomTerminalReset() { center.terminal.resetActiveTerminalZoom() }

    /// Split the focused terminal pane into panes (#68), routed from the menu when the console is
    /// focused. ⌘D lays them side by side (Split Right), ⇧⌘D stacks them (Split Down); ⌘] / ⌘[ move
    /// focus between panes.
    func splitTerminalRight() { center.terminal.splitFocusedPane(.horizontal) }
    func splitTerminalDown() { center.terminal.splitFocusedPane(.vertical) }
    func focusNextPane() { center.terminal.focusNeighborPane(.next) }
    func focusPreviousPane() { center.terminal.focusNeighborPane(.previous) }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        // A touch taller than the standard 28pt titlebar for breathing room; the titlebar's own
        // icons stay anchored to the traffic-light line (see TitlebarView), so they remain aligned
        // with close/minimise/zoom rather than drifting to the taller bar's centre.
        // Titlebar height scales with the UI zoom so the (globally scaled) breadcrumb/icons fit; the
        // sidebar and orgs panel scale their fixed widths the same way so their scaled contents fit.
        let barH: CGFloat = z(34)
        titlebar.frame = NSRect(x: 0, y: 0, width: w, height: barH)
        // The stall notice, when shown, sits under the titlebar and pushes the rows down.
        let noticeH: CGFloat = store.dispatchStalled ? z(34) : 0
        stallNotice.frame = NSRect(x: 0, y: barH, width: w, height: noticeH)
        let rowY = barH + noticeH, rowH = h - rowY
        // The rail keeps a fixed 266pt width (× zoom) and is parked off-screen to the left when
        // collapsed, so a toggle is a pure horizontal slide of the panel. `railSpace` is the gap it
        // leaves for the center column: 0 when collapsed (center reclaims the room), else its width.
        let railWidth: CGFloat = z(266)
        let railSpace: CGFloat = store.railCollapsed ? 0 : railWidth
        rail.frame = NSRect(x: store.railCollapsed ? -railWidth : 0, y: rowY, width: railWidth, height: rowH)
        // The repo panel mirrors the rail: fixed 312pt width (× zoom), parked off-screen to the right
        // (x = w) when collapsed so a toggle is a pure horizontal slide. `panelSpace` is the gap it
        // leaves for the center column: 0 when collapsed (center reclaims the room), else its width.
        let panelWidth: CGFloat = z(312)
        let panelSpace: CGFloat = store.repoPanelCollapsed ? 0 : panelWidth
        repoPanel.frame = NSRect(x: store.repoPanelCollapsed ? w : w - panelWidth, y: rowY, width: panelWidth, height: rowH)
        center.frame = NSRect(x: railSpace, y: rowY, width: max(0, w - railSpace - panelSpace), height: rowH)
        missionControl.frame = NSRect(x: railSpace, y: rowY, width: max(0, w - railSpace), height: rowH)
        newConn?.frame = bounds
        manageOrgs?.frame = bounds
        deviceFlow?.frame = bounds
    }
}
