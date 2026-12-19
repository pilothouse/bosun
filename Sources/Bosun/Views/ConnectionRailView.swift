import AppKit
import Domain

final class ConnectionRailView: FlippedView {
    let store: Store
    var onAdd: (() -> Void)?
    var onEdit: ((String) -> Void)?
    /// Copy a connection with all its fields into a new one, named "<original> (copy)" (#101).
    var onDuplicate: ((String) -> Void)?
    var onDelete: ((String) -> Void)?
    var onToggleFavorite: ((String) -> Void)?
    var onConnect: ((String) -> Void)?
    /// A drag reordered a section: (the section's ids in their pre-move display order, the moved
    /// row's old index, its new index). The App layer applies `ConnectionOrdering` and persists.
    var onReorder: (([UUID], Int, Int) -> Void)?
    /// The footer "New folder" affordance was tapped. The App layer creates a folder and calls
    /// `beginRenamingFolder` so the user names it inline (Finder-style).
    var onCreateFolder: (() -> Void)?
    /// A folder header was renamed inline: (folder id, the new trimmed name). Empty input is ignored
    /// by the caller — the previous name stays.
    var onRenameFolder: ((String, String) -> Void)?
    /// A folder's Delete affordance was chosen: (folder id). The App layer shows the cascade-delete
    /// confirm dialog and, on confirm, removes the folder and its connections.
    var onDeleteFolder: ((String) -> Void)?
    /// A connection moved folders, by drag onto another section's band or the row's "Move to folder…"
    /// menu: (connection id, target folder id or nil for Ungrouped). The App layer persists it.
    var onMoveConnection: ((String, String?) -> Void)?
    /// A connection's color was picked from the row's "Color" menu: (connection id, the color or nil
    /// for None). The App layer persists it (#102).
    var onSetColor: ((String, ConnectionColor?) -> Void)?

    // Double-click is tracked here, not via the row's clickCount: selecting a connection used to
    // rebuild the rail and replace the row between the two clicks, so AppKit's native double-click
    // detection fired only intermittently ("sometimes doesn't open"). The rail-level timing stays
    // correct however the rows are rebuilt.
    private var lastClickId: String?
    private var lastClickAt: TimeInterval = 0
    // Folder-header click timing (single click toggles collapse, a quick second renames), tracked
    // here for the same reason as `lastClickId`. The id currently in inline-rename, and its live
    // editor, mirror `TerminalContainerView`'s tab-rename state.
    private var lastFolderClickId: String?
    private var lastFolderClickAt: TimeInterval = 0
    private var editingFolderId: String?
    private weak var folderEditField: NSTextField?

    /// Live "Search connections" filter. The query is rail-local transient state (like the detail
    /// composer's draft), deliberately *not* in `Store`: it must not persist and must not route
    /// through `store.notify()` — a notify per keystroke would tear the whole rail down and drop the
    /// field's focus mid-type. Typing instead rebuilds only the list document below the (sibling)
    /// field via `repopulateList()`, so the field keeps its focus and insertion point.
    private var searchQuery = ""
    private weak var searchField: NSTextField?
    private weak var listScroll: NSScrollView?

    // Live drag-to-reorder state, mirroring `ManageOrgsSheet` but scoped to one section. Captured
    // by `makeListDocument` so a grip drag can reposition that section's live rows without a full
    // rebuild; `draggingId != nil` also blocks the rebuild so the gesture isn't torn down mid-drag.
    // Drag state is keyed by a per-row *token* ("<section>/<connId>"), not the connection id: a
    // favorited connection appears in both Favorites and its folder, so the same id renders twice —
    // the token disambiguates which rendered row the grip is dragging.
    private weak var listDoc: FlippedView?
    private var rowsById: [String: ClickRow] = [:]          // token → row
    private var sectionTokensById: [String: [String]] = [:] // token → its section's tokens, in display order
    private var sectionConnIdsById: [String: [String]] = [:]// token → its section's connection ids, in display order
    private var sectionTopById: [String: CGFloat] = [:]     // token → its section's first-row top-Y in doc
    private var rowConnId: [String: String] = [:]           // token → the connection id it shows
    private var rowFolderById: [String: String?] = [:]      // token → the folder it sits in (move origin; nil = ungrouped/favorites)
    private var dragReorderOnlyById: [String: Bool] = [:]   // token → its section is reorder-only (Favorites / no-folders flat list)
    private var draggingId: String?                         // the dragged row's token
    private var draggingOriginFolderId: String?             // the dragged row's folder when the drag began
    private var dragOrder: [String] = []                    // live order (tokens) of the dragged row's section
    private var dragGrabDY: CGFloat = 0
    private var dragSectionTop: CGFloat = 0
    private var dragReorderOnly = false                     // a favorites-section drag: reorder, never move folders
    private weak var dragHighlightedHeader: NSView?         // the drop-target header tinted during a move drag
    // Whole-row drag gesture (no visible grip): a press that moves past `dragThreshold` becomes a
    // drag, otherwise it selects on release. Lets the entire row act as the drag handle.
    private var rowDownToken: String?
    private var rowDownPoint: NSPoint = .zero
    private var rowDragging = false
    private let dragThreshold: CGFloat = 4

    // Cross-folder move targets, captured per build: each folder/Ungrouped section's drop band
    // (`folderId == nil` is Ungrouped; Favorites is never a target) and its header view, so a drag
    // that leaves its origin section can highlight and drop onto another section. `dragTargetActive`
    // gates `endDrag` between a move and the within-section reorder.
    private var dropBands: [(folderId: String?, top: CGFloat, bottom: CGFloat, header: NSView)] = []
    private var dragTargetActive = false
    private var dragTargetFolderId: String?

