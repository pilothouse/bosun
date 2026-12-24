import AppKit
import Domain

final class RepoPanelView: FlippedView {
    let store: Store
    /// Pick a repo to drive the PR/issue lists (owner, name). Wired to the data controller.
    var onSelectRepo: ((String, String) -> Void)?
    /// Pick a whole org: aggregate every repo's PRs/issues into per-repo sections. Wired to the
    /// data controller (which also clears the repo selection and expands the org).
    var onSelectOrg: ((String) -> Void)?
    /// Open an item's detail. Passes the whole item so the controller can route the detail fetch to
    /// the item's own repo (the aggregate org list mixes repos). Wired to the data controller.
    var onSelectItem: ((Item) -> Void)?
    /// Open the "manage organizations" sheet (follow/unfollow + reorder).
    var onManageOrgs: (() -> Void)?
    /// The status filter changed — ask the data controller to re-fetch the current repo in the new
    /// scope. Wired to the data controller.
    var onChangeFilter: (() -> Void)?

    /// The item the list was last auto-scrolled to, so we focus the open item once when the
    /// selection changes (e.g. restored on launch) without fighting the user's manual scrolling.
    private var focusedItemId: String?

    /// The list's scroll view, retained so its offset can be preserved across rebuilds: opening an
    /// item hydrates its detail, which repaints the whole panel — without this the list would jump
    /// back to the top on every such repaint (and on every background refresh).
    private weak var listScroll: NSScrollView?
    /// The orgs/repos scroll view, kept across rebuilds like `listScroll`: selecting an org/repo or a
    /// background refresh repaints the whole panel, which would otherwise snap this list back to the
    /// top. Recreating it every rebuild also re-parented the whole orgs document, which made AppKit
    /// walk every org and repo row twice and cost over half of each rebuild (#122).
    private weak var orgsScroll: NSScrollView?
    /// One-shot guard for the *cross-launch* orgs-scroll restore: the persisted offset is applied on
    /// the first rebuild that actually has orgs (so the content is tall enough to honor it), after
    /// which live preservation takes over. Without this, the empty "loading" render would set a live
    /// offset of 0 and the saved position would be lost.
    private var restoredOrgsScroll = false
    /// The bounds-change observer on the orgs clip view, so the user's scroll is mirrored into
    /// `store.orgsScrollOffset` for persistence. Registered once, when the scroll view is created.
    private var orgsScrollObserver: NSObjectProtocol?
    /// Identity of the list currently shown (repo/org + tab + grouping + sort + status filter). When it
    /// changes the list is a *different* list, so the row cache is cleared and the scroll resets to the
    /// top; otherwise the reconcile reuses row views in place and the scroll is held to the anchor (see
    /// `rebuild`).
    private var listIdentity = ""

    /// The persistent issue/PR list document. Created once and installed as `listScroll.documentView`
    /// for the panel's lifetime — *never* reassigned. `reconcileListDoc` mutates its row subviews in
    /// place (reusing unchanged rows, rebuilding only changed/new ones, removing vanished ones), so a
    /// refresh neither recreates the whole list nor zeroes the scroll (reassigning `documentView` would).
    private let listDoc = FlippedView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    /// Per-row view cache keyed by a stable row key — `item.id` (`owner/name#number`) for cards/tree
    /// rows, `"section:owner/name"` for headers — each paired with the render signature it was built at.
    /// `reconcileListDoc` reuses an entry when the signature matches and rebuilds it otherwise, which is
    /// what makes a refresh *surgical* (only changed rows re-materialize) instead of a full teardown.
    /// The row each view was built from is kept so a selection change can rebuild just that row (#159).
    private var listRowViews: [String: (view: NSView, sig: Int, row: ListRow)] = [:]
    /// Non-row chrome inside `listDoc` (the loading spinner and the "no match"/truncation notes). Single
    /// views with no reuse value, rebuilt every reconcile; tracked so the prior set is removed first.
    private var listChromeViews: [NSView] = []
    /// The list content signature and natural height from the last reconcile. A pure geometry pass (the
    /// orgs↔issues divider drag — content and width unchanged, so an unchanged `listSignature`) skips the
    /// per-row loop and only re-stretches `listDoc` to fill the resized viewport (the #91 drag win).
    private var lastListSig: Int?
    private var lastListContentH: CGFloat = 0
    /// Cached orgs document, reused across rebuilds when the orgs' content is unchanged — a whole-document
    /// cache (the list uses finer per-row caching). During a divider drag only `store.orgsListHeight` changes (not in the
    /// signature), so this is reused every frame; expanding/collapsing an org changes the signature so
    /// it rebuilds once. Reusing it also avoids the `AvatarView` initials-flash on relayout.
    private var cachedOrgsDoc: FlippedView?
    private var cachedOrgsSig: Int?
    private var cachedOrgsContentH: CGFloat = 0

    /// Live free-text filter over the loaded issues/PRs (title / number / labels). Like the rail's
    /// "Search connections" field (`ConnectionRailView`), the query is panel-local transient state,
    /// deliberately *not* in `Store`: a `store.notify()` per keystroke would tear the whole panel down
    /// and drop the field's focus mid-type. Typing instead rebuilds only the list document below the
    /// (sibling) field via `repopulateList()`, so the field keeps its focus and insertion point.
    private var searchQuery = ""
    /// The search row, built once and restyled in place by `layoutSearchRow` (#159): a chrome rebuild
    /// (a refresh landing, a status filter change) used to recreate the field, which dropped its focus
    /// and caret mid-word.
    private let searchCard = BoxView()
    private let searchGlyph = label("⌕", sys(13), .secondaryLabelColor)
    private let searchField = NSTextField(string: "")

    /// The chrome below the orgs seam (the seam line, the repo header, tabs, search row, controls and
    /// any open menu) and where `rebuild()` put it, so an orgs splitter drag or a vertical resize moves
    /// it by the seam's shift instead of rebuilding it (#159). See `moveChrome()`.
    private var chromeBelowSeam: [NSView] = []
    private weak var leftLine: NSView?
    private var builtOrgsHeight: CGFloat = 0
    private var builtListTop: CGFloat = 0
    /// The panel height and orgs cap the chrome was placed for; a change moves it (`moveChrome`).
    private var placedFor: (height: CGFloat, orgsCap: CGFloat)?
    /// The selected item the list rows are styled for; a change restyles just the two rows (#159).
    private var listSelection = ""
    /// The orgs list rows whose look follows the selected org or repo, with how to restyle each, so a
    /// selection change restyles them in place instead of rebuilding the orgs document (#159).
    private var orgsRowStyles: [(isSelected: () -> Bool, apply: (Bool) -> Void)] = []
    /// The selection (`selectedOrgId`, `selectedRepoKey`) the orgs rows are styled for; nil after a
    /// rebuild of the orgs document, so its rows get styled once.
    private var orgsStyledFor: [String]?

    /// The draggable splitter on the orgs↔issues seam (#91). Reuses the detail↔terminal divider
    /// machinery (`DragHandle` + `SplitLayout`). `DragHandle` owns its gesture via a tracking loop,
    /// so the drag survives this panel's full teardown/rebuild on every `layout()`; the handle is a
    /// persistent property kept out of the teardown only to avoid recreating it each rebuild.
    private let orgsHandle = DragHandle()
    /// The orgs cap captured at drag start, held for the gesture. Starting from the cap (not the
    /// displayed height) means a downward drag can't accidentally shrink a cap that already exceeds
    /// the content — so the saved preference is never corrupted in the few-orgs case.
    private var orgsDragStartCap: CGFloat = 268

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        orgsHandle.axis = .vertical
        orgsHandle.onBegin = { [weak self] in
            guard let self else { return }
            self.orgsDragStartCap = self.store.orgsListHeight
        }
        orgsHandle.onDrag = { [weak self] delta in
            guard let self else { return }
            // Orgs is the top pane and the grip sits on its bottom edge, so dragging down — a
            // negative window-space delta (y-up) — grows it; hence `- delta`. `clampExtent` keeps
            // the orgs region above its floor and the list/chrome below above theirs (#91).
            let newCap = Double(self.orgsDragStartCap - delta)
            self.store.orgsListHeight = CGFloat(SplitLayout.clampExtent(
                newCap, total: Double(self.bounds.height),
                minTerminal: SplitLayout.minOrgsListHeight,
                minDetail: Double(self.orgsBottomReserve)))
            self.needsLayout = true   // `layout()` moves the chrome to the new cap (#159)
        }
        // Persist the final cap once the drag ends, not on every frame (mirrors the terminal divider).
        orgsHandle.onEnd = { [weak self] in self?.store.persist() }

        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.lineBreakMode = .byTruncatingTail
        searchField.delegate = self
        searchCard.addSubview(searchGlyph)
        searchCard.addSubview(searchField)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The vertical space the orgs cap must always leave below its seam: the fixed header/tabs/
    /// search/controls chrome accumulated between the seam and the list in `rebuild()`, the list's
    /// bottom padding, and a few list rows so the list can never be squeezed shut. Keep the literals
    /// in sync with the `y +=` accumulation in `rebuild()`.
    private var orgsBottomReserve: CGFloat {
        z(12) + z(30) + z(38) + z(42) + z(42) + z(8) + z(160)
    }

