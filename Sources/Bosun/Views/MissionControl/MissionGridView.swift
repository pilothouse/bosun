import AppKit
import Domain

/// The area Mission Control's tiles live in. It never scrolls: the grid shows one page that exactly
/// fills it (see `MissionPagePolicy`), so live terminals are never composited inside a scroll view and
/// a scroll over a tile always means that terminal's scrollback.
final class MissionGridView: FlippedView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }
}

/// An empty grid slot: a dashed outline with "+ New session" — clicking opens a local terminal tab,
/// which lands in this slot (new tabs append to the end).
final class MissionEmptySlotView: FlippedView {
    var onClick: (() -> Void)?
    private let text = label("+  New session", mono(10.5, .semibold), .gray, align: .center)
    /// The outline is a shape layer and the hover/drop fill the layer's background (#159): drawing
    /// them in `draw(_:)` gave every slot a tile-sized bitmap, redrawn on every resize.
    private let outline = DashedOutlineView(color: .gray, lineWidth: 1, cornerRadius: z(8), dash: [5, 4])
    private var themeKey = ""
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(outline)
        addSubview(text)
        restyle()
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }

    private var theme = Theme.operatorTheme

    /// Only the first empty slot carries the "+ New session" label; the rest stay quiet outlines so a
    /// mostly-empty page doesn't repeat the same call to action.
    var showsLabel = true { didSet { text.isHidden = !showsLabel } }

    /// Outlines the slot as the place a dragged tile would land (#111).
    var isDropTarget = false { didSet { if oldValue != isDropTarget { restyle() } } }

    func apply(theme t: Theme) {
        guard t.key != themeKey else { return }
        themeKey = t.key
        theme = t
        text.textColor = t.txt4
        restyle()
    }

    /// The fill (hover or drop target) and the outline's line for the current state and theme.
    private func restyle() {
        let fill: NSColor? = isDropTarget ? theme.accentbg : (hovering ? theme.hover : nil)
        layer?.backgroundColor = fill?.cgColor
        outline.setStroke(isDropTarget ? theme.accent : theme.line2, lineWidth: isDropTarget ? 2 : 1)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = z(8)
        // Half a point in, so a 1-point line runs where the drawn outline did (on a rect inset by 1).
        outline.cornerRadius = z(8) + 0.5
        outline.frame = bounds.insetBy(dx: 0.5, dy: 0.5)
        text.font = mono(10.5, .semibold)
        text.sizeToFit()
        text.frame = NSRect(x: 0, y: (bounds.height - text.frame.height) / 2, width: bounds.width, height: text.frame.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; restyle() }
    override func mouseExited(with event: NSEvent) { hovering = false; restyle() }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// Focus mode's side list: one compact card per visible session — status, title, linked item, and a
/// × to close it. The hero stays in the list at its position with a selected look, so the list always
/// shows which session is open (#110). A click makes that session the hero. Cards carry no live
/// terminal, so switching the hero resizes one surface instead of reflowing every session. Styled like
/// the Owners demo's sidebar: a letter-spaced heading and bordered cards on the panel.
///
/// Cards are kept per session (#154): a title tick rewrites one card's title in place, a card whose
/// state, link, color or selection changed is rebuilt alone, and a working card's ring keeps turning.
final class MissionFocusCardsView: FlippedView {
    var onFocus: ((UUID) -> Void)?
    /// The card's × (#110): close that session. The owner confirms first.
    var onClose: ((UUID) -> Void)?
    /// Whether the cards' rings may turn (#155).
    var animates = true {
        didSet { if animates != oldValue { setSpinners(in: list.doc, running: animates) } }
    }
    private let list = MissionListView()
    private let edge = BoxView()
    private var head = label("", mono(10.5, .semibold), .gray)

    /// What every card's look depends on; a change rebuilds them all.
    private struct Look: Equatable {
        let themeKey: String
        let scale: CGFloat
        let width: CGFloat
        let highlightActivity: Bool
        let highlightAttention: Bool
    }

    /// What one card shows besides its title.
    private struct CardSpec: Equatable {
        let activity: MissionTileActivity
        let link: String?
        let color: ConnectionColor?
        let selected: Bool
    }

    private var look: Look?
    private var headCount = -1
    private var cardViews: [UUID: (spec: CardSpec, view: ClickRow, title: NSTextField)] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(head)
        addSubview(list)
        addSubview(edge)
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }

    func update(snap: MissionSnapshot, hero: UUID?, theme t: Theme) {
        let rows = MissionFocusList.rows(visible: snap.visible, hero: hero?.uuidString)
        let nextLook = Look(themeKey: t.key, scale: uiScale, width: bounds.width,
                            highlightActivity: snap.highlightActivity, highlightAttention: snap.highlightAttention)
        if nextLook != look {
            look = nextLook
            cardViews.values.forEach { $0.view.removeFromSuperview() }
            cardViews = [:]
            headCount = -1
            layer?.backgroundColor = t.panel.cgColor
            edge.style(bg: t.line)
        }
        edge.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
        // The heading's text is what the GUI scripts read: keep "SESSIONS · N".
        if rows.count != headCount {
            headCount = rows.count
            head.removeFromSuperview()
            head = trackedLabel("SESSIONS · \(rows.count)", mono(10.5, .semibold), t.txt2, kern: z(0.84))
            head.frame = NSRect(x: z(14), y: z(12), width: bounds.width - z(28), height: z(15))
            addSubview(head)
        }
        let top = z(36)
        let listFrame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        if list.frame != listFrame { list.frame = listFrame }
        let cardH = z(46), gap = z(5)
        list.resize(contentHeight: CGFloat(rows.count) * (cardH + gap) + z(8))

        var next: [UUID: (spec: CardSpec, view: ClickRow, title: NSTextField)] = [:]
        for (i, row) in rows.enumerated() {
            guard let id = UUID(uuidString: row.tile.id) else { continue }
            let spec = CardSpec(activity: row.tile.activity, link: snap.links[id], color: snap.colors[id],
                                selected: row.selected)
            var card = cardViews[id]
            if let old = card, old.spec != spec {
                old.view.removeFromSuperview()
                card = nil
            }
            if card == nil {
                let made = makeCard(row, id: id, snap: snap, size: NSSize(width: bounds.width - z(16), height: cardH),
                                    theme: t)
                card = (spec, made.card, made.title)
            }
            guard let card else { continue }
            if card.title.stringValue != row.tile.title { card.title.stringValue = row.tile.title }
            let origin = NSPoint(x: z(8), y: CGFloat(i) * (cardH + gap))
            if card.view.frame.origin != origin { card.view.setFrameOrigin(origin) }
            if card.view.superview !== list.doc { list.doc.addSubview(card.view) }
            next[id] = card
        }
        for (id, old) in cardViews where next[id] == nil { old.view.removeFromSuperview() }
        cardViews = next
    }

    /// One session card (the demo's `.card`): status mark, title, the state and linked item, and ×. Its
    /// title and meta labels sit 22pt in (title 7pt down, meta 25pt) — focuslist-verify.sh and
    /// needsyou-verify.sh find the card's edges from them (MC_CARD_* in scripts/lib/ax.sh).
    private func makeCard(_ row: MissionFocusRow, id: UUID, snap: MissionSnapshot, size: NSSize,
                          theme t: Theme) -> (card: ClickRow, title: NSTextField) {
        let tile = row.tile
        // The hero's card is "selected": accent tint and outline, like the tile focus ring (#110).
        let card = ClickRow(bg: row.selected ? t.accentbg2 : t.card, radius: z(7))
        card.hoverColor = row.selected ? t.accentbg2 : t.hover
        card.frame = NSRect(origin: .zero, size: size)
        card.layer?.masksToBounds = true
        // The selected outline wins; a waiting session's card gets the amber outline under Highlight
        // "needs you" (#112); otherwise the demo's quiet card border.
        if row.selected {
            card.layer?.borderWidth = 1.5
            card.layer?.borderColor = t.accent.cgColor
        } else if snap.highlightAttention, tile.activity == .attention {
            card.layer?.borderWidth = 1.5
            card.layer?.borderColor = Status.yellow.cgColor
        } else {
            card.layer?.borderWidth = 1
            card.layer?.borderColor = t.cardbr.cgColor
        }
        // A colored connection's card gets the rail's solid leading stripe (#102), clipped to the card's
        // rounded corners. The status mark keeps its own meaning.
        if let color = snap.colors[id] {
            let stripe = BoxView(bg: t.swatch(color))
            stripe.frame = NSRect(x: 0, y: 0, width: z(3), height: size.height)
            card.addSubview(stripe)
        }
        let mark = statusMark(tile.activity, highlight: snap.highlightActivity, theme: t)
        mark.frame.origin = NSPoint(x: z(9), y: z(11))
        card.addSubview(mark)
        // Close (×) at the trailing edge; it takes its own click, so it never also picks the card.
        let closeSize = z(20)
        let close = ClickRow(radius: z(4))
        close.hoverColor = t.hover
        close.toolTip = "Close session"
        close.frame = NSRect(x: size.width - z(6) - closeSize, y: ((size.height - closeSize) / 2).rounded(),
                             width: closeSize, height: closeSize)
        let glyph = label("×", sys(14), row.selected ? t.txt2 : t.txt4, align: .center)
        glyph.sizeToFit()
        glyph.frame = NSRect(x: 0, y: ((closeSize - glyph.frame.height) / 2).rounded(), width: closeSize,
                             height: glyph.frame.height)
        close.addSubview(glyph)
        close.onClick = { [weak self] in self?.onClose?(id) }
        card.addSubview(close)
        let textW = close.frame.minX - z(4) - z(22)
        let name = label(tile.title, mono(12, .semibold), t.txt)
        name.frame = NSRect(x: z(22), y: z(7), width: textW, height: z(16))
        card.addSubview(name)
        // Meta text on the selected card steps up from txt4 to txt2: on the accent tint txt4 falls to
        // ~2:1 and txt3 to 3.5:1 (nord); txt2 keeps ≥ 6:1 in every theme.
        let meta = label([stateWord(tile.activity), snap.links[id].map { "→ \($0)" }].compactMap { $0 }
                            .joined(separator: "   "),
                         mono(10.5), row.selected ? t.txt2 : t.txt4)
        meta.frame = NSRect(x: z(22), y: z(25), width: textW, height: z(14))
        card.addSubview(meta)
        // The hero is already open: its card only shows where you are.
        if !row.selected { card.onClick = { [weak self] in self?.onFocus?(id) } }
        return (card, name)
    }

    /// The card's 8pt status mark, as in a tile header: the ring while working, a dot otherwise. With
    /// "Highlight activity" on (#103), green means "finished, not yet seen" only, so quiet goes gray.
    private func statusMark(_ activity: MissionTileActivity, highlight: Bool, theme t: Theme) -> NSView {
        let size = z(8)
        switch activity {
        case .working: return RingSpinnerView(size: size, lineWidth: z(1.5), color: t.txt3, running: animates)
        case .attention: return Dot(t.swatch(.yellow), size)
        case .done: return Dot(Status.green, size)
        case .idle: return Dot(highlight ? Status.dim : t.swatch(.green), size)
        }
    }

    /// The word the meta line starts with; needsyou-verify.sh looks for "needs you".
    private func stateWord(_ activity: MissionTileActivity) -> String {
        switch activity {
        case .attention: return "needs you"
        case .working: return "working"
        case .done: return "done"
        case .idle: return "idle"
        }
    }
}
