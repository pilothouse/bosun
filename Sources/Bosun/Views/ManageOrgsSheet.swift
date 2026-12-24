import AppKit
import Domain

/// Modal overlay to manage which organizations appear in the right panel: follow/unfollow with
/// the checkbox, and reorder the followed ones by dragging the ☰ handle. Follows the
/// `NewConnectionSheet` pattern (full-bounds dim backdrop, centered themed card, backdrop/Esc
/// dismiss). The source of truth is `store.followedOrgs` (persisted); every edit writes it and the
/// panel behind the sheet repaints. The ordering rule itself is `Domain.OrgFollowing.reorder`.
final class ManageOrgsSheet: FlippedView {
    private let store: Store
    var onClose: (() -> Void)?
    /// Open the GitHub page where the user grants/revokes this OAuth App's org access (#81).
    var onChangeAccess: (() -> Void)?
    /// Re-fetch the accessible org set with the current token and re-project the panel — no restart.
    var onSyncOrgs: (() -> Void)?
    /// Re-run the device flow to obtain a token that sees freshly-granted access (the escape hatch
    /// for when a plain Sync can't surface a newly-authorized org).
    var onReconnect: (() -> Void)?

    private let rowH: CGFloat = z(34)

    // Live-drag session state. `listDoc` is the scroll document holding the rows; `followedRows`
    // maps an org id to its row view so the drag can reposition siblings without a full rebuild.
    private weak var listDoc: FlippedView?
    private var followedRows: [String: NSView] = [:]
    private var dragOrder: [String] = []
    private var draggingId: String?
    private var dragGrabDY: CGFloat = 0
    private var listTopInDoc: CGFloat = 0
    private var didFocus = false
    /// Whether the "Repos:" repo-ordering dropdown is open. Local to the sheet (a modal), so the
    /// panel's window-level dismissal machinery isn't involved — a click elsewhere on the card closes it.
    private var orderMenuOpen = false
    /// Whether the "Orgs:" org-ordering dropdown is open. The twin of `orderMenuOpen`; only one of the
    /// two opens at a time (opening one closes the other).
    private var orgMenuOpen = false
    /// True while a "Sync organizations" is showing its 2-second loading state — gates re-clicks and
    /// swaps the link for a spinner. Survives the sheet's per-`notify()` rebuilds (it's stored state).
    private var isSyncing = false

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    // Clicks on the dim backdrop dismiss; Esc dismisses. The card (a ClickRow) swallows clicks.
    override func mouseDown(with event: NSEvent) { onClose?() }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    // Take key focus (there's no text field to hold it, unlike NewConnectionSheet) so Esc reaches
    // `cancelOperation`. BosunView restores terminal focus when the sheet closes.
    override var acceptsFirstResponder: Bool { true }

    // MARK: Followed-set helpers

    /// The followed ids, materializing the "show all" default so an edit has a concrete list to
    /// mutate (an uncustomized `nil` means every org is followed).
    private func currentFollowed() -> [String] {
        store.followedOrgs ?? store.orgs.map(\.id)
    }

    private func setFollowed(_ ids: [String]) { store.followedOrgs = ids }

    private func toggle(_ id: String) {
        var ids = currentFollowed()
        if let idx = ids.firstIndex(of: id) { ids.remove(at: idx) } else { ids.append(id) }
        setFollowed(ids)
    }

    // MARK: Layout

    /// Everything the card draws from the store. The sheet is relaid out on every store change while
    /// it's open (`BosunView.onChange`), and rebuilds only when one of these changed or its own state
    /// did (#159).
    private struct Inputs: Equatable {
        let themeKey: String
        let scale: CGFloat
        let size: NSSize
        let orgs: [Org]
        let visibleOrgs: [Org]
        let followedOrgs: [String]?
        let orgOrdering: OrgOrderingMode
        let orgOrderAscending: Bool
        let repoOrdering: RepoOrderingMode
    }
    private var gate = RebuildGate<Inputs>()