    /// Position the persistent splitter on the orgs seam: a fat, seam-centered hit-zone (above all
    /// panes so a press near the seam from either side starts a drag, #84) with a thin centered grip
    /// pill. Re-adding it reorders it to front. Mirrors `CenterColumnView.layout()`.
    private func layoutOrgsHandle(seamY: CGFloat, width w: CGFloat, t: Theme) {
        let gripT: CGFloat = z(14)
        orgsHandle.frame = NSRect(x: 0, y: seamY - gripT / 2, width: w, height: gripT)
        let grip = BoxView(bg: t.txt5, radius: z(1.5))
        grip.frame = NSRect(x: (w - z(34)) / 2, y: (gripT - z(3)) / 2, width: z(34), height: z(3))
        orgsHandle.subviews.forEach { $0.removeFromSuperview() }
        orgsHandle.addSubview(grip)
        addSubview(orgsHandle)   // reorder to front so the seam-centered hit-zone wins (#84)
        window?.invalidateCursorRects(for: orgsHandle)
    }

    func apply() { needsLayout = true }

    /// Everything `rebuild()` draws from the store. The panel rebuilds only when one of these changed
    /// or it invalidated itself (#124): it is relaid out on every store change, and many of them —
    /// the detail pane hydrating, a refresh that fetched the same data, a rail or console change —
    /// leave it as it is. The list search query stays out: typing re-lays the list in place
    /// (`controlTextDidChange` → `reconcileListDoc`), and a full rebuild reads its current value.
    ///
    /// Three more stay out (#159), each handled by a cheaper pass in `layout()`: the selected item (an
    /// ↑/↓ restyles two list rows), and the panel height and orgs cap (a splitter drag or a vertical
    /// resize moves the chrome below the seam).
    private struct Inputs: Equatable {
        let themeKey: String
        let scale: CGFloat
        let width: CGFloat
        let orgs: [Org]
        let prs: [Item]
        let issues: [Item]
        let tab: Store.Tab
        let groupBy: Store.GroupBy
        let sortField: ItemSortField
        let sortAscending: Bool
        let prStates: Set<GitHubItemState>
        let issueStates: Set<GitHubItemState>
        let selectedOrgId: String
        let selectedRepoKey: String?
        let expandedOrgs: Set<String>
        let collapsedItems: Set<String>
        let viewMenuOpen: Bool
        let statusMenuOpen: Bool
        let isLoadingOrgs: Bool
        let isLoadingItems: Bool
        let prsTruncated: Bool
        let issuesTruncated: Bool
        let dataError: String?
        let authState: Store.AuthState
    }
    private var gate = RebuildGate<Inputs>()

    override func layout() {
        super.layout()
        let inputs = Inputs(themeKey: store.themeKey, scale: uiScale, width: bounds.width, orgs: store.visibleOrgs,
                            prs: store.prs, issues: store.issues, tab: store.tab, groupBy: store.groupBy,
                            sortField: store.sortField, sortAscending: store.sortAscending,
                            prStates: store.prStates, issueStates: store.issueStates,
                            selectedOrgId: store.selectedOrgId,
                            selectedRepoKey: store.selectedRepoKey, expandedOrgs: store.expandedOrgs,
                            collapsedItems: store.collapsedItems, viewMenuOpen: store.viewMenuOpen,
                            statusMenuOpen: store.statusMenuOpen,
                            isLoadingOrgs: store.isLoadingOrgs, isLoadingItems: store.isLoadingItems,
                            prsTruncated: store.prsTruncated, issuesTruncated: store.issuesTruncated,
                            dataError: store.dataError, authState: store.authState)
        if gate.shouldRebuild(for: inputs) {
            rebuild()
            return
        }
        if let placed = placedFor, placed != (bounds.height, store.orgsListHeight) { moveChrome() }
        if store.selectedItemId != listSelection { restyleListSelection() }
    }