    /// SF Symbols and color swatches, made once instead of per row (#153).
    private let images = RailImageCache()
    /// The selection the rows were last styled for. A selection click restyles the rows of the old
    /// and the new connection in place instead of rebuilding the list (#153).
    private var renderedSelectedId = ""
    private var rowColoredById: [String: Bool] = [:]        // token → its connection has a color (a stripe, never the bar)
    private var selectionBarById: [String: NSView] = [:]   // token → the accent bar of a selected, uncolored row

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply() { needsLayout = true }

    /// Everything `rebuild()` draws from the store. The rail rebuilds only when one of these changed
    /// or it invalidated itself (#124): it is relaid out on every store change — a selection in the
    /// repo panel, a GitHub refresh — and none of those touch it. The search query stays out: typing
    /// already re-lays the list in place (`repopulateList`), and a full rebuild would drop the field's
    /// focus mid-type.
    ///
    /// Only the **width** is an input: the rows are laid out against it, while the height only sizes
    /// the border, the pinned footer and the list's viewport, which `fitToHeight()` re-fits without
    /// rebuilding the rows (#125).
    ///
    /// The selection isn't an input either: a click restyles two rows in place (`restyleSelection`)
    /// rather than rebuilding every row (#153).
    private struct Inputs: Equatable {
        let themeKey: String
        let scale: CGFloat
        let width: CGFloat
        let connections: [Domain.Connection]
        let folders: [Domain.Folder]
        let collapsedFolderIds: Set<String>
    }
    private var gate = RebuildGate<Inputs>()

    /// For a change to the rail's own state (a folder rename starting or ending), which `Inputs`
    /// doesn't carry.
    private func setNeedsRebuild() {
        gate.invalidate()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // Never tear the rows down mid-drag — the gesture repositions the live views directly. Checked
        // before the gate, so a pass skipped here isn't recorded as built: the drop's store update (or
        // `repopulateList`) settles the rows afterwards.
        if draggingId != nil { return }
        let inputs = Inputs(themeKey: store.themeKey, scale: uiScale, width: bounds.width,
                            connections: store.domainConnections, folders: store.domainFolders,
                            collapsedFolderIds: store.collapsedFolderIds)
        if gate.shouldRebuild(for: inputs) {
            rebuild()
        } else {
            fitToHeight()
            restyleSelection()
        }
    }

    /// The list's top edge, below the search header.
    private var listTop: CGFloat { z(56) }
    /// The pinned footer ("New folder" + "New connection"): two rows inside 8pt of padding, as in the
    /// Owners demo's `.crail-foot`.
    private var footerRowHeight: CGFloat { z(34) }
    private var footerHeight: CGFloat { footerRowHeight * 2 + z(16) }
    /// A connection row (the demo's `.r-row`): 6/16 padding around a 22pt icon box and two text lines.
    private var rowHeight: CGFloat { z(44) }
    /// Space after a section; with the next header's own top padding it makes the demo's 12pt.
    private var sectionGap: CGFloat { z(4) }
    /// The height-dependent views, kept from the last rebuild so `fitToHeight()` can move them.
    private weak var rightBorder: NSView?
    private weak var footerView: NSView?
    /// The list document's content height (its rows), before it is stretched to fill the viewport.
    private var listContentHeight: CGFloat = 0

    /// Re-fits what depends on the rail's height — the right border, the pinned footer, the list's
    /// viewport and its document's minimum height — without rebuilding the rows (#125).
    private func fitToHeight() {
        guard let scroll = listScroll else { return }
        let h = bounds.height
        rightBorder?.frame.size.height = h
        footerView?.frame.origin.y = h - footerHeight
        scroll.frame.size.height = h - listTop - footerHeight
        listDoc?.frame.size.height = max(listContentHeight, scroll.frame.height)
    }