    /// For a change to the sheet's own state, which `Inputs` doesn't carry.
    private func setNeedsRebuild() {
        gate.invalidate()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // Never tear the rows down mid-drag — the gesture repositions the live views directly.
        if draggingId != nil { return }
        let inputs = Inputs(themeKey: store.themeKey, scale: uiScale, size: bounds.size, orgs: store.orgs,
                            visibleOrgs: store.visibleOrgs, followedOrgs: store.followedOrgs,
                            orgOrdering: store.orgOrdering, orgOrderAscending: store.orgOrderAscending,
                            repoOrdering: store.repoOrdering)
        guard gate.shouldRebuild(for: inputs) else { return }
        subviews.forEach { $0.removeFromSuperview() }
        let t = store.theme
        layer?.backgroundColor = NSColor.blackA(0.45).cgColor

        let orgs = store.orgs
        // The followed list mirrors the sidebar exactly — same `visibleOrgs` projection — so the chosen
        // org order (manual/name/activity + direction) shows here too (#90). Unfollowed orgs aren't in
        // the panel, so they stay in their natural available order below the divider.
        let followed = store.visibleOrgs
        let followedSet = Set(followed.map(\.id))
        let unfollowed = orgs.filter { !followedSet.contains($0.id) }

        let cardW: CGFloat = z(380)
        // The header holds the title, subtitle, and two order rows (org list order + repo-in-org
        // order). The footer holds two rows: the org-access actions (Sync / Change access / Reconnect)
        // and the Reset / Done bar.
        let headerH: CGFloat = z(140), footerH: CGFloat = z(96)
        // Each org gets a row; the "not shown" caption gets a half-row when both sections exist.
        let captionH: CGFloat = (!followed.isEmpty && !unfollowed.isEmpty) ? z(24) : 0
        let contentH = CGFloat(orgs.count) * rowH + captionH + z(12)
        let listH = min(max(contentH, rowH), z(360))
        let cardH = headerH + listH + footerH

        let card = ClickRow(bg: t.panel, radius: z(12))
        card.layer?.borderWidth = 1
        card.layer?.borderColor = t.line2.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.5
        card.layer?.shadowRadius = z(24)
        card.layer?.shadowOffset = CGSize(width: 0, height: z(-8))
        card.layer?.masksToBounds = false
        card.frame = NSRect(x: (bounds.width - cardW) / 2,
                            y: max(z(56), (bounds.height - cardH) / 2),
                            width: cardW, height: cardH)
        // The shadow's shape is the card's rounded rect: without a path Core Animation renders the
        // card offscreen every frame to find it (#159).
        card.layer?.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: z(12), cornerHeight: z(12),
                                        transform: nil)
        addSubview(card)
        buildCard(card, t: t, w: cardW, h: cardH, headerH: headerH, listH: listH,
                  followed: followed, unfollowed: unfollowed)

