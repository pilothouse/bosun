import AppKit
import Domain

/// Mission Control's Owners sidebar (the demo's `.side`): "OWNERS · N" with its hint, the filter chips,
/// the owners > repos > cards list with the selected card's detail, and a footer saying how fresh the
/// list is. It renders an `OwnersSidebarModel` and rebuilds only when that, its size or the theme
/// change. ↑ / ↓ move the selection while it has the keyboard, Return focuses the item's session, Esc
/// hands the keyboard back to the tiles. Selection itself lives in `MissionControlView`.
final class OwnersSidebarView: FlippedView {
    /// A ghost or a related row on the board was picked, or ↑ / ↓ moved to an item.
    var onSelect: ((String) -> Void)?
    /// A card was clicked (clicking the selected card again lets it go).
    var onClickCard: ((String) -> Void)?
    var onFilter: ((OwnersFilter) -> Void)?
    /// Fold or unfold an owner (lowercased login).
    var onToggleOwner: ((String) -> Void)?
    /// Return: focus the selected item's session.
    var onActivate: (() -> Void)?
    /// Esc: give the keyboard back to the active tile.
    var onEscape: (() -> Void)?
    var onFocusSession: ((UUID) -> Void)?
    var onPin: (() -> Void)?
    var onOpenOnGitHub: ((String) -> Void)?
    /// Blocker edits from the detail, as (blocker key, target key): the ×, "Add blocker", and the
    /// popup's pick (kept across rebuilds by the owner).
    var onRemoveBlocker: ((String, String) -> Void)?
    var onAddBlocker: ((String, String) -> Void)?
    var onChooseBlocker: ((String, String) -> Void)?

    private struct Built: Equatable {
        let model: OwnersSidebarModel
        let size: NSSize
        let themeKey: String
        let scale: CGFloat
    }

