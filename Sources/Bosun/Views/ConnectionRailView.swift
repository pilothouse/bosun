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
    // correct however the rows are rebuilt or reused.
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
    /// field's focus mid-type. Typing instead reloads only the list below the (sibling) field via
    /// `reloadList`, so the field keeps its focus and insertion point.
    private var searchQuery = ""
    private weak var searchField: NSTextField?
    private weak var listScroll: NSScrollView?

    // The list (#153). `list` lays out every header and row as data; views exist only for the entries
    // near the viewport (± `listMargin`), keyed by row token / header key, and are reused from the
    // spares as the list scrolls. The document view, and so the scroll offset, survives every reload.
    private weak var listDoc: FlippedView?
    private var list = RailListModel()
    private var liveRows: [String: RailConnectionRow] = [:]
    private var liveHeaders: [String: RailSectionHeader] = [:]
    private var spareRows: [RailConnectionRow] = []
    private var spareHeaders: [RailSectionHeader] = []
    private var hintView: ClickRow?
    /// Set while the list's views or its document are being changed, so the clip view's bounds
    /// notifications that this causes don't re-enter `materializeList`.
    private var isUpdatingList = false
    /// SF Symbols and color swatches, made once instead of per row.
    private let images = RailImageCache()
    /// The selection the rows were last styled for. A selection click restyles the rows of the old
    /// and the new connection in place instead of reloading the list.
    private var renderedSelectedId = ""

    // Live drag-to-reorder state, mirroring `ManageOrgsSheet` but scoped to one section. A drag moves
    // the dragged row with the cursor and shows its section's other rows in `dragOrder`, without a
    // reload; `draggingId != nil` also blocks the rebuild so the gesture isn't torn down mid-drag.
    // Drag state is keyed by the row's *token* ("<section>/<connId>"), not the connection id: a
    // favorited connection appears in both Favorites and its folder, so the same id renders twice —
    // the token disambiguates which rendered row is dragged.
    private var draggingId: String?                         // the dragged row's token
    private var dragSection: RailListSection?               // the dragged row's section, as the drag began
    private var dragSlots: RailDragSlots?
    private var dragOrder: [String] = []                    // live order (tokens) of the dragged row's section
    private var dragGrabDY: CGFloat = 0
    // Whole-row drag gesture (no visible grip): a press that moves past `dragThreshold` becomes a
    // drag, otherwise it selects on release. Lets the entire row act as the drag handle.
    private var rowDownToken: String?
    private var rowDownPoint: NSPoint = .zero
    private var rowDragging = false
    private let dragThreshold: CGFloat = 4

    // Cross-folder move: a drag that leaves its origin section looks for another section's drop band
    // (`list.dropBands`; Favorites is never a target), tints that section's header and drops onto it.
    // `dragTargetActive` gates `endDrag` between a move and the within-section reorder.
    private var dragTargetActive = false
    private var dragTargetFolderId: String?
    private var dragHighlightedKey: String?                 // the header tinted as the drop target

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
    /// already reloads the list in place (`reloadList`), and a full rebuild would drop the field's
    /// focus mid-type.
    ///
    /// Only the **width** is an input: the rows are laid out against it, while the height only sizes
    /// the border, the pinned footer and the list's viewport, which `fitToHeight()` re-fits without
    /// rebuilding the rows (#125).
    ///
    /// The selection isn't an input either: a click restyles two rows in place (`restyleSelection`)
    /// rather than reloading the list (#153).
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
        // Never reload the list mid-drag — the gesture positions the live views directly. Checked
        // before the gate, so a pass skipped here isn't recorded as built: the drop's store update (or
        // `reloadList`) settles the rows afterwards.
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
    /// How far past each edge of the viewport rows are kept built, so a scroll step shows rows that
    /// already exist.
    private var listMargin: CGFloat { rowHeight * 6 }
    private var listMetrics: RailListModel.Metrics {
        RailListModel.Metrics(rowHeight: rowHeight, headerHeight: z(26), headerAdvance: z(28),
                              sectionGap: z(4), topInset: z(4), hintGap: z(4))
    }
    /// The height-dependent views, kept from the last rebuild so `fitToHeight()` can move them.
    private weak var rightBorder: NSView?
    private weak var footerView: NSView?

    /// Re-fits what depends on the rail's height — the right border, the pinned footer, the list's
    /// viewport and its document's minimum height — without rebuilding the rows (#125). A taller
    /// viewport may show rows that have no view yet, so it materializes them.
    private func fitToHeight() {
        guard let scroll = listScroll else { return }
        let h = bounds.height
        rightBorder?.frame.size.height = h
        footerView?.frame.origin.y = h - footerHeight
        scroll.frame.size.height = h - listTop - footerHeight
        listDoc?.frame.size.height = max(list.contentHeight, scroll.frame.height)
        materializeList(reconfigure: false)
    }

    /// A footer action row (the demo's `.crail-foot .r-row`): a "+" in the 22pt icon box, a title, and
    /// an optional right-aligned shortcut hint. Shared by "New folder" and "New connection" (#82).
    private func footerRow(title: String, hint: String?, rowH: CGFloat, width w: CGFloat, t: Theme,
                           action: @escaping () -> Void) -> ClickRow {
        let row = ClickRow(bg: nil)
        row.hoverColor = t.hover
        row.onClick = action
        row.frame = NSRect(x: 0, y: 0, width: w, height: rowH)
        let size = z(22)
        let plusBox = BoxView(bg: t.card, radius: z(6), border: t.cardbr)
        plusBox.frame = NSRect(x: z(16), y: ((rowH - size) / 2).rounded(), width: size, height: size)
        plusBox.addSubview(centeredGlyph("+", sys(14), t.txt3, in: plusBox.frame.size))
        row.addSubview(plusBox)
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

    // MARK: Menus — built as they open, so no row or header holds one at rest (#153)

    /// A folder header's right-click menu: Rename / Delete (the cascade-delete confirm lives in the App
    /// layer).
    private func folderMenu(folderId id: String) -> NSMenu {
        let menu = NSMenu()
        let rename = NSMenuItem(title: "Rename…", action: #selector(renameFolderMenuAction(_:)), keyEquivalent: "")
        rename.target = self; rename.representedObject = id
        let remove = NSMenuItem(title: "Delete…", action: #selector(deleteFolderMenuAction(_:)), keyEquivalent: "")
        remove.target = self; remove.representedObject = id
        menu.addItem(rename); menu.addItem(.separator()); menu.addItem(remove)
        return menu
    }

    /// A connection row's right-click menu: Connect / Open / Edit / Duplicate / Delete / Move to folder
    /// / Color.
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
    /// interval opens its console. Timed here on the rail rather than relying on the row instance's
    /// clickCount.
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
    /// on the next runloop (so the field is in the view tree first). The header sets its frame.
    private func folderRenameEditor(_ value: String, t: Theme) -> NSTextField {
        let tf = NSTextField(string: value)
        tf.font = sys(11, .semibold)
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.textColor = t.txt
        tf.lineBreakMode = .byTruncatingTail
        tf.delegate = self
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
        // The scroll view and its document survive the rebuild — the autohiding scroller doesn't flash
        // on every change (#78), and the list keeps its scroll offset and its row views (#153). The
        // chrome around it is cheap to recreate.
        let keptScroll = listScroll
        subviews.forEach { if $0 !== keptScroll { $0.removeFromSuperview() } }
        let t = store.theme
        layer?.backgroundColor = t.panel.cgColor
        let w = bounds.width
        guard w > 60 else { discardList(); return }   // collapsed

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

        // The scrollable list, created once (see above); only its frame and contents change.
        let scroll = keptScroll ?? makeListScroll()
        scroll.frame = NSRect(x: 0, y: listTop, width: w, height: bounds.height - listTop - footerH)
        if scroll.superview == nil { addSubview(scroll) }
        listScroll = scroll
        reloadList(scrollToTop: false)
    }

    /// The list's scroll view and its document. The rail follows the clip view's bounds, so a scroll
    /// builds the rows coming into view (`listDidScroll`).
    private func makeListScroll() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .allowed
        let doc = FlippedView(frame: .zero)
        scroll.documentView = doc
        listDoc = doc
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(listDidScroll(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    /// Drop the list and every row view (the rail collapsed to nothing); the next rebuild starts over.
    private func discardList() {
        if let scroll = listScroll {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification,
                                                      object: scroll.contentView)
            scroll.removeFromSuperview()
        }
        listScroll = nil
        list = RailListModel()
        liveRows = [:]; liveHeaders = [:]; spareRows = []; spareHeaders = []
        hintView = nil
    }

    @objc private func listDidScroll(_ note: Notification) { materializeList(reconfigure: false) }

    /// Re-derive the list from the store and the search query, then refresh the views on screen. The
    /// document and its scroll offset are kept (clamped to the new height) — `scrollToTop` is for a
    /// new search, which starts at the top of its results.
    private func reloadList(scrollToTop: Bool) {
        guard let scroll = listScroll, let doc = listDoc else { return }
        let t = store.theme
        let w = scroll.frame.width
        var hint: ClickRow?
        list = RailListModel.build(
            sections: store.connectionSections, query: searchQuery, collapsedFolderIds: store.collapsedFolderIds,
            hasNoConnectionsOrFolders: store.domainConnections.isEmpty && store.domainFolders.isEmpty,
            metrics: listMetrics) { text, tappable in
                let card = emptyHint(text, width: w, t: t, tap: tappable ? { [weak self] in self?.onAdd?() } : nil)
                hint = card
                return card.frame.height
            }
        hintView?.removeFromSuperview()
        hintView = hint
        renderedSelectedId = store.selectedConnId

        isUpdatingList = true
        doc.frame = NSRect(x: 0, y: 0, width: w, height: max(list.contentHeight, scroll.frame.height))
        let offset = scroll.contentView.bounds.origin
        let maxY = max(0, doc.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: offset.x, y: scrollToTop ? 0 : min(offset.y, maxY)))
        scroll.reflectScrolledClipView(scroll.contentView)
        isUpdatingList = false
        materializeList(reconfigure: true)
    }

    /// Give every entry in (or near) the viewport a view, and return the rest to the spares. With
    /// `reconfigure` the views that stay show their entry's current content too (after a reload);
    /// without it (a scroll) only the views that come into view are configured.
    ///
    /// Two views stay whatever the viewport: the dragged row, which follows the cursor, and the header
    /// being renamed, whose editor holds the keyboard focus. While a row is dragged, its section's rows
    /// show in the drag's live order.
    private func materializeList(reconfigure: Bool) {
        guard !isUpdatingList, let scroll = listScroll, let doc = listDoc else { return }
        isUpdatingList = true
        defer { isUpdatingList = false }
        let t = store.theme
        let w = doc.frame.width
        let visible = scroll.contentView.bounds
        var indices = Array(RailLayout.visibleRange(of: list.spans, top: Double(visible.minY),
                                                    bottom: Double(visible.maxY), margin: Double(listMargin)))
        if let id = editingFolderId, let index = list.index(of: RailHeaderModel.key(folderId: id)),
           !indices.contains(index) {
            indices.append(index)
            indices.sort()
        }
        let wanted = indices.map { (index: $0, key: displayedKey(at: $0)) }
        let wantedKeys = Set(wanted.map(\.key))

        for (token, row) in liveRows where !wantedKeys.contains(token) && token != draggingId {
            row.removeFromSuperview()
            spareRows.append(row)
            liveRows[token] = nil
        }
        for (key, header) in liveHeaders where !wantedKeys.contains(key) {
            header.removeRenameField()
            header.removeFromSuperview()
            spareHeaders.append(header)
            liveHeaders[key] = nil
        }
        if let hintView, !wantedKeys.contains("hint") { hintView.removeFromSuperview() }

        var inserted = false
        for (index, key) in wanted {
            let top = CGFloat(list.spans[index].top)
            switch list.entries[index] {
            case .row:
                // The dragged row's own slot stays empty: the row follows the cursor.
                guard key != draggingId, let model = list.row(key) else { continue }
                let row: RailConnectionRow
                if let live = liveRows[key] {
                    row = live
                    if reconfigure { configureRow(row, model, t: t, width: w) }
                } else {
                    row = spareRows.popLast() ?? makeRow()
                    configureRow(row, model, t: t, width: w)
                    liveRows[key] = row
                    insert(row, into: doc)
                    inserted = true
                }
                row.frame.origin = NSPoint(x: 0, y: top)
            case let .header(model):
                let header: RailSectionHeader
                if let live = liveHeaders[key] {
                    header = live
                    if reconfigure { configureHeader(header, model, t: t, width: w) }
                } else {
                    header = spareHeaders.popLast() ?? makeHeader()
                    configureHeader(header, model, t: t, width: w)
                    liveHeaders[key] = header
                    insert(header, into: doc)
                    inserted = true
                }
                header.frame.origin = NSPoint(x: 0, y: top)
            case .hint:
                guard let hintView else { continue }
                if hintView.superview == nil { insert(hintView, into: doc); inserted = true }
                hintView.frame.origin.y = top
            }
        }
        if inserted || reconfigure { keepDocumentOrder(doc) }
    }

    /// The key of the row or header that entry `index` shows. While a row is dragged, the slots of its
    /// section show its rows in the drag's live order.
    private func displayedKey(at index: Int) -> String {
        guard draggingId != nil, let section = dragSection else { return list.keys[index] }
        let slot = index - section.firstEntryIndex
        guard slot >= 0, slot < dragOrder.count else { return list.keys[index] }
        return dragOrder[slot]
    }

    /// Add a view to the document: under the dragged row while one is dragged, so it stays on top.
    private func insert(_ view: NSView, into doc: NSView) {
        if let token = draggingId, let dragged = liveRows[token], dragged.superview === doc {
            doc.addSubview(view, positioned: .below, relativeTo: dragged)
        } else {
            doc.addSubview(view)
        }
    }

    /// Keep the document's subviews in top-to-bottom order — the order accessibility reads them in —
    /// as reused views come and go. Not while a row is dragged: it stays on top until it drops.
    private func keepDocumentOrder(_ doc: NSView) {
        guard draggingId == nil else { return }
        let tops = doc.subviews.map(\.frame.minY)
        guard zip(tops, tops.dropFirst()).contains(where: { $0 > $1 }) else { return }
        doc.sortSubviews({ a, b, _ in
            a.frame.minY < b.frame.minY ? .orderedAscending : (a.frame.minY > b.frame.minY ? .orderedDescending : .orderedSame)
        }, context: nil)
    }

    private func configureRow(_ row: RailConnectionRow, _ model: RailRowModel, t: Theme, width: CGFloat) {
        row.configure(model, selected: model.connection.id == store.selectedConnId, theme: t, width: width)
    }

    private func configureHeader(_ header: RailSectionHeader, _ model: RailHeaderModel, t: Theme, width: CGFloat) {
        header.configure(model, theme: t, width: width, highlight: model.key == dragHighlightedKey ? t.accentbg : nil)
        if case let .folder(id, name, _) = model.kind, id == editingFolderId {
            if header.renameField == nil { header.showRenameField(folderRenameEditor(name, t: t)) }
        } else if header.renameField != nil {
            header.removeRenameField()
        }
    }

    private func makeRow() -> RailConnectionRow {
        let row = RailConnectionRow(images: images)
        row.onPress = { [weak self] row, event in self?.rowMouseDown(row, event: event) }
        row.onDrag = { [weak self] _, event in self?.rowMouseDragged(event: event) }
        row.onRelease = { [weak self] _, _ in self?.rowMouseUp() }
        row.onToggleFavorite = { [weak self] row in
            if let id = row.model?.connection.id { self?.onToggleFavorite?(id) }
        }
        row.menuProvider = { [weak self] row in
            guard let model = row.model else { return nil }
            return self?.connectionMenu(model.connection, currentFolderId: model.folderId)
        }
        return row
    }

    private func makeHeader() -> RailSectionHeader {
        let header = RailSectionHeader(frame: .zero)
        header.onClick = { [weak self] header in
            if let id = header.model?.folderId { self?.handleFolderClick(id) }
        }
        header.menuProvider = { [weak self] header in
            guard let id = header.model?.folderId else { return nil }
            return self?.folderMenu(folderId: id)
        }
        return header
    }

    /// Restyle the rows of the previously and the newly selected connection in place: the hover fill
    /// and, on an uncolored row, the accent bar. Rows built later read the selection as they're
    /// configured.
    private func restyleSelection() {
        let selected = store.selectedConnId
        guard selected != renderedSelectedId else { return }
        for row in liveRows.values {
            guard let id = row.model?.connection.id, id == selected || id == renderedSelectedId else { continue }
            row.setSelected(id == selected)
        }
        renderedSelectedId = selected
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
    private func rowMouseDown(_ row: RailConnectionRow, event: NSEvent) {
        rowDownToken = row.model?.token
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
    private func rowMouseUp() {
        if rowDragging {
            endDrag()
        } else if let token = rowDownToken, let id = list.row(token)?.connection.id {
            handleRowClick(id)
        }
        rowDownToken = nil
        rowDragging = false
    }

    private func beginDrag(_ token: String, event: NSEvent) {
        guard let doc = listDoc, let row = liveRows[token], let model = list.row(token),
              let section = list.sections[model.sectionTag] else { return }
        draggingId = token
        dragSection = section
        dragSlots = RailDragSlots(sectionTop: Double(section.top), rowHeight: Double(rowHeight),
                                  count: section.tokens.count)
        dragOrder = section.tokens
        dragTargetActive = false
        dragTargetFolderId = nil
        let p = doc.convert(event.locationInWindow, from: nil)
        dragGrabDY = p.y - row.frame.origin.y
        doc.addSubview(row)                 // raise above siblings
        row.setPickedUp(true)               // show the row as "picked up"
    }

    private func updateDrag(event: NSEvent) {
        guard let token = draggingId, let doc = listDoc, let row = liveRows[token],
              let section = dragSection, let slots = dragSlots else { return }
        let p = doc.convert(event.locationInWindow, from: nil)

        if section.reorderOnly || slots.contains(Double(p.y)) {
            // Reorder within the section (#79): clamp the row to the section's slots; the other rows
            // reflow into the live order below.
            clearDropHighlight()
            guard let from = dragOrder.firstIndex(of: token) else { return }
            let newTop = CGFloat(slots.clampedTop(Double(p.y - dragGrabDY)))
            row.frame.origin.y = newTop
            let target = slots.slot(forRowTop: Double(newTop))
            if target != from { dragOrder.insert(dragOrder.remove(at: from), at: target) }
        } else {
            // Outside the origin section: the row follows the cursor and we hunt for a drop band on
            // another folder / Ungrouped section to move into.
            row.frame.origin.y = p.y - dragGrabDY
            if let band = list.dropBands.first(where: { $0.top <= p.y && p.y < $0.bottom && $0.folderId != section.folderId }) {
                if !dragTargetActive || dragTargetFolderId != band.folderId {
                    clearDropHighlight()
                    dragTargetActive = true
                    dragTargetFolderId = band.folderId
                    dragHighlightedKey = band.headerKey
                    liveHeaders[band.headerKey]?.setDropHighlight(store.theme.accentbg)
                }
            } else {
                clearDropHighlight()
            }
        }
        // Settle the section's other rows into their live-order slots (and build any that scrolled in).
        materializeList(reconfigure: false)
    }

    private func endDrag() {
        guard let token = draggingId else { return }
        draggingId = nil
        let section = dragSection
        // Snapshot the drop target *before* clearing the highlight — `clearDropHighlight` resets
        // `dragTargetActive`, so reading it after would always miss the move.
        let movedToFolder = dragTargetActive
        let targetFolderId = dragTargetFolderId
        let order = dragOrder
        clearDropHighlight()
        dragTargetFolderId = nil
        dragSection = nil
        dragSlots = nil
        dragOrder = []
        liveRows[token]?.setPickedUp(false)
        // A move across folders wins when the drop landed on another section's band; otherwise it's
        // a within-section reorder (a single element shifting slots). Either way the App layer
        // persists and the resulting store update triggers the settling rebuild; a no-op just settles.
        if movedToFolder, let connId = list.row(token)?.connection.id {
            onMoveConnection?(connId, targetFolderId)
        } else if let section, let from = section.tokens.firstIndex(of: token),
                  let to = order.firstIndex(of: token), from != to {
            onReorder?(section.connectionIds.compactMap(UUID.init(uuidString:)), from, to)
        } else {
            reloadList(scrollToTop: false)
        }
    }

    private func clearDropHighlight() {
        if let key = dragHighlightedKey { liveHeaders[key]?.setDropHighlight(nil) }
        dragHighlightedKey = nil
        dragTargetActive = false
    }
}

extension ConnectionRailView: NSTextFieldDelegate {
    /// Live-filter the list as the user types. Updates only the rail-local query and the list —
    /// never `store.notify()` — so the field keeps focus while the list below it changes.
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === searchField else { return }
        searchQuery = field.stringValue
        reloadList(scrollToTop: true)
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
        reloadList(scrollToTop: true)
        return true
    }

    /// Clicking away (focus loss) commits a folder rename. Guarded by `editingFolderId` so the
    /// commit-then-rebuild that clears the field can't re-enter. Mirrors `TerminalContainerView`.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard editingFolderId != nil, (obj.object as? NSTextField) === folderEditField else { return }
        commitFolderRename()
    }
}