        if !didFocus, let window { didFocus = true; window.makeFirstResponder(self) }
    }

    private func buildCard(_ card: ClickRow, t: Theme, w: CGFloat, h: CGFloat,
                           headerH: CGFloat, listH: CGFloat,
                           followed: [Org], unfollowed: [Org]) {
        let pad: CGFloat = z(20)
        let innerW = w - pad * 2

        let title = label("Manage organizations", sys(15, .semibold), t.txt)
        title.frame = NSRect(x: pad, y: z(18), width: innerW, height: z(22)); card.addSubview(title)
        let sub = label("Choose which orgs appear in the panel. Drag ☰ to reorder.",
                        sys(11, .regular), t.txt4, lines: 1)
        sub.frame = NSRect(x: pad, y: z(41), width: innerW, height: z(14)); card.addSubview(sub)

        // Two stacked order controls, each the same shape as the panel's View-options button: the
        // org-list order (with an asc/desc chevron) on top, the repo-in-org order below.
        let ddX = pad + z(50), ddW: CGFloat = z(150)
        let chevX = ddX + ddW + z(6)
        let orgY: CGFloat = z(65), repoY: CGFloat = z(101)

        // Org-order row.
        let orgCap = label("Orgs:", sys(11.5), t.txt3)
        orgCap.frame = NSRect(x: pad, y: orgY + z(5), width: z(44), height: z(16)); card.addSubview(orgCap)
        card.addSubview(dropdownButton(x: ddX, y: orgY, w: ddW, text: Self.orgOrderLabel(store.orgOrdering), t: t) {
            [weak self] in self?.orgMenuOpen.toggle(); self?.orderMenuOpen = false; self?.setNeedsRebuild()
        })
        // The direction chevron is meaningless for the manual drag order, so show it only for the
        // name/activity modes.
        if store.orgOrdering != .manual { card.addSubview(directionChevron(x: chevX, y: orgY, t: t)) }

        // Repo-order row.
        let repoCap = label("Repos:", sys(11.5), t.txt3)
        repoCap.frame = NSRect(x: pad, y: repoY + z(5), width: z(44), height: z(16)); card.addSubview(repoCap)
        card.addSubview(dropdownButton(x: ddX, y: repoY, w: ddW, text: Self.orderLabel(store.repoOrdering), t: t) {
            [weak self] in self?.orderMenuOpen.toggle(); self?.orgMenuOpen = false; self?.setNeedsRebuild()
        })

        // A click anywhere else on the card dismisses an open order menu (menu rows/buttons intercept
        // their own clicks; the card otherwise just swallows clicks so they don't reach the backdrop).
        card.onClick = { [weak self] in
            guard let self, self.orgMenuOpen || self.orderMenuOpen else { return }
            self.orgMenuOpen = false; self.orderMenuOpen = false; self.setNeedsRebuild()
        }

        if store.orgs.isEmpty {
            let empty = label("No organizations on this account.", sys(12), t.txt3, align: .center)
            empty.frame = NSRect(x: pad, y: headerH + listH / 2 - z(8), width: innerW, height: z(16))
            card.addSubview(empty)
        } else {
            buildList(in: card, t: t, x: 0, y: headerH, w: w, h: listH,
                      followed: followed, unfollowed: unfollowed)
        }

        // Footer row 1 — org-access actions: re-sync the set with the current token, or jump to GitHub
        // to change which orgs the app may see. These don't touch the followed set; they refresh which
        // orgs *exist* to follow (#81). Each link is sized to its text so the hover highlight hugs it.
        let actionsY = h - z(78), actionsH: CGFloat = z(26)
        if isSyncing {
            // While syncing, the link is replaced by a non-clickable spinner so it can't be spammed.
            let cy = actionsY + (actionsH - z(14)) / 2
            let spin = makeSpinner(size: z(14))
            spin.frame = NSRect(x: pad + z(7), y: cy, width: z(14), height: z(14)); card.addSubview(spin)
            let lbl = label("Syncing…", sys(11.5, .semibold), t.txt4)
            lbl.frame = NSRect(x: pad + z(27), y: cy, width: fitW("Syncing…", sys(11.5, .semibold)), height: z(14))
            card.addSubview(lbl)
        } else {
            let sync = linkRow("↻ Sync organizations", t: t, color: t.accent, y: actionsY, height: actionsH) { [weak self] in
                self?.startSync()
            }
            sync.frame.origin.x = pad
            card.addSubview(sync)
        }
        let access = linkRow("Change access on GitHub ↗", t: t, color: t.accent, y: actionsY, height: actionsH) { [weak self] in
            self?.onChangeAccess?()
        }
        access.frame.origin.x = pad + innerW - access.frame.width   // right-anchored, hugging its text
        card.addSubview(access)

        // Footer row 2 — Reset (back to show-all) on the left, Done on the right, with the low-emphasis
        // Reconnect escape hatch centered between them (for when a plain Sync can't surface new access).
        let btnW: CGFloat = z(84), btnH: CGFloat = z(30), btnY = h - z(44)
        let reset = textButton("Reset", t: t, accent: false,
                               frame: NSRect(x: pad, y: btnY, width: btnW, height: btnH)) { [weak self] in
            self?.store.followedOrgs = nil
        }
        let done = textButton("Done", t: t, accent: true,
                              frame: NSRect(x: pad + innerW - btnW, y: btnY, width: btnW, height: btnH)) { [weak self] in
            self?.onClose?()
        }
        let reconnect = linkRow("Reconnect GitHub", t: t, color: t.txt4, y: btnY + z(2), height: actionsH) { [weak self] in
            self?.onReconnect?()
        }
        reconnect.frame.origin.x = pad + (innerW - reconnect.frame.width) / 2
        card.addSubview(reset); card.addSubview(done); card.addSubview(reconnect)

        // Order menu overlays — added last so they float above the list. Only one opens at a time.
        if orgMenuOpen {
            let modes = OrgOrderingMode.allCases
            let opts = modes.map { (label: Self.orgOrderLabel($0), on: store.orgOrdering == $0) }
            card.addSubview(dropdownMenu(x: ddX, y: orgY + z(34), w: ddW, t: t, options: opts) { [weak self] i in
                self?.store.orgOrdering = modes[i]; self?.orgMenuOpen = false
            })
        }
        if orderMenuOpen {
            let modes = RepoOrderingMode.allCases
            let opts = modes.map { (label: Self.orderLabel($0), on: store.repoOrdering == $0) }
            card.addSubview(dropdownMenu(x: ddX, y: repoY + z(34), w: ddW, t: t, options: opts) { [weak self] i in
                self?.store.repoOrdering = modes[i]; self?.orderMenuOpen = false
            })
        }
    }

    // MARK: Order-control builders

    /// A closed dropdown button (label + ▾) matching the panel's View-options control.
    private func dropdownButton(x: CGFloat, y: CGFloat, w: CGFloat, text: String, t: Theme,
                                onClick: @escaping () -> Void) -> ClickRow {
        let dd = ClickRow(bg: t.card, radius: z(8))
        dd.hoverColor = t.hover
        dd.frame = NSRect(x: x, y: y, width: w, height: z(30))
        dd.layer?.borderWidth = 1; dd.layer?.borderColor = t.cardbr.cgColor
        let ddl = label(text, sys(12, .semibold), t.txt)
        ddl.frame = NSRect(x: z(12), y: z(7), width: w - z(12) - z(22), height: z(16)); dd.addSubview(ddl)
        let ddc = label("▾", sys(10), t.txt4, align: .right)
        ddc.frame = NSRect(x: w - z(22), y: z(7), width: z(14), height: z(16)); dd.addSubview(ddc)
        dd.onClick = onClick
        return dd
    }

    /// The open dropdown menu overlay: a ✓ on the active option, one row per case. `onSelect` is
    /// passed the chosen index; the menu then triggers a rebuild. Mirrors the panel's View dropdown.
    private func dropdownMenu(x: CGFloat, y: CGFloat, w: CGFloat, t: Theme,
                              options: [(label: String, on: Bool)],
                              onSelect: @escaping (Int) -> Void) -> BoxView {
        let menu = BoxView(bg: t.panel, radius: z(10), border: t.line2)
        menu.frame = NSRect(x: x, y: y, width: w, height: CGFloat(options.count) * z(36) + z(10))
        menu.layer?.shadowColor = NSColor.black.cgColor
        menu.layer?.shadowOpacity = 0.45
        menu.layer?.shadowRadius = z(16)
        menu.layer?.shadowOffset = CGSize(width: 0, height: z(-6))
        menu.layer?.shadowPath = CGPath(roundedRect: menu.bounds, cornerWidth: z(10), cornerHeight: z(10),
                                        transform: nil)   // no offscreen pass to find the shape (#159)
        menu.layer?.masksToBounds = false
        var my: CGFloat = z(5)
        for (i, opt) in options.enumerated() {
            let row = ClickRow(bg: opt.on ? t.accentbg : nil, radius: z(7))
            row.hoverColor = t.hover
            row.frame = NSRect(x: z(5), y: my, width: w - z(10), height: z(34))
            let chk = label(opt.on ? "✓" : "", sys(11), t.accent)
            chk.frame = NSRect(x: z(10), y: z(9), width: z(14), height: z(16)); row.addSubview(chk)
            let ml = label(opt.label, sys(12.5), t.txt)
            ml.frame = NSRect(x: z(30), y: z(9), width: w - z(40), height: z(16)); row.addSubview(ml)
            row.onClick = { [weak self] in onSelect(i); self?.setNeedsRebuild() }
            menu.addSubview(row); my += z(36)
        }
        return menu
    }

    /// A small asc/desc chevron button (▲/▼) toggling the org-order direction. Mirrors the issue/PR
    /// sort chevron in `RepoPanelView.sortControl`.
    private func directionChevron(x: CGFloat, y: CGFloat, t: Theme) -> ClickRow {
        let chev = ClickRow(bg: t.card, radius: z(8))
        chev.hoverColor = t.hover
        chev.frame = NSRect(x: x, y: y, width: z(30), height: z(30))
        chev.layer?.borderWidth = 1; chev.layer?.borderColor = t.cardbr.cgColor
        let cl = label(store.orgOrderAscending ? "▲" : "▼", sys(9), t.txt3, align: .center)
        cl.frame = NSRect(x: 0, y: z(10), width: z(30), height: z(12)); chev.addSubview(cl)
        chev.onClick = { [weak self] in self?.store.orgOrderAscending.toggle(); self?.setNeedsRebuild() }
        return chev
    }

    /// The dropdown/menu label for an ordering mode. The Domain enum's raw values are storage keys,
    /// so the UI text lives here.
    private static func orderLabel(_ mode: RepoOrderingMode) -> String {
        switch mode {
        case .byName: "Name"
        case .byOpenCount: "Activity"
        }
    }

    /// The dropdown/menu label for an org-ordering mode. The Domain enum's raw values are storage
    /// keys, so the UI text lives here.
    private static func orgOrderLabel(_ mode: OrgOrderingMode) -> String {
        switch mode {
        case .manual: "Manual"
        case .byName: "Name"
        case .byActivity: "Activity"
        }
    }

    private func buildList(in card: ClickRow, t: Theme, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                           followed: [Org], unfollowed: [Org]) {
        let scroll = NSScrollView(frame: NSRect(x: x, y: y, width: w, height: h))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: z(10)))
        listDoc = doc

        followedRows = [:]
        dragOrder = followed.map(\.id)
        // Drag defines the *manual* order, so it's only active in manual mode; in name/activity mode
        // the order is computed and a drag would have nowhere to "stick".
        let canReorder = followed.count >= 2 && store.orgOrdering == .manual

        var dy: CGFloat = z(6)
        listTopInDoc = dy
        for org in followed {
            let row = orgRow(org, t: t, w: w, followed: true, draggable: canReorder)
            row.frame.origin = NSPoint(x: 0, y: dy); doc.addSubview(row)
            followedRows[org.id] = row
            dy += rowH
        }

        if !followed.isEmpty && !unfollowed.isEmpty {
            let cap = label("NOT SHOWN", mono(9.5, .semibold), t.txt4)
            cap.frame = NSRect(x: z(20), y: dy + z(6), width: z(160), height: z(12)); doc.addSubview(cap)
            dy += z(24)
        }

        for org in unfollowed {
            let row = orgRow(org, t: t, w: w, followed: false, draggable: false)
            row.frame.origin = NSPoint(x: 0, y: dy); doc.addSubview(row)
            dy += rowH
        }

        doc.frame.size = NSSize(width: w, height: max(dy + z(6), h))
        scroll.documentView = doc
        card.addSubview(scroll)
    }

    /// One org row: drag handle (followed + reorderable only), follow checkbox, color square, name.
    private func orgRow(_ org: Org, t: Theme, w: CGFloat, followed: Bool, draggable: Bool) -> ClickRow {
        let row = ClickRow(bg: nil, radius: z(7))
        row.hoverColor = t.hover
        row.frame = NSRect(x: z(8), y: 0, width: w - z(16), height: rowH - z(4))
        row.onClick = { [weak self] in self?.toggle(org.id) }

        if draggable {
            let handle = DragGrip(frame: NSRect(x: z(6), y: 0, width: z(24), height: rowH - z(4)))
            let hl = label("☰", sys(13), t.txt4, align: .center)
            hl.frame = NSRect(x: 0, y: (rowH - z(4) - z(16)) / 2, width: z(24), height: z(16)); handle.addSubview(hl)
            handle.onDown = { [weak self] e in self?.beginDrag(org.id, event: e) }
            handle.onDrag = { [weak self] e in self?.updateDrag(event: e) }
            handle.onUp = { [weak self] _ in self?.endDrag() }
            row.addSubview(handle)
        }

        let check = label(followed ? "☑" : "☐", sys(13), followed ? t.accent : t.txt4)
        check.frame = NSRect(x: z(34), y: (rowH - z(4) - z(16)) / 2, width: z(16), height: z(16)); row.addSubview(check)

        let sq = BoxView(bg: org.color, radius: z(5))
        sq.frame = NSRect(x: z(58), y: (rowH - z(4) - z(18)) / 2, width: z(18), height: z(18))
        let initials = label(String(org.name.prefix(2)).uppercased(), sys(8, .bold), .white, align: .center)
        initials.frame = sq.bounds.insetBy(dx: 0, dy: z(4)); sq.addSubview(initials)
        row.addSubview(sq)

        let nm = label(org.name, sys(12.5, followed ? .semibold : .regular), followed ? t.txt : t.txt3)
        nm.frame = NSRect(x: z(84), y: (rowH - z(4) - z(16)) / 2, width: w - z(16) - z(84) - z(12), height: z(16))
        row.addSubview(nm)
        return row
    }

    /// A borderless, hoverable text link — the footer's org-access actions. Same shape as the sidebar's
    /// "manage" link (`RepoPanelView`): a `ClickRow` wrapping a single label, no background or border.
    /// Sized to hug its text (via `fitW`) so the hover highlight doesn't extend past the label; the
    /// caller positions it by setting `frame.origin.x`.
    private func linkRow(_ title: String, t: Theme, color: NSColor, y: CGFloat, height: CGFloat,
                         action: @escaping () -> Void) -> ClickRow {
        let font = sys(11.5, .semibold)
        let tw = fitW(title, font), padX = z(7)
        let r = ClickRow(bg: nil, radius: z(5))
        r.hoverColor = t.hover
        r.frame = NSRect(x: 0, y: y, width: tw + padX * 2, height: height)
        r.onClick = action
        let l = label(title, font, color)
        l.frame = NSRect(x: padX, y: (height - z(14)) / 2, width: tw, height: z(14))
        r.addSubview(l)
        return r
    }

    /// Run a re-sync and show a 2-second loading state in its place, so the action can't be spammed and
    /// the user gets clear feedback even when the fetch returns instantly. Re-clicks are ignored while
    /// the spinner is up. Matches the transient-state idiom used elsewhere (`DetailView`/`DeviceFlowSheet`).
    private func startSync() {
        guard !isSyncing else { return }
        isSyncing = true
        setNeedsRebuild()
        onSyncOrgs?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.isSyncing = false
            self?.setNeedsRebuild()
        }
    }

    private func textButton(_ title: String, t: Theme, accent: Bool, frame: NSRect, action: @escaping () -> Void) -> ClickRow {
        let r = ClickRow(bg: accent ? t.accent : t.card, radius: z(7))
        r.hoverColor = accent ? nil : t.hover
        if !accent { r.layer?.borderWidth = 1; r.layer?.borderColor = t.line2.cgColor }
        r.frame = frame
        r.onClick = action
        let l = label(title, sys(12, .semibold), accent ? t.onacc : t.txt2, align: .center)
        l.frame = NSRect(x: 0, y: (frame.height - z(16)) / 2, width: frame.width, height: z(16))
        r.addSubview(l)
        return r
    }

    // MARK: Drag-to-reorder (followed section)

    private func beginDrag(_ id: String, event: NSEvent) {
        guard let doc = listDoc, let row = followedRows[id], dragOrder.contains(id) else { return }
        draggingId = id
        let p = doc.convert(event.locationInWindow, from: nil)
        dragGrabDY = p.y - row.frame.origin.y
        doc.addSubview(row)                 // raise above siblings
        row.layer?.shadowColor = NSColor.black.cgColor
        row.layer?.shadowOpacity = 0.35
        row.layer?.shadowRadius = z(8)
        row.layer?.shadowOffset = CGSize(width: 0, height: z(2))
        row.layer?.shadowPath = CGPath(roundedRect: row.bounds, cornerWidth: z(7), cornerHeight: z(7),
                                       transform: nil)   // the row's own corner radius (`orgRow`)
        row.layer?.masksToBounds = false
        (row as? ClickRow)?.setBase(store.theme.card)
    }

    private func updateDrag(event: NSEvent) {
        guard let id = draggingId, let doc = listDoc, let row = followedRows[id],
              let from = dragOrder.firstIndex(of: id) else { return }
        let n = dragOrder.count
        let p = doc.convert(event.locationInWindow, from: nil)
        let minY = listTopInDoc, maxY = listTopInDoc + CGFloat(n - 1) * rowH
        let newTop = max(minY, min(maxY, p.y - dragGrabDY))
        row.frame.origin.y = newTop

        var target = Int(((newTop + rowH / 2) - listTopInDoc) / rowH)
        target = max(0, min(n - 1, target))
        if target != from { dragOrder = OrgFollowing.reorder(dragOrder, from: from, to: target) }

        // Reflow the non-dragged rows into their slots so the gap follows the cursor.
        for (i, oid) in dragOrder.enumerated() where oid != id {
            followedRows[oid]?.frame.origin.y = listTopInDoc + CGFloat(i) * rowH
        }
    }

    private func endDrag() {
        guard draggingId != nil else { return }
        draggingId = nil
        setFollowed(dragOrder)   // persists the new order
        setNeedsRebuild()        // settle the rows, even when the order didn't change
    }
}