    private let list = MissionListView()
    private var built: Built?
    private var model = OwnersSidebarModel.empty
    /// Each card's frame in the list document, to scroll a newly selected one into view.
    private var cardFrames: [String: NSRect] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(list)
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }

    override var acceptsFirstResponder: Bool { true }

    /// Show `model`; scroll the card `reveal` into view (a selection made from a tile or the keyboard).
    func update(_ model: OwnersSidebarModel, theme t: Theme, reveal: String?) {
        let next = Built(model: model, size: bounds.size, themeKey: t.key, scale: uiScale)
        if next != built {
            built = next
            self.model = model
            rebuild(theme: t)
        }
        if let reveal, let frame = cardFrames[reveal] {
            list.doc.scrollToVisible(frame.insetBy(dx: 0, dy: -z(24)))
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: moveSelection(1)                  // ↓
        case 126: moveSelection(-1)                 // ↑
        case 36, 76: onActivate?()                  // Return, Enter
        case 53: onEscape?()                        // Esc
        default: super.keyDown(with: event)
        }
    }

    private func moveSelection(_ delta: Int) {
        let keys = model.cardKeys
        guard !keys.isEmpty else { return }
        let current = model.selectedKey.flatMap(keys.firstIndex(of:))
        let next = current.map { max(0, min(keys.count - 1, $0 + delta)) } ?? (delta > 0 ? 0 : keys.count - 1)
        onSelect?(keys[next])
    }

    /// A click anywhere in the sidebar gives it the keyboard, so ↑ / ↓ work straight after.
    private func takeKeyboard() { window?.makeFirstResponder(self) }

    // MARK: Build

    private func rebuild(theme t: Theme) {
        subviews.filter { $0 !== list }.forEach { $0.removeFromSuperview() }
        layer?.backgroundColor = t.panel.cgColor
        let w = bounds.width
        let edge = BoxView(bg: t.line)
        edge.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)

        // Header: "OWNERS · N" and the hint (`.side-head`, padding 12/14/8).
        let title = trackedLabel("OWNERS", mono(10.5, .semibold), t.txt2, kern: z(0.84))
        title.sizeToFit()
        title.frame.origin = NSPoint(x: z(14), y: z(12))
        addSubview(title)
        let count = trackedLabel("· \(model.ownerCount)", mono(10.5, .semibold), t.txt4, kern: z(0.21))
        count.sizeToFit()
        count.frame.origin = NSPoint(x: title.frame.maxX + z(2), y: z(12))
        addSubview(count)
        let hint = label("Select an item to highlight its sessions", sys(11.5), t.txt4)
        hint.frame = NSRect(x: z(14), y: title.frame.maxY + z(2), width: w - z(28), height: z(16))
        addSubview(hint)

        let chipsBottom = layoutChips(top: hint.frame.maxY + z(8), width: w, theme: t)
        let divider = BoxView(bg: t.line)
        divider.frame = NSRect(x: 0, y: chipsBottom, width: w, height: 1)
        addSubview(divider)

        let footer = makeFooter(width: w, theme: t)
        footer.frame.origin = NSPoint(x: 0, y: bounds.height - footer.frame.height)
        addSubview(footer)

        let top = chipsBottom + 1
        list.frame = NSRect(x: 0, y: top, width: w, height: max(0, footer.frame.minY - top))
        fillList(width: w, theme: t)
        addSubview(edge)
    }

    /// The filter chips (`.chip`), wrapping onto a second line when narrow. Label and count are
    /// separate labels so the bar's "All N" filter stays the only label reading "All N".
    private func layoutChips(top: CGFloat, width w: CGFloat, theme t: Theme) -> CGFloat {
        let h = z(24), gap = z(4)
        var x = z(12), y = top
        for chip in model.chips {
            let view = chipView(chip, height: h, theme: t)
            if x + view.frame.width > w - z(12), x > z(12) {
                x = z(12)
                y += h + gap
            }
            view.frame.origin = NSPoint(x: x, y: y)
            addSubview(view)
            x += view.frame.width + gap
        }
        return y + h + z(10)
    }

    private func chipView(_ chip: OwnersChipSpec, height h: CGFloat, theme t: Theme) -> ClickRow {
        let labelFont = sys(11.5), countFont = mono(10.5, .medium)
        let text = chip.filter.label
        // "Your move" reads amber until it is the chip that's on (then accent, like every active chip).
        let ink = chip.active ? t.accent : chip.filter == .yourMove ? t.swatch(.yellow) : t.txt2
        let textW = ceil((text as NSString).size(withAttributes: [.font: labelFont]).width)
        let countW = ceil(("\(chip.count)" as NSString).size(withAttributes: [.font: countFont]).width)
        let w = z(6) + textW + z(4) + countW + z(6) + 2
        let view = ClickRow(bg: chip.active ? t.accentbg2 : nil, radius: z(6))
        view.hoverColor = chip.active ? t.accentbg2 : t.hover
        view.frame = NSRect(x: 0, y: 0, width: w, height: h)
        if !chip.active {
            view.layer?.borderWidth = 1
            view.layer?.borderColor = t.cardbr.cgColor
        }
        // Text starts after the 1pt border and 6pt padding; a label's frame sits 2pt left of its text.
        let textX = 1 + z(6)
        let name = label(text, labelFont, ink)
        name.sizeToFit()
        name.frame = NSRect(x: textX - 2, y: ((h - name.frame.height) / 2).rounded(), width: textW + 5,
                            height: name.frame.height)
        view.addSubview(name)
        let number = label("\(chip.count)", countFont, chip.active ? t.accent : t.txt4)
        number.sizeToFit()
        number.frame = NSRect(x: textX + textW + z(4) - 2, y: ((h - number.frame.height) / 2).rounded() + z(1),
                              width: countW + 5, height: number.frame.height)
        view.addSubview(number)
        view.onClick = { [weak self] in
            self?.takeKeyboard()
            self?.onFilter?(chip.filter)
        }
        return view
    }

    /// The footer (`.side-foot`): the keyboard hint, then when the list was updated or why it wasn't.
    private func makeFooter(width w: CGFloat, theme t: Theme) -> FlippedView {
        let footer = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: 0))
        let line = BoxView(bg: t.line)
        line.frame = NSRect(x: 0, y: 0, width: w, height: 1)
        footer.addSubview(line)
        var y = z(8)
        for entry in model.footer {
            let l = label(entry.text, sys(11), entry.isError ? t.swatch(.red) : t.txt4, lines: 0)
            l.preferredMaxLayoutWidth = w - z(28)
            l.frame = NSRect(x: z(14), y: y, width: w - z(28), height: ceil(l.fittingSize.height))
            footer.addSubview(l)
            y = l.frame.maxY + z(2)
        }
        footer.frame.size.height = y + z(6)
        return footer
    }

    // MARK: List

    /// Lay the rows out top to bottom (the demo's paddings and gaps), with each fold's left line.
    private func fillList(width w: CGFloat, theme t: Theme) {
        cardFrames = [:]
        let rows: [OwnersListRow]
        switch model.body {
        case .message(let text):
            list.reset(contentHeight: 0)
            let l = label(text, sys(12.5), t.txt3, lines: 0)
            l.preferredMaxLayoutWidth = w - z(32)
            l.frame = NSRect(x: z(16), y: z(16), width: w - z(32), height: ceil(l.fittingSize.height))
            list.doc.addSubview(l)
            return
        case .rows(let r):
            rows = r
        }
        let views = rows.map { row in rowView(row, width: w, theme: t) }
        let contentH = views.reduce(z(6)) { $0 + $1.gap + $1.view.frame.height } + z(16)
        list.reset(contentHeight: contentH)
        var y = z(6)
        var openDepth = 0
        var previousBottom = y
        for (row, item) in zip(rows, views) {
            y += item.gap
            item.view.frame.origin = NSPoint(x: item.x, y: y)
            list.doc.addSubview(item.view)
            if case .card(let card) = row { cardFrames[card.key] = item.view.frame }
            let bottom = y + item.view.frame.height
            // A fold is a left line beside everything nested under its host (the demo's `.fold`): it
            // starts at the fold's first row and runs on through the gaps, one segment per row so the
            // translucent line never doubles up.
            if item.depth > 0 {
                for level in 1...item.depth {
                    let start = level <= openDepth ? previousBottom : y
                    let line = BoxView(bg: t.line2)
                    line.frame = NSRect(x: foldLineX(level), y: start, width: 1, height: bottom - start)
                    list.doc.addSubview(line)
                }
            }
            openDepth = item.depth
            previousBottom = bottom
            y = bottom
        }
    }

    /// The list's padding is 8pt; a repo group indents its rows 20pt; each fold 20pt more (9pt margin,
    /// the 1pt line, 10pt padding), its line 9pt into the step.
    private func indent(_ depth: Int) -> CGFloat { z(8) + z(20) + CGFloat(depth) * z(20) }
    private func foldLineX(_ level: Int) -> CGFloat { indent(level - 1) + z(9) }

    /// One row's view, where it goes, the space above it, and its fold depth (owner and group rows: 0).
    private func rowView(_ row: OwnersListRow, width w: CGFloat,
                         theme t: Theme) -> (view: NSView, x: CGFloat, gap: CGFloat, depth: Int) {
        switch row {
        case .owner(let spec):
            let view = ownersOwnerRow(spec, width: w - z(16), theme: t) { [weak self] in
                self?.takeKeyboard()
                self?.onToggleOwner?(spec.owner)
            }
            guard !spec.isFirst else { return (view, z(8), 0, 0) }
            // Owners after the first sit under a divider: 6pt, the line, 6pt.
            let wrap = FlippedView(frame: NSRect(x: 0, y: 0, width: w - z(16), height: view.frame.height + z(7)))
            let divider = BoxView(bg: t.line)
            divider.frame = NSRect(x: 0, y: 0, width: wrap.frame.width, height: 1)
            wrap.addSubview(divider)
            view.frame.origin.y = z(7)
            wrap.addSubview(view)
            return (wrap, z(8), z(6), 0)
        case .group(let spec):
            return (ownersGroupLabel(spec, width: w - indent(0) - z(8), theme: t), indent(0), z(4), 0)
        case .card(let spec):
            let width = w - indent(spec.depth) - z(8)
            let view = ownersCardView(spec, width: width, theme: t) { [weak self] in
                self?.takeKeyboard()
                self?.onClickCard?(spec.key)
            }
            return (view, indent(spec.depth), z(5), spec.depth)
        case .ghost(let spec):
            let view = ownersGhostRow(spec, theme: t) { [weak self] in
                self?.takeKeyboard()
                self?.onSelect?(spec.key)
            }
            return (view, indent(0) + z(2), z(5), 0)
        case .detail(let spec):
            let actions = OwnersDetailActions(
                select: { [weak self] key in self?.onSelect?(key) },
                openOnGitHub: { [weak self] key in self?.onOpenOnGitHub?(key) },
                focusSession: { [weak self] id in self?.onFocusSession?(id) },
                pin: { [weak self] in self?.onPin?() },
                removeBlocker: { [weak self] blocker, target in self?.onRemoveBlocker?(blocker, target) },
                addBlocker: { [weak self] blocker, target in self?.onAddBlocker?(blocker, target) },
                chooseBlocker: { [weak self] blocker, target in self?.onChooseBlocker?(blocker, target) })
            let panel = OwnersDetailPanel(spec, width: w - indent(spec.depth) - z(8), theme: t, actions: actions)
            return (panel, indent(spec.depth), z(5), spec.depth)
        }
    }
}