    /// A section label (the demo's `.r-sec`): uppercase, letter-spaced mono in txt3 with its count in
    /// txt4 at the right. Layer-backed so Ungrouped can tint as a drag drop target.
    private func sectionHeader(_ title: String, count: String?, width: CGFloat, t: Theme) -> NSView {
        let v = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: z(26)))
        v.wantsLayer = true
        let l = sectionLabel(title, t: t)
        l.frame = NSRect(x: z(16), y: z(8), width: width - z(16) - z(58), height: z(15))
        v.addSubview(l)
        if let count { v.addSubview(sectionCount(count, width: width, t: t)) }
        return v
    }

    private func sectionLabel(_ title: String, t: Theme) -> NSTextField {
        trackedLabel(title.uppercased(), mono(10.5, .semibold), t.txt3, kern: z(0.84))
    }

    /// A section's count, right-aligned with the rows' stars.
    private func sectionCount(_ count: String, width: CGFloat, t: Theme) -> NSTextField {
        let c = label(count, mono(10.5, .semibold), t.txt4, align: .right)
        c.frame = NSRect(x: width - z(14) - z(40), y: z(8), width: z(40), height: z(15))
        return c
    }

    /// A footer action row (the demo's `.crail-foot .r-row`): a "+" in the 22pt icon box, a title, and
    /// an optional right-aligned shortcut hint. Shared by "New folder" and "New connection" (#82).
    private func footerRow(title: String, hint: String?, rowH: CGFloat, width w: CGFloat, t: Theme,
                           action: @escaping () -> Void) -> ClickRow {
        let row = ClickRow(bg: nil)
        row.hoverColor = t.hover
        row.onClick = action
        row.frame = NSRect(x: 0, y: 0, width: w, height: rowH)
        row.addSubview(iconBox(glyph: nil, rowHeight: rowH, t: t))
        let lbl = label(title, sys(12.5), t.txt2)
        lbl.sizeToFit()
        lbl.frame = NSRect(x: z(48), y: ((rowH - lbl.frame.height) / 2).rounded(), width: w - z(48) - z(50),
                           height: lbl.frame.height)
        row.addSubview(lbl)
        if let hint {
            let h = label(hint, mono(10.5), t.txt4, align: .right)
            h.sizeToFit()
            h.frame = NSRect(x: w - z(14) - z(40), y: ((rowH - h.frame.height) / 2).rounded(), width: z(40),
                             height: h.frame.height)
            row.addSubview(h)
        }
        return row
    }

    /// The 22pt icon box at a row's leading edge (the demo's `.r-ico`): card fill, cardbr border, and a
    /// 12pt SF Symbol (`terminal`, `folder`) or — with nil — a "+".
    private func iconBox(glyph symbol: String?, rowHeight rowH: CGFloat, t: Theme) -> BoxView {
        let size = z(22)
        let box = BoxView(bg: t.card, radius: z(6), border: t.cardbr)
        box.frame = NSRect(x: z(16), y: ((rowH - size) / 2).rounded(), width: size, height: size)
        guard let symbol else {
            box.addSubview(centeredGlyph("+", sys(14), t.txt3, in: box.frame.size))
            return box
        }
        let icon = NSImageView()
        icon.image = images.symbol(symbol, pointSize: z(10), weight: .medium)
        icon.contentTintColor = t.txt3
        icon.imageScaling = .scaleProportionallyDown
        icon.frame = NSRect(x: (size - z(12)) / 2, y: (size - z(12)) / 2, width: z(12), height: z(12))
        box.addSubview(icon)
        return box
    }

    /// A collapsible folder section header: a disclosure chevron, the folder name as a section label (or
    /// its inline rename editor when `editingFolderId` matches), and a member count. The whole header is
    /// one `ClickRow` — a single click toggles collapse, a quick second click renames
    /// (`handleFolderClick`) — with a right-click menu for Rename / Delete. Captured into `dropBands` so
    /// a connection drag can drop onto it (#82).
    private func folderHeader(id: String, name: String, count: Int, collapsed: Bool,
                              width w: CGFloat, t: Theme) -> ClickRow {
        let row = ClickRow(bg: nil)
        row.hoverColor = t.hover
        row.frame = NSRect(x: 0, y: 0, width: w, height: z(26))
        row.onClick = { [weak self] in self?.handleFolderClick(id) }

        let chevron = label(collapsed ? "▸" : "▾", sys(9), t.txt4)
        chevron.frame = NSRect(x: z(14), y: z(8), width: z(12), height: z(14)); row.addSubview(chevron)

        let nameX = z(28), nameW = w - z(28) - z(58)
        if editingFolderId == id {
            row.addSubview(folderRenameEditor(name, frame: NSRect(x: nameX, y: z(5), width: nameW, height: z(18)), t: t))
        } else {
            let nameLabel = sectionLabel(name, t: t)
            nameLabel.frame = NSRect(x: nameX, y: z(8), width: nameW, height: z(15))
            row.addSubview(nameLabel)
        }
        row.addSubview(sectionCount("\(count)", width: w, t: t))

        row.menuProvider = { [weak self] in self?.folderMenu(folderId: id) }
        return row
    }

    /// A folder header's right-click menu: Rename / Delete (the cascade-delete confirm lives in the App
    /// layer). Built as it opens.
    private func folderMenu(folderId id: String) -> NSMenu {
        let menu = NSMenu()
        let rename = NSMenuItem(title: "Rename…", action: #selector(renameFolderMenuAction(_:)), keyEquivalent: "")
        rename.target = self; rename.representedObject = id
        let remove = NSMenuItem(title: "Delete…", action: #selector(deleteFolderMenuAction(_:)), keyEquivalent: "")
        remove.target = self; remove.representedObject = id
        menu.addItem(rename); menu.addItem(.separator()); menu.addItem(remove)
        return menu
    }

    /// A connection row (the demo's `.r-row`): the icon box, the name over its host / path, and the
    /// favorite star. The selected row has the hover fill and a 2pt accent bar (`.r-row.on`).
    private func connRow(_ c: Connection, currentFolderId: String?, token: String,
                         width: CGFloat, t: Theme) -> ClickRow {
        let selected = store.selectedConnId == c.id
        let h = rowHeight
        let row = ClickRow(bg: selected ? t.hover : nil)
        row.hoverColor = t.hover
        row.frame = NSRect(x: 0, y: 0, width: width, height: h)

        // Connection color (#102): a solid leading stripe marks the connection, selected or not, in
        // place of the accent bar. No wash over the row, so the names read the same on every row.
        rowColoredById[token] = c.color != nil
        if let color = c.color {
            let stripe = BoxView(bg: t.swatch(color))
            stripe.frame = NSRect(x: 0, y: 0, width: z(3), height: h)
            row.addSubview(stripe)
        } else if selected {
            addSelectionBar(to: row, token: token, t: t)
        }
        row.addSubview(iconBox(glyph: c.kind == .ssh ? "terminal" : "folder", rowHeight: h, t: t))

        // The UI test finds the row's left edge 48pt left of the name label (BosunUITests).
        let textX = z(48), textW = width - z(48) - z(38)
        let name = label(c.name, sys(12.5, .medium), t.txt)
        name.frame = NSRect(x: textX, y: z(6), width: textW, height: z(17))
        row.addSubview(name)

        let meta = label(c.meta, mono(10.5), t.txt4)
        meta.frame = NSRect(x: textX, y: z(23), width: textW, height: z(14))
        row.addSubview(meta)

        // The whole row is the drag handle (no visible grip). A transparent catcher over the row
        // turns a press-and-move past a small threshold into a drag — reorder within the section, or
        // drop onto another folder/Ungrouped band to move it — while a press that doesn't move
        // selects on release (a quick second select opens). It sits above the labels so the gesture
        // works anywhere on the row; the star hit-zone is added after it so favoriting still works.
        let drag = DragGrip(frame: NSRect(x: 0, y: 0, width: width, height: h))
        drag.onDown = { [weak self] e in self?.rowMouseDown(token, event: e) }
        drag.onDrag = { [weak self] e in self?.rowMouseDragged(event: e) }
        drag.onUp = { [weak self] _ in self?.rowMouseUp(c.id) }
        row.addSubview(drag)

        // Clickable star toggles favorite (independent of the row's select/drag), above the catcher.
        // The star's 12pt column ends 16pt from the edge; the hit zone is wider than the glyph.
        let hit = z(24)
        let starHit = ClickRow(radius: z(5))
        starHit.frame = NSRect(x: width - z(16) - z(6) - hit / 2, y: ((h - hit) / 2).rounded(), width: hit, height: hit)
        starHit.hoverColor = t.hover
        starHit.onClick = { [weak self] in self?.onToggleFavorite?(c.id) }
        let star = label(c.isFavorite ? "★" : "☆", sys(11), c.isFavorite ? t.accent : t.txt5, align: .center)
        star.sizeToFit()
        star.frame = NSRect(x: 0, y: ((hit - star.frame.height) / 2).rounded(), width: hit, height: star.frame.height)
        starHit.addSubview(star)
        row.addSubview(starHit)

        // Right-click anywhere on the row — the drag catcher and the star have no menu of their own,
        // so the click falls through to the row — builds its menu as it opens.
        row.menuProvider = { [weak self] in self?.connectionMenu(c, currentFolderId: currentFolderId) }
        return row
    }

    /// The selected row's 2pt accent bar (`.r-row.on`), at the row's leading edge under its content.
    private func addSelectionBar(to row: NSView, token: String, t: Theme) {
        let bar = BoxView(bg: t.accent)
        bar.frame = NSRect(x: 0, y: 0, width: z(2), height: row.frame.height)
        row.addSubview(bar, positioned: .below, relativeTo: nil)
        selectionBarById[token] = bar
    }

    /// Restyle the rows of the previously and the newly selected connection in place: the hover fill
    /// and, on an uncolored row, the accent bar. A connection shows on two rows when it's a favorite.
    private func restyleSelection() {
        let selected = store.selectedConnId
        guard selected != renderedSelectedId else { return }
        let t = store.theme
        for (token, connId) in rowConnId where connId == selected || connId == renderedSelectedId {
            guard let row = rowsById[token] else { continue }
            let isSelected = connId == selected
            row.setBase(isSelected ? t.hover : nil)
            if isSelected, rowColoredById[token] == false, selectionBarById[token] == nil {
                addSelectionBar(to: row, token: token, t: t)
            } else if !isSelected {
                selectionBarById.removeValue(forKey: token)?.removeFromSuperview()
            }
        }
        renderedSelectedId = selected
    }

    /// A connection row's right-click menu: Connect / Open / Edit / Duplicate / Delete / Move to folder
    /// / Color. Built as it opens, so no row holds a menu at rest (#153).
    private func connectionMenu(_ c: Connection, currentFolderId: String?) -> NSMenu {
        let t = store.theme
        let menu = NSMenu()
        let openTitle = c.kind == .ssh ? "Connect" : "Open in Terminal"
        let connect = NSMenuItem(title: openTitle, action: #selector(connectMenuAction(_:)), keyEquivalent: "")
        connect.target = self; connect.representedObject = c.id
        menu.addItem(connect)
        menu.addItem(.separator())
        let edit = NSMenuItem(title: "Edit…", action: #selector(editMenuAction(_:)), keyEquivalent: "")
        edit.target = self; edit.representedObject = c.id
        // No ellipsis: unlike "Edit…" this acts immediately, with no further UI (#101).
        let copy = NSMenuItem(title: "Duplicate", action: #selector(duplicateMenuAction(_:)), keyEquivalent: "")
        copy.target = self; copy.representedObject = c.id
        let remove = NSMenuItem(title: "Delete", action: #selector(deleteMenuAction(_:)), keyEquivalent: "")
        remove.target = self; remove.representedObject = c.id
        menu.addItem(edit); menu.addItem(copy); menu.addItem(remove)
        menu.addItem(.separator())
        if let moveItem = moveToFolderMenuItem(connId: c.id, currentFolderId: currentFolderId) {
            menu.addItem(moveItem)
        }
        menu.addItem(colorMenuItem(connId: c.id, current: c.color, t: t))
        return menu
    }

    /// Holds a "Move to folder…" submenu choice for `moveToFolderMenuAction`. `folderId == nil`
    /// means Ungrouped. A class so it rides `NSMenuItem.representedObject`.
    private final class MoveTarget: NSObject {
        let connId: String
        let folderId: String?
        init(connId: String, folderId: String?) { self.connId = connId; self.folderId = folderId }
    }

    /// A "Move to folder…" parent item whose submenu lists Ungrouped (when the row is in a folder)
    /// plus every folder except the one the row already sits in. `nil` when there's nowhere to move
    /// it (no folders, and already ungrouped). The drag offers the same move; this is the reliable,
    /// always-available path (#82).
    private func moveToFolderMenuItem(connId: String, currentFolderId: String?) -> NSMenuItem? {
        let folders = store.domainFolders
        let others = folders.filter { $0.id.uuidString != currentFolderId }
        let canUngroup = currentFolderId != nil
        guard !others.isEmpty || canUngroup else { return nil }

        let submenu = NSMenu()
        if canUngroup {
            let item = NSMenuItem(title: "Ungrouped", action: #selector(moveToFolderMenuAction(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = MoveTarget(connId: connId, folderId: nil)
            submenu.addItem(item); submenu.addItem(.separator())
        }
        for folder in others {
            let item = NSMenuItem(title: folder.name, action: #selector(moveToFolderMenuAction(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = MoveTarget(connId: connId, folderId: folder.id.uuidString)
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: "Move to folder", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        return parent
    }

    /// Holds a "Color" submenu choice for `colorMenuAction`. `color == nil` means None. A class so it
    /// rides `NSMenuItem.representedObject`, like `MoveTarget`.
    private final class ColorTarget: NSObject {
        let connId: String
        let color: ConnectionColor?
        init(connId: String, color: ConnectionColor?) { self.connId = connId; self.color = color }
    }

    /// A "Color" parent item whose submenu offers None plus the eight palette colors (#102), each
    /// with a swatch in the current theme's shade and the current choice check-marked. Always present:
    /// any connection can be colored or cleared. Item titles have unique prefixes, so NSMenu
    /// type-select (which the GUI verification script drives) can reach each one by name.
    private func colorMenuItem(connId: String, current: ConnectionColor?, t: Theme) -> NSMenuItem {
        let submenu = NSMenu()
        let none = NSMenuItem(title: "None", action: #selector(colorMenuAction(_:)), keyEquivalent: "")
        none.target = self; none.representedObject = ColorTarget(connId: connId, color: nil)
        none.state = current == nil ? .on : .off
        none.image = images.swatch(nil, theme: t)
        submenu.addItem(none)
        submenu.addItem(.separator())
        for color in ConnectionColor.allCases {
            let item = NSMenuItem(title: color.label, action: #selector(colorMenuAction(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = ColorTarget(connId: connId, color: color)
            item.state = color == current ? .on : .off
            item.image = images.swatch(color, theme: t)
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        return parent
    }

    /// Single click selects; a second click on the same row within the system double-click
    /// interval opens its console. Timed here on the rail (which survives the selection rebuild)
    /// rather than relying on the row instance's clickCount.
    private func handleRowClick(_ id: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastClickId == id, now - lastClickAt <= NSEvent.doubleClickInterval {
            lastClickId = nil
            onConnect?(id)
        } else {
            lastClickId = id
            lastClickAt = now
            store.selectedConnId = id
        }
    }

    @objc private func connectMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onConnect?(id) }
    }
    @objc private func editMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onEdit?(id) }
    }
    @objc private func duplicateMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onDuplicate?(id) }
    }
    @objc private func deleteMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onDelete?(id) }
    }

    // MARK: Folder header — collapse, inline rename, menu actions (#82)

    /// A single click toggles the folder's collapse; a quick second click renames it. Timed on the
    /// rail (which survives the collapse rebuild), mirroring `handleRowClick`. The double-click's
    /// second toggle is undone so entering rename doesn't also flip the collapse state.
    private func handleFolderClick(_ id: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastFolderClickId == id, now - lastFolderClickAt <= NSEvent.doubleClickInterval {
            lastFolderClickId = nil
            toggleFolderCollapse(id)   // revert the first click's toggle, then rename
            beginFolderRename(id)
        } else {
            lastFolderClickId = id
            lastFolderClickAt = now
            toggleFolderCollapse(id)
        }
    }

    private func toggleFolderCollapse(_ id: String) {
        if store.collapsedFolderIds.contains(id) {
            store.collapsedFolderIds.remove(id)
        } else {
            store.collapsedFolderIds.insert(id)
        }
    }

    /// Begin inline rename of a folder header. Mirrors `TerminalContainerView.beginRename`: the rename
    /// state is set and a rebuild swaps the name label for an editor.
    private func beginFolderRename(_ id: String) {
        editingFolderId = id
        setNeedsRebuild()
    }

    /// Public entry so the App layer can drop a freshly-created folder straight into rename
    /// (Finder-style: "New folder" appears, already editable).
    func beginRenamingFolder(_ id: String) { beginFolderRename(id) }

    private func commitFolderRename() {
        guard let id = editingFolderId else { return }
        let name = folderEditField?.stringValue ?? ""
        editingFolderId = nil
        folderEditField = nil
        onRenameFolder?(id, name.trimmingCharacters(in: .whitespacesAndNewlines))
        setNeedsRebuild()
    }

    private func cancelFolderRename() {
        guard editingFolderId != nil else { return }
        editingFolderId = nil
        folderEditField = nil
        setNeedsRebuild()
    }

    /// The inline editor swapped in for a folder header's name label. Mirrors
    /// `TerminalContainerView.renameEditor`: borderless, made first responder with all text selected
    /// on the next runloop (so the field is in the view tree first).
    private func folderRenameEditor(_ value: String, frame: NSRect, t: Theme) -> NSTextField {
        let tf = NSTextField(string: value)
        tf.font = sys(11, .semibold)
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.textColor = t.txt
        tf.lineBreakMode = .byTruncatingTail
        tf.delegate = self
        tf.frame = frame
        tf.appearance = NSAppearance(named: t.key == "light" ? .aqua : .darkAqua)
        folderEditField = tf
        DispatchQueue.main.async { [weak self, weak tf] in
            guard let tf, self?.editingFolderId != nil else { return }
            self?.window?.makeFirstResponder(tf)
            tf.currentEditor()?.selectAll(nil)
        }
        return tf
    }

    @objc private func renameFolderMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { beginFolderRename(id) }
    }
    @objc private func deleteFolderMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onDeleteFolder?(id) }
    }
    @objc private func moveToFolderMenuAction(_ sender: NSMenuItem) {
        if let target = sender.representedObject as? MoveTarget {
            onMoveConnection?(target.connId, target.folderId)
        }
    }
    @objc private func colorMenuAction(_ sender: NSMenuItem) {
        if let target = sender.representedObject as? ColorTarget {
            onSetColor?(target.connId, target.color)
        }
    }

    /// A muted, bordered card holding a wrapped message. With `tap` it highlights on hover and runs
    /// the closure on click (the no-connections prompt opens the New-connection sheet); without it
    /// the card is inert (the no-matches notice). Height hugs the wrapped text so there's no slack.
    private func emptyHint(_ text: String, width: CGFloat, t: Theme, tap: (() -> Void)? = nil) -> ClickRow {
        let rowW = width - z(28)
        let pad: CGFloat = z(11)
        let textW = rowW - z(24)
        let l = label(text, sys(11.5), t.txt4, lines: 0)
        l.preferredMaxLayoutWidth = textW
        let textH = ceil(l.fittingSize.height)
        l.frame = NSRect(x: z(12), y: pad, width: textW, height: textH)
        let row = ClickRow(bg: t.card, radius: z(8))
        if let tap {
            row.hoverColor = t.hover
            row.onClick = tap
        }
        row.frame = NSRect(x: z(14), y: 0, width: rowW, height: textH + pad * 2)
        row.layer?.borderColor = t.line2.cgColor
        row.layer?.borderWidth = z(1)
        row.addSubview(l)
        return row
    }

    private func rebuild() {
        // Reuse the existing scroll view across rebuilds so its autohiding scroller doesn't flash on
        // every selection (#78), and restore its offset so the list doesn't jump to the top. Keep it
        // out of the blanket teardown; the chrome around it is cheap to recreate.
        let priorListOffset = listScroll?.contentView.bounds.origin
        let keptScroll = listScroll
        subviews.forEach { if $0 !== keptScroll { $0.removeFromSuperview() } }
        let t = store.theme
        layer?.backgroundColor = t.panel.cgColor
        let w = bounds.width
        guard w > 60 else { keptScroll?.removeFromSuperview(); listScroll = nil; return }   // collapsed

        // Right border.
        let border = BoxView(bg: t.line)
        border.frame = NSRect(x: w - z(1), y: 0, width: z(1), height: bounds.height)
        addSubview(border)
        rightBorder = border

        // Search header (the demo's `.search`): an editable field that filters the list live as the user
        // types (⌘K focuses it). Styled borderless like the detail composer so it blends into the box.
        let searchW = w - z(24), searchH = z(32)
        let search = BoxView(bg: t.card, radius: z(8), border: t.line2)
        search.frame = NSRect(x: z(12), y: z(12), width: searchW, height: searchH)
        let mag = NSImageView()
        mag.image = images.symbol("magnifyingglass", pointSize: z(10), weight: .medium)
        mag.contentTintColor = t.txt4
        mag.imageScaling = .scaleProportionallyDown
        mag.frame = NSRect(x: z(10), y: (searchH - z(12)) / 2, width: z(12), height: z(12))
        search.addSubview(mag)
        // "⌘K" in a small hover-colored key cap at the right edge.
        let kbdFont = mono(10.5, .medium)
        let kbdW = ceil(("⌘K" as NSString).size(withAttributes: [.font: kbdFont]).width) + z(10)
        let kbd = BoxView(bg: t.hover, radius: z(4))
        kbd.frame = NSRect(x: searchW - z(10) - kbdW, y: ((searchH - z(17)) / 2).rounded(), width: kbdW, height: z(17))
        // Center the glyphs on both axes inside the cap (a plain label top-aligns its text).
        kbd.addSubview(centeredGlyph("⌘K", kbdFont, t.txt4, in: kbd.frame.size))
        let field = NSTextField(string: searchQuery)
        field.font = sys(12.5)
        field.placeholderAttributedString = NSAttributedString(
            string: "Search connections…", attributes: [.font: sys(12.5), .foregroundColor: t.txt4])
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = t.txt
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
        field.appearance = NSAppearance(named: t.key == "light" ? .aqua : .darkAqua)
        field.frame = NSRect(x: z(28), y: ((searchH - z(18)) / 2).rounded(), width: kbd.frame.minX - z(6) - z(28),
                             height: z(18))
        search.addSubview(field)
        searchField = field
        search.addSubview(kbd)
        addSubview(search)

        // Footer: two stacked action rows — "New folder" above "New connection" (#82).
        let footerRowH = footerRowHeight
        let footerH = footerHeight
        let footer = FlippedView(frame: NSRect(x: 0, y: bounds.height - footerH, width: w, height: footerH))
        let ftBorder = BoxView(bg: t.line)
        ftBorder.frame = NSRect(x: 0, y: 0, width: w, height: z(1)); footer.addSubview(ftBorder)
        let newFolder = footerRow(title: "New folder", hint: nil, rowH: footerRowH, width: w, t: t) {
            [weak self] in self?.onCreateFolder?()
        }
        newFolder.frame.origin.y = z(8); footer.addSubview(newFolder)
        let newConn = footerRow(title: "New connection", hint: "⌘N", rowH: footerRowH, width: w, t: t) {
            [weak self] in self?.onAdd?()
        }
        newConn.frame.origin.y = z(8) + footerRowH; footer.addSubview(newConn)
        addSubview(footer)
        footerView = footer

        // Scrollable list. Its document is built by `makeListDocument` so a keystroke can rebuild
        // just the document (keeping the sibling search field focused), not the whole rail. The
        // scroll view itself is reused across rebuilds (created once) so the autohiding scroller
        // doesn't flash on selection (#78); only its frame and document change.
        let top = listTop
        let scroll = keptScroll ?? {
            let s = NSScrollView()
            s.drawsBackground = false
            s.hasVerticalScroller = true
            s.autohidesScrollers = true
            s.verticalScrollElasticity = .allowed
            return s
        }()
        scroll.frame = NSRect(x: 0, y: top, width: w, height: bounds.height - top - footerH)
        scroll.documentView = makeListDocument(width: w, minHeight: scroll.frame.height, t: t)
        if scroll.superview == nil { addSubview(scroll) }
        listScroll = scroll

        // Restore the user's place across the rebuild, clamped to the new content height so we never
        // land in empty space (mirrors RepoPanelView). Swapping `documentView` resets to the top.
        if let off = priorListOffset, let doc = scroll.documentView {
            let maxY = max(0, doc.frame.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: off.x, y: min(off.y, maxY)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// Build the (filtered) connection list as a fresh document view. Sections come from the pure
    /// `ConnectionGrouping` rule via `store.connectionSections` — Favorites (pinned), one collapsible
    /// header per user folder (empty folders included as drop targets), then Ungrouped — each narrowed
    /// by the current `searchQuery` via `ConnectionSearch`. The kind-based SSH/LOCAL split is gone (#82).
    private func makeListDocument(width w: CGFloat, minHeight: CGFloat, t: Theme) -> FlippedView {
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: z(10)))
        listDoc = doc
        rowsById = [:]; sectionTokensById = [:]; sectionConnIdsById = [:]; sectionTopById = [:]
        rowConnId = [:]; rowFolderById = [:]; dragReorderOnlyById = [:]; dropBands = []
        rowColoredById = [:]; selectionBarById = [:]
        renderedSelectedId = store.selectedConnId
        var y: CGFloat = z(4)

        func place(_ hint: NSView) { hint.frame.origin.y = y; doc.addSubview(hint); y += hint.frame.height + z(4) }

        // Whole-rail empty state: nothing at all to organize.
        if store.domainConnections.isEmpty, store.domainFolders.isEmpty {
            place(emptyHint("No connections yet. Press ⌘N to add an SSH remote or a local folder.",
                            width: w, t: t, tap: { [weak self] in self?.onAdd?() }))
            listContentHeight = y
            doc.frame.size.height = max(y, minHeight)
            return doc
        }

        let query = searchQuery
        func keep(_ c: Connection) -> Bool { ConnectionSearch.matches(query: query, in: c.name, c.meta) }

        let sections = store.connectionSections
        let hasFolders = sections.contains { if case .folder = $0.kind { return true }; return false }

        // Lay out one section's connection rows, registering each for drag under a per-row token.
        // Every connection is draggable; `folderId` is the move origin (nil = Ungrouped/Favorites),
        // and `reorderOnly` blocks cross-folder moves (Favorites and the no-folders flat list).
        func rows(_ items: [Connection], folderId: String?, sectionTag: String, reorderOnly: Bool) {
            let connIds = items.map(\.id)
            let tokens = items.map { "\(sectionTag)/\($0.id)" }
            let firstRowTop = y
            for (i, c) in items.enumerated() {
                let token = tokens[i]
                let r = connRow(c, currentFolderId: folderId, token: token, width: w, t: t)
                r.frame.origin.y = y; doc.addSubview(r); y += rowHeight
                rowsById[token] = r
                sectionTokensById[token] = tokens
                sectionConnIdsById[token] = connIds
                sectionTopById[token] = firstRowTop
                rowConnId[token] = c.id
                rowFolderById[token] = folderId
                dragReorderOnlyById[token] = reorderOnly
            }
        }

        var shownAnyRow = false
        for section in sections {
            let items = section.connections.filter(keep)
            switch section.kind {
            case .favorites:
                guard !items.isEmpty else { continue }
                let head = sectionHeader("Favorites", count: "\(items.count)", width: w, t: t)
                head.frame.origin.y = y; doc.addSubview(head); y += z(28)
                rows(items, folderId: nil, sectionTag: "fav", reorderOnly: true)
                y += sectionGap; shownAnyRow = true

            case let .folder(id, name):
                let collapsed = store.collapsedFolderIds.contains(id)
                let header = folderHeader(id: id, name: name, count: section.connections.count,
                                          collapsed: collapsed, width: w, t: t)
                let bandTop = y
                header.frame.origin.y = y; doc.addSubview(header); y += z(28)
                if !collapsed {
                    rows(items, folderId: id, sectionTag: id, reorderOnly: false)
                    shownAnyRow = shownAnyRow || !items.isEmpty
                }
                dropBands.append((folderId: id, top: bandTop, bottom: y, header: header))
                y += sectionGap

            case .ungrouped:
                if hasFolders {
                    // A named catch-all section alongside the folders.
                    let header = sectionHeader("Ungrouped", count: "\(section.connections.count)", width: w, t: t)
                    let bandTop = y
                    header.frame.origin.y = y; doc.addSubview(header); y += z(28)
                    rows(items, folderId: nil, sectionTag: "ung", reorderOnly: false)
                    dropBands.append((folderId: nil, top: bandTop, bottom: y, header: header))
                    y += sectionGap
                } else {
                    // No folders yet: a flat list, no header (the no-folders default, #82).
                    rows(items, folderId: nil, sectionTag: "ung", reorderOnly: true)
                    y += sectionGap
                }
                shownAnyRow = shownAnyRow || !items.isEmpty
            }
        }

        if !shownAnyRow, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A live query that matched nothing — distinct from the no-connections state above.
            let shown = query.trimmingCharacters(in: .whitespacesAndNewlines)
            place(emptyHint("No connections match “\(shown)”.", width: w, t: t))
        }

        listContentHeight = y
        doc.frame.size.height = max(y, minHeight)
        return doc
    }

    /// Rebuild only the list document in response to a keystroke, leaving the (sibling) search field
    /// untouched so it keeps first-responder status and its insertion point.
    private func repopulateList() {
        guard let scroll = listScroll else { return }
        scroll.documentView = makeListDocument(width: scroll.frame.width,
                                                minHeight: scroll.frame.height, t: store.theme)
    }

    /// Focus the search field (the ⌘K target). The field exists only when the rail is expanded; the
    /// App layer expands the rail first (see `BosunView.focusConnectionSearch`).
    func focusSearch() {
        guard let field = searchField else { return }
        window?.makeFirstResponder(field)
    }

    // MARK: Drag — reorder within a section, or move a connection across folders (#82)

    /// The whole connection row is a drag handle. A press records the start; a drag past the
    /// threshold begins the gesture; a release without a drag is a plain select/open click.
    private func rowMouseDown(_ token: String, event: NSEvent) {
        rowDownToken = token
        rowDownPoint = event.locationInWindow
        rowDragging = false
    }
    private func rowMouseDragged(event: NSEvent) {
        guard let token = rowDownToken else { return }
        if !rowDragging {
            let moved = max(abs(event.locationInWindow.x - rowDownPoint.x),
                            abs(event.locationInWindow.y - rowDownPoint.y))
            guard moved >= dragThreshold else { return }
            rowDragging = true
            beginDrag(token, event: event)
        }
        updateDrag(event: event)
    }
    private func rowMouseUp(_ connId: String) {
        if rowDragging { endDrag() } else { handleRowClick(connId) }
        rowDownToken = nil
        rowDragging = false
    }

    private func beginDrag(_ token: String, event: NSEvent) {
        guard let doc = listDoc, let row = rowsById[token],
              let sectionTokens = sectionTokensById[token], let top = sectionTopById[token] else { return }
        draggingId = token
        dragOrder = sectionTokens
        dragSectionTop = top
        dragReorderOnly = dragReorderOnlyById[token] ?? false
        draggingOriginFolderId = rowFolderById[token] ?? nil
        dragTargetActive = false
        dragTargetFolderId = nil
        let p = doc.convert(event.locationInWindow, from: nil)
        dragGrabDY = p.y - row.frame.origin.y
        doc.addSubview(row)                 // raise above siblings
        row.layer?.shadowColor = NSColor.black.cgColor
        row.layer?.shadowOpacity = 0.35
        row.layer?.shadowRadius = z(8)
        row.layer?.shadowOffset = CGSize(width: 0, height: z(2))
        row.layer?.masksToBounds = false
        row.setBase(store.theme.card)       // show the row as "picked up"
    }

    private func updateDrag(event: NSEvent) {
        guard let token = draggingId, let doc = listDoc, let row = rowsById[token] else { return }
        let n = dragOrder.count
        let h = rowHeight
        let p = doc.convert(event.locationInWindow, from: nil)
        let withinOrigin = p.y >= dragSectionTop && p.y <= dragSectionTop + CGFloat(n) * h

        if dragReorderOnly || withinOrigin {
            // Reorder within the section (#79): clamp the row to the section's slots and reflow.
            clearDropHighlight()
            guard let from = dragOrder.firstIndex(of: token) else { return }
            let minY = dragSectionTop, maxY = dragSectionTop + CGFloat(n - 1) * h
            let newTop = max(minY, min(maxY, p.y - dragGrabDY))
            row.frame.origin.y = newTop
            var target = Int(((newTop + h / 2) - dragSectionTop) / h)
            target = max(0, min(n - 1, target))
            if target != from { dragOrder.insert(dragOrder.remove(at: from), at: target) }
            for (i, rid) in dragOrder.enumerated() where rid != token {
                rowsById[rid]?.frame.origin.y = dragSectionTop + CGFloat(i) * h
            }
        } else {
            // Outside the origin section: the row follows the cursor and we hunt for a drop band on
            // another folder / Ungrouped section to move into.
            row.frame.origin.y = p.y - dragGrabDY
            for (i, rid) in dragOrder.enumerated() where rid != token {
                rowsById[rid]?.frame.origin.y = dragSectionTop + CGFloat(i) * h   // settle origin rows
            }
            if let band = dropBands.first(where: { $0.top <= p.y && p.y < $0.bottom && $0.folderId != draggingOriginFolderId }) {
                if !dragTargetActive || dragTargetFolderId != band.folderId {
                    clearDropHighlight()
                    dragTargetActive = true
                    dragTargetFolderId = band.folderId
                    band.header.layer?.backgroundColor = store.theme.accentbg.cgColor
                    dragHighlightedHeader = band.header
                }
            } else {
                clearDropHighlight()
            }
        }
    }

    private func endDrag() {
        guard let token = draggingId else { return }
        draggingId = nil
        // Snapshot the drop target *before* clearing the highlight — `clearDropHighlight` resets
        // `dragTargetActive`, so reading it after would always miss the move.
        let movedToFolder = dragTargetActive
        let targetFolderId = dragTargetFolderId
        clearDropHighlight()
        dragTargetFolderId = nil
        // A move across folders wins when the drop landed on another section's band; otherwise it's
        // a within-section reorder (a single element shifting slots). Either way the App layer
        // persists and the resulting store update triggers the settling rebuild; a no-op just settles.
        if movedToFolder, let connId = rowConnId[token] {
            onMoveConnection?(connId, targetFolderId)
        } else if let original = sectionConnIdsById[token],
                  let from = sectionTokensById[token]?.firstIndex(of: token),
                  let to = dragOrder.firstIndex(of: token), from != to {
            onReorder?(original.compactMap(UUID.init(uuidString:)), from, to)
        } else {
            repopulateList()
        }
    }

    private func clearDropHighlight() {
        dragHighlightedHeader?.layer?.backgroundColor = nil
        dragHighlightedHeader = nil
        dragTargetActive = false
    }
}

extension ConnectionRailView: NSTextFieldDelegate {
    /// Live-filter the list as the user types. Updates only the rail-local query and the list
    /// document — never `store.notify()` — so the field keeps focus while the list below it changes.
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === searchField else { return }
        searchQuery = field.stringValue
        repopulateList()
    }

    /// Folder rename: Return commits, Esc cancels. Search field: Esc clears an active filter
    /// instead of AppKit's default "revert" behavior.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === folderEditField {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): commitFolderRename(); return true
            case #selector(NSResponder.cancelOperation(_:)): cancelFolderRename(); return true
            default: return false
            }
        }
        guard control === searchField, selector == #selector(NSResponder.cancelOperation(_:)),
              !(searchField?.stringValue.isEmpty ?? true) else { return false }
        searchField?.stringValue = ""
        searchQuery = ""
        repopulateList()
        return true
    }

    /// Clicking away (focus loss) commits a folder rename. Guarded by `editingFolderId` so the
    /// commit-then-rebuild that clears the field can't re-enter. Mirrors `TerminalContainerView`.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard editingFolderId != nil, (obj.object as? NSTextField) === folderEditField else { return }
        commitFolderRename()
    }
}