    // The panel itself takes keyboard focus (never a row) so arrow navigation survives `rebuild()`,
    // which recreates every subview on each selection change but never the panel object. When the
    // terminal or the search field's editor is first responder instead, they receive keys — so
    // arrows only drive the list once the user has clicked into it.
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 125: moveSelection(by: 1)      // Down arrow → next visible item
        case 126: moveSelection(by: -1)     // Up arrow → previous visible item
        default:  super.keyDown(with: e)    // let everything else flow up the responder chain
        }
    }

    /// Move the selection by one visible row (clamped, no wrap), then select it — scrolling it into
    /// view and opening its detail, exactly as a click would. Reads `visibleListRows()` so it honors
    /// the live search / grouping / collapse / org sectioning. With nothing selected (or the selection
    /// filtered or collapsed out of view), Down selects the first visible item and Up the last.
    private func moveSelection(by delta: Int) {
        let items = visibleListRows().compactMap { $0.item }
        guard !items.isEmpty else { return }
        let target: Int
        if let cur = items.firstIndex(where: { $0.id == store.selectedItemId }) {
            let next = min(max(cur + delta, 0), items.count - 1)   // clamp at the ends
            guard next != cur else { return }                      // already at an end: true no-op
            target = next
        } else {
            target = delta > 0 ? 0 : items.count - 1               // nothing visible-selected yet
        }
        selectItem(items[target])
    }

    /// Highlight the row immediately, then ask the data controller to hydrate its detail. Grabbing
    /// first responder here is what enables arrow navigation after a click (see `keyDown`).
    private func selectItem(_ it: Item) {
        window?.makeFirstResponder(self)
        store.selectedItemId = it.id
        onSelectItem?(it)
    }

    /// Collapse or expand a grouped row's subtree (the store change triggers a rebuild).
    private func toggleCollapse(_ id: String) {
        if store.collapsedItems.contains(id) { store.collapsedItems.remove(id) }
        else { store.collapsedItems.insert(id) }
    }

    /// Collapse or expand an org's repo list in the panel (the store change triggers a rebuild).
    private func toggleOrgExpanded(_ id: String) {
        if store.expandedOrgs.contains(id) { store.expandedOrgs.remove(id) }
        else { store.expandedOrgs.insert(id) }
    }

    /// What the orgs region shows before any live data loads: a sign-in prompt when signed out,
    /// the fetch error when one occurred, otherwise the genuinely-empty result.
    private func orgsEmptyHint() -> String {
        if let error = store.dataError { return error }
        if case .signedIn = store.authState {
            // Signed in with orgs available, but the user has hidden them all via "manage".
            if !store.orgs.isEmpty { return "All organizations are hidden. Tap “manage” to show some." }
            return "No organizations for this account."
        }
        return "Sign in to GitHub to load your organizations and repositories."
    }

    // MARK: builders

    /// The orgs document. Rows are built unselected; the selected org/repo is styled by
    /// `restyleOrgsSelection()` through the `orgsRowStyles` registered here, so a selection change
    /// restyles rows in place instead of rebuilding this document (#159).
    private func orgRows(width w: CGFloat, t: Theme) -> (FlippedView, CGFloat) {
        orgsRowStyles = []
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: z(10)))
        var y: CGFloat = 0
        let head = FlippedView(frame: NSRect(x: 0, y: y, width: w, height: z(30)))
        let hl = label("ORGANIZATIONS", mono(9.5, .semibold), t.txt4)
        hl.frame = NSRect(x: z(14), y: z(9), width: z(160), height: z(14)); head.addSubview(hl)
        // The "manage" link opens the follow/unfollow + reorder sheet.
        let manage = ClickRow(bg: nil, radius: z(5))
        manage.hoverColor = t.hover
        manage.frame = NSRect(x: w - z(78), y: z(4), width: z(66), height: z(24))
        manage.onClick = { [weak self] in self?.onManageOrgs?() }
        let manageLabel = label("manage", sys(11, .semibold), t.accent, align: .right)
        manageLabel.frame = NSRect(x: 0, y: z(5), width: z(58), height: z(14)); manage.addSubview(manageLabel)
        head.addSubview(manage)
        doc.addSubview(head); y += z(30)

        let orgs = store.visibleOrgs
        if orgs.isEmpty {
            // First load: show a spinner; only fall back to the text hint once the fetch settles.
            if store.isLoadingOrgs {
                let spinner = makeSpinner(size: z(18))
                spinner.frame.origin = NSPoint(x: z(14), y: y + z(6)); doc.addSubview(spinner)
            } else {
                let hint = label(orgsEmptyHint(), sys(11.5), t.txt4, lines: 0)
                hint.frame = NSRect(x: z(14), y: y + z(4), width: w - z(28), height: z(34)); doc.addSubview(hint)
            }
            doc.frame.size.height = y + z(44)
            return (doc, y + z(44))
        }

        // A permanent aggregator pinned above the per-org rows: selecting it shows every visible
        // org's PRs/issues (the personal group included) as per-repo sections. It's not an entry in
        // `store.orgs` — so it can't be hidden/reordered in the manage sheet — and is backed by the
        // `Org.allOrgsID` sentinel, which the controller/store resolve to the union of visible repos.
        // A leaf row: no expand caret, since expanding would just duplicate the per-org rows below.
        let allRow = ClickRow(radius: z(6))
        allRow.hoverColor = t.hover
        allRow.frame = NSRect(x: 0, y: y, width: w, height: z(36))
        allRow.onClick = { [weak self] in self?.onSelectOrg?(Org.allOrgsID) }
        let allSq = BoxView(radius: z(6))
        allSq.frame = NSRect(x: z(14), y: z(7), width: z(22), height: z(22))
        let allGlyph = label("▦", sys(12, .bold), t.accent, align: .center)
        allGlyph.frame = NSRect(x: 0, y: z(4), width: z(22), height: z(15))
        allSq.addSubview(allGlyph); allRow.addSubview(allSq)
        orgsRowStyles.append((isSelected: { [store] in store.selectedOrgId == Org.allOrgsID }, apply: { selected in
            allRow.setBase(selected ? t.accentbg : nil)
            allSq.style(bg: selected ? t.accent : t.accentbg2)
            allGlyph.textColor = selected ? .white : t.accent
        }))
        let allName = label("All organizations", sys(12.5, .semibold), t.txt)
        allName.frame = NSRect(x: z(46), y: z(9), width: w - z(46) - z(60), height: z(18)); allRow.addSubview(allName)
        let allCount = label("\(store.allOrgRepos.count)", mono(10), t.txt4, align: .right)
        allCount.frame = NSRect(x: w - z(56), y: z(9), width: z(24), height: z(18)); allRow.addSubview(allCount)
        doc.addSubview(allRow); y += z(36)

        for org in orgs {
            let expanded = store.expandedOrgs.contains(org.id)
            let row = ClickRow(radius: z(6))
            row.hoverColor = t.hover
            row.frame = NSRect(x: 0, y: y, width: w, height: z(36))
            // Clicking the row body selects the org (clearing any repo highlight), expands it, and
            // loads its aggregated items — the controller owns that selection + fetch. Clicking the
            // *already-selected* org instead toggles its repo list (collapse/expand) and stays
            // selected, so the caret isn't the only way to collapse it.
            row.onClick = { [weak self] in
                guard let self else { return }
                if self.store.selectedOrgId == org.id { self.toggleOrgExpanded(org.id) }
                else { self.onSelectOrg?(org.id) }
            }
            let sq = AvatarView(size: z(22), cornerRadius: z(6), url: org.avatarURL,
                                placeholderColor: org.color,
                                initials: String(org.name.prefix(2)).uppercased(),
                                initialsFont: sys(9, .bold), initialsColor: .white)
            sq.frame = NSRect(x: z(14), y: z(7), width: z(22), height: z(22))
            row.addSubview(sq)
            let nm = label(org.name, sys(12.5, .semibold), t.txt)
            nm.frame = NSRect(x: z(46), y: z(9), width: w - z(46) - z(60), height: z(18)); row.addSubview(nm)
            let rc = label("\(org.repos.count)", mono(10), t.txt4, align: .right)
            rc.frame = NSRect(x: w - z(56), y: z(9), width: z(24), height: z(18)); row.addSubview(rc)
            // The caret is a nested ClickRow that toggles collapse without selecting — a shortcut to
            // collapse an org you haven't selected (mirrors the grouped-row caret). Its accent tint is
            // the org row's selected glyph cue.
            let caretBox = ClickRow(bg: nil, radius: z(4))
            caretBox.hoverColor = t.hover
            caretBox.frame = NSRect(x: w - z(30), y: z(6), width: z(24), height: z(24))
            caretBox.onClick = { [weak self] in self?.toggleOrgExpanded(org.id) }
            let caret = label(expanded ? "▾" : "▸", sys(10), t.txt4, align: .center)
            caret.frame = NSRect(x: z(6), y: z(3), width: z(12), height: z(18)); caretBox.addSubview(caret)
            row.addSubview(caretBox)
            orgsRowStyles.append((isSelected: { [store] in store.selectedOrgId == org.id }, apply: { selected in
                row.setBase(selected ? t.accentbg : nil)
                caret.textColor = selected ? t.accent : t.txt4
            }))
            doc.addSubview(row); y += z(36)

            if expanded {
                for rp in org.repos {
                    let repoKey = "\(rp.owner)/\(rp.name)"
                    let rr = ClickRow(radius: z(6))
                    rr.hoverColor = t.hover
                    rr.frame = NSRect(x: 0, y: y, width: w, height: z(28))
                    rr.onClick = { [weak self] in self?.onSelectRepo?(rp.owner, rp.name) }
                    let g = label("◇", sys(10), t.txt4)
                    g.frame = NSRect(x: z(30), y: z(6), width: z(12), height: z(16)); rr.addSubview(g)
                    let rn = label(rp.name, sys(12), t.txt2)
                    rn.frame = NSRect(x: z(46), y: z(5), width: w - z(46) - z(50), height: z(16)); rr.addSubview(rn)
                    let open = BoxView(bg: t.accentbg2, radius: z(9))
                    let ow = label("\(rp.open)", sys(9.5, .semibold), t.accent, align: .center)
                    let oww = max(z(20), ow.intrinsicContentSize.width + z(12))
                    open.frame = NSRect(x: w - oww - z(14), y: z(6), width: oww, height: z(16))
                    ow.frame = open.bounds; open.addSubview(ow); rr.addSubview(open)
                    let isSelected = { [store] in store.selectedRepoKey == repoKey }
                    orgsRowStyles.append((isSelected: isSelected, apply: { selected in
                        rr.setBase(selected ? t.accentbg : nil)
                        g.textColor = selected ? t.accent : t.txt4
                        rn.textColor = selected ? t.txt : t.txt2
                    }))
                    doc.addSubview(rr); y += z(28)
                }
                y += z(4)
            }
        }
        doc.frame.size.height = y
        return (doc, y)
    }

    /// A cheap fingerprint of everything `orgRows` renders, so `ensureOrgsDoc` can tell a pure
    /// geometry change (the divider drag) — where nothing here changes — from a real content change
    /// (loading, expand/collapse, a data refresh). Folds into one `Int` via `Hasher`; over-inclusion
    /// only costs a spurious rebuild, which never happens mid-drag. The selected org/repo stays out:
    /// `restyleOrgsSelection()` restyles those rows in place (#159).
    private func orgsSignature(width w: CGFloat, t: Theme) -> Int {
        var h = Hasher()
        h.combine(w); h.combine(uiScale); h.combine(t.key)
        h.combine(store.isLoadingOrgs); h.combine(store.dataError ?? "")
        // `authState` isn't Hashable and only its *case* drives the empty-state hint, so fold a
        // discriminator: signed-in shows orgs/hint, everything else shows the sign-in prompt.
        h.combine({ if case .signedIn = store.authState { return true } else { return false } }())
        for id in store.expandedOrgs.sorted() { h.combine(id) }
        for org in store.visibleOrgs {
            h.combine(org.id); h.combine(org.name); h.combine(org.repos.count)
            for rp in org.repos { h.combine(rp.owner); h.combine(rp.name); h.combine(rp.open) }
        }
        return h.finalize()
    }

    /// Return the orgs document to install, building it via `orgRows` only when its signature changed;
    /// otherwise reuse the cached view (reparented into the fresh scroll view by the caller). Returns
    /// the natural content height so the caller can size/clamp the scroll region. See `cachedOrgsDoc`.
    private func ensureOrgsDoc(width w: CGFloat, t: Theme) -> CGFloat {
        let sig = orgsSignature(width: w, t: t)
        if sig != cachedOrgsSig || cachedOrgsDoc == nil {
            let (built, contentH) = orgRows(width: w, t: t)
            cachedOrgsDoc = built
            cachedOrgsSig = sig
            cachedOrgsContentH = contentH
            orgsStyledFor = nil
        }
        cachedOrgsDoc?.frame.size.width = w
        restyleOrgsSelection()
        return cachedOrgsContentH
    }

    /// Style the orgs rows for the current org/repo selection, when it differs from the one they show.
    private func restyleOrgsSelection() {
        let selection = [store.selectedOrgId, store.selectedRepoKey ?? ""]
        guard selection != orgsStyledFor else { return }
        orgsStyledFor = selection
        for style in orgsRowStyles { style.apply(style.isSelected()) }
    }

    private func itemCard(_ it: Item, width w: CGFloat, t: Theme) -> ClickRow {
        let selected = store.selectedItemId == it.id
        let card = ClickRow(bg: t.card, radius: z(9))
        card.hoverColor = t.hover
        card.frame = NSRect(x: z(10), y: 0, width: w - z(20), height: z(52))
        card.layer?.borderWidth = 1
        card.layer?.borderColor = (selected ? t.accent : t.cardbr).cgColor
        card.onClick = { [weak self] in self?.selectItem(it) }
        let cw = w - z(20)

        let dot = Dot(it.dotColor, z(8), radius: z(4))
        dot.frame.origin = NSPoint(x: z(10), y: z(10)); card.addSubview(dot)
        let num = label(it.num, mono(11), t.txt3)
        num.frame = NSRect(x: z(24), y: z(8), width: z(48), height: z(14)); card.addSubview(num)
        // Tooltip only when the ID is too long to fit (6+ digits), same truncation rule as the title.
        if fitW(num) > num.frame.width { num.toolTip = it.num }
        let title = label(it.title, sys(12.5, .medium), t.txt)
        title.frame = NSRect(x: z(74), y: z(8), width: cw - z(74) - z(70), height: z(14)); card.addSubview(title)
        // Tooltip only when the title is actually truncated — `fitW` is the width it needs to render
        // in full, so if that exceeds the label's frame the row is showing a tail ellipsis.
        if fitW(title) > title.frame.width { title.toolTip = it.title }
        let st = label(it.statusLabel, sys(10, .semibold), it.statusColor, align: .right)
        st.frame = NSRect(x: cw - z(76), y: z(8), width: z(70), height: z(14)); card.addSubview(st)

        let ml = label(it.metaLeft, mono(10), t.txt4)
        ml.frame = NSRect(x: z(25), y: z(28), width: cw / 2, height: z(14)); card.addSubview(ml)
        let mr = label(it.metaRight, mono(10), it.agentColor, align: .right)
        mr.frame = NSRect(x: cw - z(110), y: z(28), width: z(104), height: z(14)); card.addSubview(mr)
        return card
    }

    private func groupedRow(_ it: Item, indent: CGFloat, hasChildren: Bool,
                            width w: CGFloat, t: Theme) -> ClickRow {
        let selected = store.selectedItemId == it.id
        let row = ClickRow(bg: selected ? t.accentbg : nil, radius: z(6))
        row.hoverColor = t.hover
        row.frame = NSRect(x: z(8), y: 0, width: w - z(16), height: z(27))
        row.onClick = { [weak self] in self?.selectItem(it) }
        let cw = w - z(16)
        // A disclosure caret sits in the indent gutter (left of the glyph) for rows with children;
        // it's a nested ClickRow so clicking it toggles collapse instead of selecting the row.
        if hasChildren {
            let collapsed = store.collapsedItems.contains(it.id)
            let caret = ClickRow(bg: nil, radius: z(4))
            caret.hoverColor = t.hover
            caret.frame = NSRect(x: indent, y: z(3), width: z(14), height: z(21))
            caret.onClick = { [weak self] in self?.toggleCollapse(it.id) }
            let cl = label(collapsed ? "▸" : "▾", sys(9), t.txt4, align: .center)
            cl.frame = NSRect(x: 0, y: z(5), width: z(14), height: z(12)); caret.addSubview(cl)
            row.addSubview(caret)
        }
        let g = label(it.glyph, sys(11), it.gcolor, align: .center)
        g.frame = NSRect(x: indent + z(14), y: z(6), width: z(14), height: z(14)); row.addSubview(g)
        let num = label(it.num, mono(11), t.txt3)
        num.frame = NSRect(x: indent + z(32), y: z(6), width: z(46), height: z(14)); row.addSubview(num)
        // Tooltip only when the ID is too long to fit (6+ digits), same truncation rule as the title.
        if fitW(num) > num.frame.width { num.toolTip = it.num }
        let title = label(it.title, sys(12), selected ? t.txt : t.txt2)
        title.frame = NSRect(x: indent + z(80), y: z(6), width: cw - indent - z(80) - z(22), height: z(14)); row.addSubview(title)
        // Tooltip only when the title is actually truncated (see `itemCard`).
        if fitW(title) > title.frame.width { title.toolTip = it.title }
        if it.blocked != nil {
            let b = label("⊘", sys(10), Status.red, align: .center)
            b.frame = NSRect(x: cw - z(20), y: z(6), width: z(14), height: z(14)); row.addSubview(b)
        }
        return row
    }

    /// Tree rows (id, depth, hasChildren — in list order) for `items`, nested by the active grouping:
    /// sub-issue parent ("By parent") or first blocker ("By blocked-by"). Relationships are same-repo
    /// numbers, keyed to the related item's composite id (`repo#number`) so they match the unique ids
    /// in `order`. The pure `GitHubItemTree` rule keeps roots/siblings in list order, treats an item
    /// whose related item isn't in view as a root, guards cycles, and honors collapse. Shared by the
    /// single-repo tree and each per-repo section of the aggregate org view.
    private func groupedTreeRows(_ items: [Item]) -> [GitHubItemTree.Row<String>] {
        let parentOf: [String: String] = items.reduce(into: [:]) { map, it in
            if let key = store.groupBy == .blocked ? it.blocked : it.parent {
                map[it.id] = "\(it.repo)#\(key)"
            }
        }
        return GitHubItemTree.rows(order: items.map(\.id), parentOf: parentOf,
                                   collapsed: store.collapsedItems)
    }

    /// A collapsible section header for the aggregate org view — one per repo, showing the repo's
    /// name and its item count. Clicking it toggles the section's collapse, keyed in `collapsedItems`
    /// by the repo's `owner/name` (which can't collide with an item's `repo#number`). In the "All
    /// organizations" scope the sections span multiple owners, so `showOwner` renders the full
    /// `owner/name` for disambiguation; a single org's sections share its owner and show just the name.
    private func repoSectionHeader(_ repoKey: String, count: Int, collapsed: Bool, showOwner: Bool,
                                   width w: CGFloat, t: Theme) -> ClickRow {
        let row = ClickRow(bg: nil, radius: z(6))
        row.hoverColor = t.hover
        row.frame = NSRect(x: z(8), y: 0, width: w - z(16), height: z(26))
        row.onClick = { [weak self] in self?.toggleCollapse(repoKey) }
        let shortName = showOwner ? repoKey : String(repoKey.split(separator: "/").last ?? Substring(repoKey))
        let caret = label(collapsed ? "▸" : "▾", sys(9), t.txt4, align: .center)
        caret.frame = NSRect(x: z(6), y: z(6), width: z(12), height: z(14)); row.addSubview(caret)
        let nm = label(shortName, sys(11.5, .semibold), t.txt2)
        nm.frame = NSRect(x: z(22), y: z(5), width: w - z(22) - z(50), height: z(16)); row.addSubview(nm)
        let cnt = label("\(count)", mono(10), t.txt4, align: .right)
        cnt.frame = NSRect(x: w - z(16) - z(40), y: z(5), width: z(32), height: z(16)); row.addSubview(cnt)
        return row
    }

    // MARK: layout

    /// The orgs scroll view, built once (see `orgsScroll`). Mirrors the user's scroll into the store
    /// for persistence — only after the cross-launch restore has run, so the empty/loading renders
    /// can't clobber the saved offset. A plain store write (no repaint); the next `persist()` saves it.
    private func makeOrgsScroll() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        if let token = orgsScrollObserver { NotificationCenter.default.removeObserver(token) }
        orgsScrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
            queue: .main) { [weak self, weak scroll] _ in
            guard let self, let scroll, self.restoredOrgsScroll else { return }
            self.store.orgsScrollOffset = Double(scroll.contentView.bounds.origin.y)
        }
        orgsScroll = scroll
        return scroll
    }

    private func rebuild() {
        let started = ProcessInfo.processInfo.systemUptime
        defer { Log.ui.debug("repo panel rebuild: \(Self.millis(since: started), privacy: .public) ms") }
        // Capture the orgs list's scroll position before the rebuild, so it can be put back if the
        // orgs document is swapped for a new one (which resets the clip view) or clamped if it shrank.
        // The PR/issue list keeps its place differently — see the anchor logic in `layoutList`,
        // where the persistent `listDoc` means the scroll is never zeroed in the first place.
        let priorOrgsOffset = orgsScroll?.contentView.bounds.origin
        // Keep the persistent orgs splitter, both scroll views and the search row out of the teardown;
        // everything else is rebuilt from scratch. Reusing the scroll views (rather than recreating them
        // every rebuild) is what lets an in-flight trackpad/momentum scroll survive a repaint — removing
        // one from the hierarchy mid-scroll would halt the gesture (the aggregate-org scroll-stops bug).
        let keptViews: [NSView?] = [self.listScroll, self.orgsScroll, searchCard]
        subviews.forEach { view in
            if view !== orgsHandle && !keptViews.contains(where: { $0 === view }) { view.removeFromSuperview() }
        }
        chromeBelowSeam = []
        placedFor = nil
        let t = store.theme
        layer?.backgroundColor = t.panel.cgColor
        let w = bounds.width
        guard w > 60 else { return }
        let lb = BoxView(bg: t.line)
        lb.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height); addSubview(lb)
        leftLine = lb

        // 1. Orgs (scroll region; the user-draggable cap from `store.orgsListHeight`). The document is
        // cached and reused when its content is unchanged, so the divider drag doesn't rebuild it.
        let orgsContentH = ensureOrgsDoc(width: w, t: t)
        let orgsH = orgsRegionHeight(contentHeight: orgsContentH)
        let orgsScroll = self.orgsScroll ?? makeOrgsScroll()
        orgsScroll.frame = NSRect(x: 0, y: 0, width: w, height: orgsH)
        // Swap the document only when `ensureOrgsDoc` built a new one: re-attaching the same document
        // walks its whole subtree for nothing.
        if orgsScroll.documentView !== cachedOrgsDoc { orgsScroll.documentView = cachedOrgsDoc }
        if orgsScroll.superview == nil { addSubview(orgsScroll) }
        // Restore the user's place. On the first populated render, apply the *persisted* offset
        // (cross-launch restore); thereafter keep the live offset across repaints (selecting an
        // org/repo, a background refresh, expanding an org) — a new document resets the clip view,
        // so it is put back. Clamp to the new content in case the list shrank — e.g. an org
        // collapsed — so we never land in empty space. Scroll only when that moves anything.
        let targetY: CGFloat
        if !restoredOrgsScroll, !store.orgs.isEmpty {
            targetY = CGFloat(store.orgsScrollOffset)
            restoredOrgsScroll = true
        } else {
            targetY = priorOrgsOffset?.y ?? 0
        }
        let maxOrgsY = max(0, (cachedOrgsDoc?.frame.height ?? 0) - orgsScroll.contentView.bounds.height)
        let clampedY = min(max(0, targetY), maxOrgsY)
        if orgsScroll.contentView.bounds.origin.y != clampedY {
            orgsScroll.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
            orgsScroll.reflectScrolledClipView(orgsScroll.contentView)
        }
        let ob = BoxView(bg: t.line)
        ob.frame = NSRect(x: 0, y: orgsH, width: w, height: 1); addChrome(ob)

        // 2. Repo header + tabs.
        var y = orgsH + z(12)
        let scopeTitle = store.scopeTitle
        let repoTitle = label(scopeTitle.isEmpty ? "No repository" : scopeTitle,
                              sys(13, .bold), scopeTitle.isEmpty ? t.txt4 : t.txt)
        var titleW = w - z(28)
        // The selected repo's star count sits to the right of its name — repo scope only (an org's
        // aggregate has no single total), public repos only (a private repo's count is withheld, #20).
        if let rp = store.selectedRepo, !rp.isPrivate {
            let starFont = sys(12, .semibold)
            let starText = "★ \(rp.stars)"
            let sw = fitW(starText, starFont)
            let star = label(starText, starFont, t.txt3, align: .right)
            star.frame = NSRect(x: w - z(14) - sw, y: y, width: sw, height: z(18)); addChrome(star)
            titleW -= sw + z(8)
        }
        repoTitle.frame = NSRect(x: z(14), y: y, width: titleW, height: z(18)); addChrome(repoTitle)
        y += z(30)

        let tabW = (w - z(28) - z(5)) / 2
        let prSel = store.tab == .prs
        let prTab = ClickRow(bg: prSel ? t.accentbg2 : t.card, radius: z(7))
        prTab.frame = NSRect(x: z(14), y: y, width: tabW, height: z(28))
        let prL = label("PRs · \(store.visiblePRs.count)", sys(11.5, .semibold), prSel ? t.accent : t.txt3, align: .center)
        prL.frame = NSRect(x: 0, y: z(6), width: tabW, height: z(16)); prTab.addSubview(prL)
        prTab.onClick = { [weak self] in self?.store.tab = .prs }
        addChrome(prTab)

        let isSel = store.tab == .issues
        let isTab = ClickRow(bg: isSel ? t.accentbg2 : t.card, radius: z(7))
        isTab.frame = NSRect(x: z(14) + tabW + z(5), y: y, width: tabW, height: z(28))
        let isL = label("Issues · \(store.visibleIssues.count)", sys(11.5, .semibold), isSel ? t.accent : t.txt3, align: .center)
        isL.frame = NSRect(x: 0, y: z(6), width: tabW, height: z(16)); isTab.addSubview(isL)
        isTab.onClick = { [weak self] in self?.store.tab = .issues }
        addChrome(isTab)
        y += z(38)

        // 2.5 Search row: a live free-text filter over the loaded list (title / number / labels),
        // modeled on the rail's search field. A keystroke rebuilds only the list document (see
        // `repopulateList`), and the row itself is never rebuilt, so the field keeps focus.
        layoutSearchRow(y: y, width: w, t: t)
        chromeBelowSeam.append(searchCard)
        y += z(42)

        // 3. Controls row: the View (grouping) icon button, the inline sort control, and the status
        // filter share one row. View is shrunk to icon-only to free room for the sort control between.
        let gap: CGFloat = z(6)
        let viewW: CGFloat = z(50)
        let statusW: CGFloat = z(92)
        let sortX = z(12) + viewW + gap
        let statusX = w - z(12) - statusW
        let sortW = statusX - gap - sortX
        addChrome(dropdownButton(x: z(12), y: y, width: viewW, t: t, icon: "≣", text: "") { [weak self] in
            guard let self else { return }
            self.store.statusMenuOpen = false
            self.store.viewMenuOpen.toggle()
        })
        addChrome(sortControl(x: sortX, y: y, width: sortW, t: t))
        addChrome(dropdownButton(x: statusX, y: y, width: statusW, t: t, icon: "⚑",
                                 text: statusSummary()) { [weak self] in
            guard let self else { return }
            self.store.viewMenuOpen = false
            self.store.statusMenuOpen.toggle()
        })
        // Publish the regions where a click must NOT dismiss an open dropdown — the View/Status
        // toggle buttons and whichever menu is open — in window coords, for the window's `sendEvent`
        // to consult. The sort control opens no menu, so it's deliberately not listed: a tap there
        // both dismisses an open menu and applies the sort.
        if store.viewMenuOpen || store.statusMenuOpen {
            var rects = [NSRect(x: z(12), y: y, width: viewW, height: z(32)),
                         NSRect(x: statusX, y: y, width: statusW, height: z(32))]
            if store.viewMenuOpen {
                // The View menu stays full-width below the row — the grouping labels need the room.
                rects.append(NSRect(x: z(12), y: y + z(36), width: w - z(24),
                                    height: CGFloat(Store.GroupBy.allCases.count) * z(36) + z(10)))
            }
            if store.statusMenuOpen {
                rects.append(NSRect(x: statusX, y: y + z(36), width: statusW,
                                    height: CGFloat(statusOptions.count) * z(36) + z(10)))
            }
            store.menuDismissRects = rects.map { convert($0, to: nil) }
        } else {
            store.menuDismissRects = []
        }
        let listTop = y + z(42)

        // 4. List body. Reuse the persistent scroll view (kept out of the teardown above) rather than
        // recreating it, so a live scroll survives the repaint; only its frame is updated here.
        let listScroll = self.listScroll ?? NSScrollView()
        listScroll.frame = NSRect(x: 0, y: listTop, width: w, height: bounds.height - listTop - z(8))
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        if listScroll.superview == nil { addSubview(listScroll) }
        self.listScroll = listScroll
        layoutList(in: listScroll, width: w, t: t)

        // Dropdown overlay.
        if store.viewMenuOpen {
            let menu = BoxView(bg: t.panel, radius: z(10), border: t.line2)
            let mh = CGFloat(Store.GroupBy.allCases.count) * z(36) + z(10)
            menu.frame = NSRect(x: z(12), y: y + z(36), width: w - z(24), height: mh)
            dropShadow(on: menu)
            var my: CGFloat = z(5)
            for g in Store.GroupBy.allCases {
                let on = store.groupBy == g
                let row = ClickRow(bg: on ? t.accentbg : nil, radius: z(7))
                row.hoverColor = t.hover
                row.frame = NSRect(x: z(5), y: my, width: w - z(24) - z(10), height: z(34))
                let chk = label(on ? "✓" : "", sys(11), t.accent); chk.frame = NSRect(x: z(10), y: z(9), width: z(14), height: z(16)); row.addSubview(chk)
                let gl = label(g.rawValue, sys(12.5), t.txt); gl.frame = NSRect(x: z(30), y: z(9), width: z(160), height: z(16)); row.addSubview(gl)
                row.onClick = { [weak self] in
                    self?.store.groupBy = g
                    self?.store.viewMenuOpen = false
                }
                menu.addSubview(row); my += z(36)
            }
            addChrome(menu)
        }

        // Status filter overlay — a multi-check menu of the active tab's states (Open/Closed, plus
        // Merged for PRs). Toggling keeps the menu open so several states can be flipped at once.
        if store.statusMenuOpen {
            let options = statusOptions
            let selected = store.tab == .prs ? store.prStates : store.issueStates
            let menu = BoxView(bg: t.panel, radius: z(10), border: t.line2)
            let mh = CGFloat(options.count) * z(36) + z(10)
            menu.frame = NSRect(x: statusX, y: y + z(36), width: statusW, height: mh)
            dropShadow(on: menu)
            var my: CGFloat = z(5)
            for state in options {
                let on = selected.contains(state)
                let row = ClickRow(bg: on ? t.accentbg : nil, radius: z(7))
                row.hoverColor = t.hover
                row.frame = NSRect(x: z(5), y: my, width: statusW - z(10), height: z(34))
                let chk = label(on ? "✓" : "", sys(11), t.accent); chk.frame = NSRect(x: z(10), y: z(9), width: z(14), height: z(16)); row.addSubview(chk)
                let gl = label(Self.stateName(state), sys(12.5), t.txt); gl.frame = NSRect(x: z(30), y: z(9), width: statusW - z(40), height: z(16)); row.addSubview(gl)
                row.onClick = { [weak self] in self?.toggleStatus(state) }
                menu.addSubview(row); my += z(36)
            }
            addChrome(menu)
        }

        // The orgs/issues splitter sits on the seam, added last so it's frontmost (#84). Only shown
        // when there are orgs to resize; otherwise (signed out / first load) there's nothing to drag.
        if store.visibleOrgs.isEmpty {
            orgsHandle.removeFromSuperview()
        } else {
            layoutOrgsHandle(seamY: orgsH, width: w, t: t)
        }
        builtOrgsHeight = orgsH
        builtListTop = listTop
        placedFor = (bounds.height, store.orgsListHeight)
    }

    /// Whole milliseconds since `start` (a `systemUptime`), for the debug rebuild log.
    private static func millis(since start: TimeInterval) -> Int {
        Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
    }

    /// Add a piece of the chrome below the orgs seam, so `moveChrome()` can move it with the seam.
    private func addChrome(_ view: NSView) {
        addSubview(view)
        chromeBelowSeam.append(view)
    }

    /// The orgs region's height: the user's cap from `store.orgsListHeight`, clamped so the orgs region
    /// keeps its floor and the chrome + list below it keep theirs — the same `SplitLayout` clamp the
    /// divider drag uses (#91). Once there are orgs the region holds the cap and scrolls internally, so
    /// expanding/collapsing an org never resizes the list below it; before any load it hugs the hint.
    private func orgsRegionHeight(contentHeight: CGFloat) -> CGFloat {
        let cap = CGFloat(SplitLayout.clampExtent(
            Double(store.orgsListHeight), total: Double(bounds.height),
            minTerminal: SplitLayout.minOrgsListHeight, minDetail: Double(orgsBottomReserve)))
        return store.visibleOrgs.isEmpty ? min(contentHeight, cap) : cap
    }

    /// An orgs splitter drag or a vertical resize: nothing the chrome shows changed, only where the
    /// seam sits and how tall the list is. Move the existing chrome by the seam's shift and resize the
    /// two scroll regions, instead of rebuilding ~40 views per drag frame (#159). An open menu's
    /// click-guard rects are window coordinates published by `rebuild()`, so with one open it rebuilds.
    private func moveChrome() {
        guard let listScroll, let orgsScroll, !store.viewMenuOpen, !store.statusMenuOpen else {
            rebuild()
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        defer { Log.ui.debug("repo panel move: \(Self.millis(since: started), privacy: .public) ms") }
        let orgsH = orgsRegionHeight(contentHeight: cachedOrgsContentH)
        let shift = orgsH - builtOrgsHeight
        if shift != 0 {
            orgsScroll.frame.size.height = orgsH
            // A taller region may now show past the end of the orgs: pull the offset back in, as
            // `rebuild()` does.
            let maxOrgsY = max(0, (cachedOrgsDoc?.frame.height ?? 0) - orgsScroll.contentView.bounds.height)
            if orgsScroll.contentView.bounds.origin.y > maxOrgsY {
                orgsScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOrgsY))
                orgsScroll.reflectScrolledClipView(orgsScroll.contentView)
            }
            for view in chromeBelowSeam { view.frame.origin.y += shift }
            builtOrgsHeight = orgsH
            builtListTop += shift
        }
        leftLine?.frame.size.height = bounds.height
        listScroll.frame = NSRect(x: 0, y: builtListTop, width: bounds.width,
                                  height: bounds.height - builtListTop - z(8))
        // The list content is unchanged, so this only re-stretches `listDoc` to the new viewport — unless
        // the selection moved in the same pass: then it restyles the rows for it and scrolls it into view.
        focusSelectedItem(at: reconcileListDoc(into: listScroll, width: bounds.width, t: store.theme))
        if orgsHandle.superview != nil { layoutOrgsHandle(seamY: orgsH, width: bounds.width, t: store.theme) }
        placedFor = (bounds.height, store.orgsListHeight)
    }

    /// Lay the list out against the current store: reconcile its rows, keep the user's place, and
    /// bring a newly selected item into view.
    private func layoutList(in listScroll: NSScrollView, width w: CGFloat, t: Theme) {
        // The list's identity — repo/org + tab + grouping + sort + status filter. A change means a
        // *different* list (not a refresh of the same one): drop the row cache and send the scroll back
        // to the top. When it's unchanged, anchor the scroll to whatever the user is looking at, so a
        // refresh (changed items, reorder, insert-above) never makes the list jump.
        let identity = [store.selectedOrgId, store.selectedRepoKey ?? "", store.tab.rawValue, store.groupBy.storageKey,
                        store.sortField.rawValue + (store.sortAscending ? "↑" : "↓"),
                        store.prStates.map(\.rawValue).sorted().joined(separator: ","),
                        store.issueStates.map(\.rawValue).sorted().joined(separator: ",")]
            .joined(separator: "|")
        let identityChanged = identity != listIdentity

        // Capture the topmost visible row *before* reconciling (same-list refresh only), so we can pin it
        // back to the same on-screen spot afterward — the "don't jump" anchor. Keyed by row key so it
        // works for item rows and section headers alike; `delta` is the row's offset below the viewport
        // top (may be slightly negative when a row straddles the top edge — the relationship is kept).
        var anchor: (key: String, delta: CGFloat)?
        if !identityChanged {
            let offsetY = listScroll.contentView.bounds.origin.y
            var topKey: String?
            var topMinY = CGFloat.greatestFiniteMagnitude
            for (key, entry) in listRowViews where entry.view.frame.maxY > offsetY + 1 {
                if entry.view.frame.minY < topMinY { topMinY = entry.view.frame.minY; topKey = key }
            }
            if let topKey { anchor = (topKey, topMinY - offsetY) }
        }

        // A different list: drop the reused rows and force a full reconcile so nothing stale survives.
        if identityChanged {
            listRowViews.values.forEach { $0.view.removeFromSuperview() }
            listRowViews.removeAll(keepingCapacity: true)
            lastListSig = nil
        }

        let selectedRect = reconcileListDoc(into: listScroll, width: w, t: t)

        // Restore the user's place. A different list starts at the top; a same-list refresh re-pins the
        // captured anchor (clamped to the new content) so what the user was viewing stays put.
        let clip = listScroll.contentView
        if identityChanged {
            clip.scroll(to: .zero)
            listScroll.reflectScrolledClipView(clip)
        } else if let anchor, let entry = listRowViews[anchor.key] {
            let maxY = max(0, listDoc.frame.height - clip.bounds.height)
            let y = min(max(0, entry.view.frame.minY - anchor.delta), maxY)
            if abs(clip.bounds.origin.y - y) > 0.5 {
                clip.scroll(to: NSPoint(x: 0, y: y))
                listScroll.reflectScrolledClipView(clip)
            }
        }
        listIdentity = identity
        focusSelectedItem(at: selectedRect)
    }

    /// Only the selected item changed (↑/↓, a click): nothing else the panel shows did, so rebuild just
    /// the row that lost the selection and the one that gained it, in place (#159) — not the chrome,
    /// and not a pass over every row. Both rows' signatures and `listSelection` stay current, so the
    /// list's no-change fast path still holds for the next geometry-only pass (an orgs splitter drag).
    private func restyleListSelection() {
        let started = ProcessInfo.processInfo.systemUptime
        defer { Log.ui.debug("repo panel selection: \(Self.millis(since: started), privacy: .public) ms") }
        let previous = listSelection
        listSelection = store.selectedItemId
        let t = store.theme, w = bounds.width
        var selectedRect: NSRect?
        for key in [previous, store.selectedItemId] where !key.isEmpty {
            guard let entry = listRowViews[key] else { continue }
            let view = buildRow(entry.row, width: w, t: t)
            view.frame.origin = entry.view.frame.origin
            listDoc.replaceSubview(entry.view, with: view)
            listRowViews[key] = (view, rowSignature(for: entry.row, width: w, t: t), entry.row)
            if key == store.selectedItemId { selectedRect = view.frame }
        }
        focusSelectedItem(at: selectedRect)
    }

    /// Focus the open item: scroll it into view once when the selection changes (e.g. restored on
    /// launch, or switched to its tab), but never on a plain repaint — so manual scrolling sticks.
    private func focusSelectedItem(at rect: NSRect?) {
        if store.selectedItemId.isEmpty {
            focusedItemId = nil
        } else if let rect, store.selectedItemId != focusedItemId {
            focusedItemId = store.selectedItemId
            DispatchQueue.main.async { [weak self] in self?.listDoc.scrollToVisible(rect.insetBy(dx: 0, dy: z(-28))) }
        }
    }

    /// The drop shadow under a floating dropdown menu. The path is the menu's rounded rect, so Core
    /// Animation doesn't render the menu offscreen to find its shape each frame (#159).
    private func dropShadow(on menu: NSView) {
        guard let layer = menu.layer else { return }
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = z(16)
        layer.shadowOffset = CGSize(width: 0, height: z(-6))
        layer.shadowPath = CGPath(roundedRect: menu.bounds, cornerWidth: layer.cornerRadius,
                                  cornerHeight: layer.cornerRadius, transform: nil)
        layer.masksToBounds = false
    }

    /// One entry in the list's visible, search/scope/group/collapse-aware order — the single source
    /// of truth shared by rendering (`reconcileListDoc`) and keyboard navigation (`moveSelection`), so
    /// the two can never disagree about what's on screen or in what order. Non-navigable chrome (the
    /// loading spinner and the "no match"/truncation notes) is intentionally *not* modeled here; it
    /// stays in `reconcileListDoc`. `.section`/`.sectionGap` carry the aggregate-org layout but have no
    /// `item`, so navigation skips them.
    private enum ListRow {
        case section(repoKey: String, count: Int, collapsed: Bool)   // aggregate-org repo header
        case card(Item)                                              // single-repo flat card
        case tree(Item, depth: Int, hasChildren: Bool)              // grouped / org-section row
        case sectionGap                                              // trailing gap below a section

        /// The selectable item this row represents, or nil for headers/spacers.
        var item: Item? {
            switch self {
            case .section, .sectionGap: return nil
            case let .card(it), let .tree(it, _, _): return it
            }
        }
    }

    /// The active tab's items narrowed by the live search query (an empty query yields the full list),
    /// via the pure `GitHubItemSearch` rule. The one place the filter is defined, so `visibleListRows`
    /// and the "no match" note agree. The store keeps the prepared items and the last result (#159).
    private func filteredListItems() -> [Item] {
        store.listItems(matching: searchQuery)
    }

    /// The list rows in display order — THE ordering authority. Applies the same search filter, org
    /// sectioning (`selectedOrgRepoKeys` + collapse), grouping (`groupedTreeRows`) and collapse the
    /// panel draws, so `reconcileListDoc` (which renders these) and `moveSelection` (which walks the
    /// navigable ones) share one definition. Returns `[]` on the loading-empty branch (the spinner is
    /// drawn separately) and for a genuinely empty list.
    private func visibleListRows() -> [ListRow] {
        if store.isLoadingItems && store.listItems.isEmpty { return [] }
        let items = filteredListItems()
        var rows: [ListRow] = []
        if store.isOrgScope {
            // Aggregate org view: one collapsible section per repo (in panel order). Within a section
            // the active grouping still applies — "By parent"/"By blocked-by" nest that repo's items
            // into a tree (relationships are same-repo), "Flat list" lists them flat. Items keep their
            // unique `repo#number` id, so selection works across repos.
            let byRepo = Dictionary(grouping: items, by: \.repo)
            for repoKey in store.selectedOrgRepoKeys {
                guard let repoItems = byRepo[repoKey], !repoItems.isEmpty else { continue }
                let collapsed = store.collapsedItems.contains(repoKey)
                rows.append(.section(repoKey: repoKey, count: repoItems.count, collapsed: collapsed))
                if collapsed { continue }
                if store.groupBy == .none {
                    for it in repoItems { rows.append(.tree(it, depth: 0, hasChildren: false)) }
                } else {
                    let byId = Dictionary(repoItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    for r in groupedTreeRows(repoItems) {
                        guard let it = byId[r.id] else { continue }
                        rows.append(.tree(it, depth: r.depth, hasChildren: r.hasChildren))
                    }
                }
                rows.append(.sectionGap)
            }
        } else if store.groupBy == .none {
            for it in items { rows.append(.card(it)) }
        } else {
            // Grouped tree (single repo): nest by the active mode's relationship — sub-issue parent
            // ("By parent") or first blocker ("By blocked-by"), honoring collapse.
            let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for r in groupedTreeRows(items) {
                guard let it = byId[r.id] else { continue }
                rows.append(.tree(it, depth: r.depth, hasChildren: r.hasChildren))
            }
        }
        return rows
    }

    /// Reconcile the persistent `listDoc` against `visibleListRows()` in place: reuse each row view whose
    /// render signature is unchanged, (re)build only changed/new rows, drop rows that vanished, and
    /// reposition everything to the current order. Because `listDoc` is never swapped, the scroll is
    /// never zeroed — the caller's anchor keeps the user's place. Returns the open item's row rect so the
    /// caller can scroll it into view on a selection change.
    ///
    /// A pure geometry pass (the divider drag: content and width unchanged, hence an unchanged
    /// `listSignature`) skips the per-row loop entirely and only re-stretches `listDoc` to fill the
    /// viewport — the #91 drag win, now without even rebuilding the document. Renders `visibleListRows()`
    /// 1:1 — that helper owns the ordering, this owns the geometry and view reuse.
    @discardableResult
    private func reconcileListDoc(into scroll: NSScrollView, width w: CGFloat, t: Theme) -> NSRect? {
        if listDoc.superview == nil { scroll.documentView = listDoc }
        let viewportH = scroll.frame.height
        let sig = listSignature(width: w, t: t)
        if sig == lastListSig, store.selectedItemId == listSelection {
            // Nothing the list renders changed — only (maybe) the viewport height. Keep rows put.
            listDoc.frame.size = NSSize(width: w, height: max(lastListContentH, viewportH))
            return nil
        }

        // Chrome (spinner / notes) has no reuse value — rebuild it every pass; drop the prior set first.
        listChromeViews.forEach { $0.removeFromSuperview() }
        listChromeViews.removeAll(keepingCapacity: true)

        var ly: CGFloat = z(6)
        var selectedRect: NSRect?   // the open item's row, captured so we can scroll it into view
        var used = Set<String>()
        var built = 0, reused = 0
        let all = store.listItems
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        if store.isLoadingItems && all.isEmpty {
            // First load of this repo's items: a spinner where the cards will appear.
            let spinner = makeSpinner()
            spinner.frame.origin = NSPoint(x: (w - z(20)) / 2, y: z(16))
            listDoc.addSubview(spinner); listChromeViews.append(spinner)
            ly += z(52)
        } else {
            var hasItemRow = false
            for row in visibleListRows() {
                if case .sectionGap = row { ly += z(4); continue }
                let key = rowKey(row)
                let rowSig = rowSignature(for: row, width: w, t: t)
                let view: NSView
                if let entry = listRowViews[key], entry.sig == rowSig {
                    view = entry.view; reused += 1
                } else {
                    listRowViews[key]?.view.removeFromSuperview()   // drop the stale view this key had
                    view = buildRow(row, width: w, t: t)
                    listRowViews[key] = (view, rowSig, row)
                    listDoc.addSubview(view)
                    built += 1
                }
                view.frame.origin.y = ly
                if let it = row.item {
                    hasItemRow = true
                    if it.id == store.selectedItemId { selectedRect = view.frame }
                }
                switch row {
                case .section: ly += z(30)
                case .card:    ly += z(58)
                case .tree:    ly += z(29)
                case .sectionGap: break   // unreachable — handled above
                }
                used.insert(key)
            }
            // A live query that hid every row — distinct from a genuinely empty list, so say so.
            // (org items always belong to the org's repos, so "no navigable row" ⇔ filter matched none.)
            if !needle.isEmpty, !hasItemRow, !all.isEmpty {
                let note = label("No items match “\(needle)”.", sys(11.5), t.txt4, lines: 2)
                note.frame = NSRect(x: z(14), y: ly + z(4), width: w - z(28), height: z(30))
                listDoc.addSubview(note); listChromeViews.append(note); ly += z(38)
            }
        }
        // When the closed/merged history was bounded, say so rather than implying the list is complete.
        if store.listTruncated && !(store.isLoadingItems && all.isEmpty) {
            let note = label("Showing newest \(GitHubItemStates.historyCap) — older closed items not loaded.",
                             sys(10.5), t.txt4, lines: 2)
            note.frame = NSRect(x: z(14), y: ly + z(4), width: w - z(28), height: z(30))
            listDoc.addSubview(note); listChromeViews.append(note); ly += z(38)
        }

        // Remove any cached row whose key wasn't used this pass (collapsed, filtered out, or gone).
        for (key, entry) in listRowViews where !used.contains(key) {
            entry.view.removeFromSuperview(); listRowViews.removeValue(forKey: key)
        }

        lastListSig = sig
        listSelection = store.selectedItemId    // every row is now styled for this selection
        lastListContentH = ly
        listDoc.frame.size = NSSize(width: w, height: max(ly, viewportH))
        Log.ui.debug("list reconcile: built \(built, privacy: .public), reused \(reused, privacy: .public)")
        return selectedRect
    }

    /// Build the view for one list row via the existing per-kind builders. Called only for a new or
    /// changed row; unchanged rows reuse their cached view.
    private func buildRow(_ row: ListRow, width w: CGFloat, t: Theme) -> NSView {
        switch row {
        case let .section(repoKey, count, collapsed):
            return repoSectionHeader(repoKey, count: count, collapsed: collapsed,
                                     showOwner: store.selectedOrgId == Org.allOrgsID, width: w, t: t)
        case let .card(it):
            return itemCard(it, width: w, t: t)
        case let .tree(it, depth, hasChildren):
            return groupedRow(it, indent: CGFloat(depth) * z(18), hasChildren: hasChildren, width: w, t: t)
        case .sectionGap:
            return NSView()   // unreachable: gaps are spacing-only, handled before buildRow
        }
    }

    /// A stable cache key for a row across refreshes: the item's globally-unique `owner/name#number` for
    /// cards/tree rows, and `"section:owner/name"` for aggregate-org headers (which can't collide with an
    /// item id). `.sectionGap` is spacing only and never cached.
    private func rowKey(_ row: ListRow) -> String {
        switch row {
        case let .section(repoKey, _, _): return "section:" + repoKey
        case let .card(it), let .tree(it, _, _): return it.id
        case .sectionGap: return ""
        }
    }

    /// A per-row fingerprint of everything that row renders, so `reconcileListDoc` can reuse a row view
    /// untouched when its signature matches and rebuild only when it truly changed. Mirrors the fields
    /// `listSignature` folds, but per row and including the row's layout inputs (depth/collapse for tree
    /// rows, count/owner for section headers) and its selected styling.
    private func rowSignature(for row: ListRow, width w: CGFloat, t: Theme) -> Int {
        var h = Hasher()
        h.combine(w); h.combine(uiScale); h.combine(t.key)
        switch row {
        case let .section(repoKey, count, collapsed):
            h.combine(0)
            h.combine(repoKey); h.combine(count); h.combine(collapsed)
            h.combine(store.selectedOrgId == Org.allOrgsID)   // showOwner
        case let .card(it):
            h.combine(1); combine(it, into: &h)
        case let .tree(it, depth, hasChildren):
            h.combine(2)
            h.combine(depth); h.combine(hasChildren)
            h.combine(store.collapsedItems.contains(it.id))   // disclosure caret state
            combine(it, into: &h)
        case .sectionGap:
            h.combine(3)
        }
        return h.finalize()
    }

    /// Fold an item's render-relevant fields (matching `listSignature`) plus its selected styling into
    /// the row signature.
    private func combine(_ it: Item, into h: inout Hasher) {
        h.combine(it.id); h.combine(it.number); h.combine(it.state.rawValue)
        h.combine(it.title); h.combine(it.num); h.combine(it.glyph); h.combine(it.statusLabel)
        h.combine(it.metaLeft); h.combine(it.metaRight); h.combine(it.isAgent)
        h.combine(it.epic); h.combine(it.blocked ?? ""); h.combine(it.parent ?? "")
        for l in it.labels { h.combine(l) }
        h.combine(it.repo)
        h.combine(it.id == store.selectedItemId)
    }

    /// A cheap fingerprint of the whole list's rendered content, so `reconcileListDoc` can tell a pure
    /// geometry change (the divider drag, which keeps width and content fixed) from a real content
    /// change and skip the per-row loop when nothing changed. There is no revision counter in `Store`
    /// (`listItems` is derived from `prs`/`issues`) and `Item` isn't `Hashable`, so we fold the
    /// render-relevant fields explicitly. Over-inclusion only costs a spurious reconcile pass, which
    /// never happens mid-drag since none of these change then. Folding a few-hundred items is
    /// microseconds — and when the sig *does* change, only the rows that actually differ re-materialize
    /// (per `rowSignature`), not the ~1000 text fields + `fitW()` measurements a full rebuild once did (#91).
    private func listSignature(width w: CGFloat, t: Theme) -> Int {
        var h = Hasher()
        h.combine(w); h.combine(uiScale); h.combine(t.key)
        h.combine(store.tab.rawValue); h.combine(store.groupBy.storageKey)
        h.combine(store.isOrgScope)
        for k in store.selectedOrgRepoKeys { h.combine(k) }
        for id in store.collapsedItems.sorted() { h.combine(id) }
        // Not the selection: the fast path also checks `listSelection`, which `restyleListSelection`
        // keeps current when it restyles the two rows in place, so a selection doesn't void the signature.
        h.combine(store.listTruncated); h.combine(store.isLoadingItems)
        h.combine(searchQuery)
        for it in store.listItems {
            h.combine(it.id); h.combine(it.number); h.combine(it.state.rawValue)
            h.combine(it.title); h.combine(it.num); h.combine(it.glyph); h.combine(it.statusLabel)
            h.combine(it.metaLeft); h.combine(it.metaRight); h.combine(it.isAgent)
            h.combine(it.epic); h.combine(it.blocked ?? ""); h.combine(it.parent ?? "")
            for l in it.labels { h.combine(l) }
            h.combine(it.repo)
        }
        return h.finalize()
    }

    /// Re-lay only the list document in response to a search keystroke, leaving the (sibling) search
    /// field untouched so it keeps first-responder status and its insertion point. The query change
    /// alters `listSignature`, so `reconcileListDoc` re-lays the filtered rows in place (reusing the ones
    /// that survive the filter). Resets to the top afterward — a filtered list is a new list — and the
    /// open-item scroll-into-view is intentionally not run here.
    private func repopulateList() {
        guard let scroll = listScroll else { return }
        _ = reconcileListDoc(into: scroll, width: scroll.frame.width, t: store.theme)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// The live search field row above the list: a borderless `NSTextField` in a card with a ⌕ glyph,
    /// styled like the rail's "Search connections" field. Filters the list as the user types (via the
    /// `NSTextFieldDelegate` extension below) and clears on Esc. The query is panel-local — see
    /// `searchQuery`. Built once in `init`; this only places and restyles it, touching the field only
    /// where something changed, so an active edit keeps its focus and caret.
    private func layoutSearchRow(y: CGFloat, width w: CGFloat, t: Theme) {
        searchCard.frame = NSRect(x: z(12), y: y, width: w - z(24), height: z(32))
        searchCard.layer?.cornerRadius = z(8)
        searchCard.layer?.borderWidth = 1
        searchCard.style(bg: t.card, border: t.cardbr)
        searchGlyph.font = sys(13)
        searchGlyph.textColor = t.txt4
        searchGlyph.frame = NSRect(x: z(10), y: z(7), width: z(16), height: z(18))
        let font = sys(12.5)
        if searchField.font != font { searchField.font = font }
        let placeholder = store.tab == .prs ? "Search pull requests…" : "Search issues…"
        if searchField.placeholderString != placeholder { searchField.placeholderString = placeholder }
        if searchField.textColor != t.txt { searchField.textColor = t.txt }
        let appearance: NSAppearance.Name = t.key == "light" ? .aqua : .darkAqua
        if searchField.appearance?.name != appearance { searchField.appearance = NSAppearance(named: appearance) }
        let fieldFrame = NSRect(x: z(30), y: z(7), width: w - z(24) - z(40), height: z(18))
        if searchField.frame != fieldFrame { searchField.frame = fieldFrame }
        if searchCard.superview == nil { addSubview(searchCard) }
    }

    /// The lifecycle states the status filter offers for the active tab — issues have no `merged`.
    private var statusOptions: [GitHubItemState] {
        store.tab == .prs ? [.open, .closed, .merged] : [.open, .closed]
    }

    /// A compact label for the status button: the first selected state plus a `+N` for the rest,
    /// in the menu's canonical order (e.g. "Open +1").
    private func statusSummary() -> String {
        let selected = store.tab == .prs ? store.prStates : store.issueStates
        let ordered = statusOptions.filter(selected.contains)
        guard let first = ordered.first else { return "None" }
        return ordered.count > 1 ? "\(Self.stateName(first)) +\(ordered.count - 1)" : Self.stateName(first)
    }

    private static func stateName(_ state: GitHubItemState) -> String {
        switch state {
        case .open: "Open"
        case .closed: "Closed"
        case .merged: "Merged"
        }
    }

    /// Flip one state in the active tab's selection, then re-fetch in the new scope. Never empties
    /// the set — unchecking the last remaining state is a no-op, so the list can't go blank.
    private func toggleStatus(_ state: GitHubItemState) {
        let isPR = store.tab == .prs
        var set = isPR ? store.prStates : store.issueStates
        if set.contains(state) {
            guard set.count > 1 else { return }
            set.remove(state)
        } else {
            set.insert(state)
        }
        if isPR { store.prStates = set } else { store.issueStates = set }
        onChangeFilter?()
    }

    /// A bordered dropdown button shared by the View and Status controls: an icon, a label, and a
    /// caret. `onClick` opens its menu.
    private func dropdownButton(x: CGFloat, y: CGFloat, width: CGFloat, t: Theme,
                                icon: String, text: String, onClick: @escaping () -> Void) -> ClickRow {
        let dd = ClickRow(bg: t.card, radius: z(8))
        dd.frame = NSRect(x: x, y: y, width: width, height: z(32))
        dd.layer?.borderWidth = 1; dd.layer?.borderColor = t.cardbr.cgColor
        let car = label("▾", sys(10), t.txt4, align: .right); car.frame = NSRect(x: width - z(22), y: z(8), width: z(14), height: z(16)); dd.addSubview(car)
        if text.isEmpty {
            // Icon-only (the compact "View" control): icon + caret, no label, so it fits a narrow width.
            let ic = label(icon, sys(12), t.txt3, align: .center); ic.frame = NSRect(x: z(8), y: z(8), width: z(18), height: z(16)); dd.addSubview(ic)
        } else {
            let ic = label(icon, sys(12), t.txt3); ic.frame = NSRect(x: z(10), y: z(8), width: z(16), height: z(16)); dd.addSubview(ic)
            let l = label(text, sys(12, .semibold), t.txt)   // lines: 1 → already truncates with a tail
            l.frame = NSRect(x: z(30), y: z(8), width: width - z(30) - z(22), height: z(16)); dd.addSubview(l)
        }
        dd.onClick = onClick
        return dd
    }

    /// The inline sort control: three field cells (date / number / title) and an asc/desc chevron in
    /// one bordered box mirroring `dropdownButton`'s chrome. The active field is tinted with the
    /// accent. Unlike View/Status it opens no menu — tapping a field sets `sortField`, tapping the
    /// chevron toggles `sortAscending`, both directly (so it needs no entry in `menuDismissRects`).
    private func sortControl(x: CGFloat, y: CGFloat, width: CGFloat, t: Theme) -> ClickRow {
        let box = ClickRow(bg: t.card, radius: z(8))   // container chrome only; its own onClick stays nil
        box.frame = NSRect(x: x, y: y, width: width, height: z(32))
        box.layer?.borderWidth = 1; box.layer?.borderColor = t.cardbr.cgColor

        let fields: [(ItemSortField, String)] = [(.date, "◷"), (.number, "#"), (.title, "Az")]
        let chevW: CGFloat = z(22)
        let cellW = (width - chevW) / CGFloat(fields.count)
        for (i, f) in fields.enumerated() {
            let on = store.sortField == f.0
            let cell = ClickRow(bg: on ? t.accentbg : nil, radius: z(6))
            cell.hoverColor = t.hover
            cell.frame = NSRect(x: cellW * CGFloat(i) + z(2), y: z(4), width: cellW - z(3), height: z(24))
            let gl = label(f.1, sys(12, on ? .semibold : .regular), on ? t.accent : t.txt3, align: .center)
            gl.frame = NSRect(x: 0, y: z(4), width: cellW - z(3), height: z(16)); cell.addSubview(gl)
            cell.onClick = { [weak self] in self?.store.sortField = f.0 }
            box.addSubview(cell)
        }
        let chev = ClickRow(bg: nil, radius: z(6))
        chev.hoverColor = t.hover
        chev.frame = NSRect(x: width - chevW + 1, y: z(4), width: chevW - z(3), height: z(24))
        let cl = label(store.sortAscending ? "▲" : "▼", sys(9), t.txt3, align: .center)
        cl.frame = NSRect(x: 0, y: z(6), width: chevW - z(3), height: z(12)); chev.addSubview(cl)
        chev.onClick = { [weak self] in self?.store.sortAscending.toggle() }
        box.addSubview(chev)
        return box
    }
}

extension RepoPanelView: NSTextFieldDelegate {
    /// Live-filter the list as the user types. Updates only the panel-local query and the list
    /// document — never `store.notify()` — so the field keeps focus while the rows below it change.
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === searchField else { return }
        searchQuery = field.stringValue
        repopulateList()
    }

    /// Esc clears an active filter (and the field) instead of AppKit's default "revert" behavior.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === searchField, selector == #selector(NSResponder.cancelOperation(_:)),
              !searchField.stringValue.isEmpty else { return false }
        searchField.stringValue = ""
        searchQuery = ""
        repopulateList()
        return true
    }
}
