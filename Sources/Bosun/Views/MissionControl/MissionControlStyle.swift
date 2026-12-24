import AppKit
import Domain

// Small building blocks shared by the Mission Control regions (bar, tiles, tracker, board, focus cards).
// Each returns a sized view; callers position it.

extension Item {
    /// The item's Mission Control key, `owner/name#number` — what session links and tracker
    /// selection are keyed by.
    var missionKey: String { MissionItemRef(repo: repo, number: number).key }
}

/// A clickable toggle pill whose label and active state update in place, so the bar never rebuilds.
final class MissionPill: FlippedView {
    /// How the pill is drawn. `compact` is the original small pill, which the reconnect overlay keeps in
    /// both layouts; `bar` is a filter / pager / options button in the Mission Control bar (the demo's
    /// `.sf button`); `segment` is a button inside the bar's Grid · Focus control (`.seg button`).
    enum Style {
        case compact, bar, segment

        var font: NSFont {
            switch self {
            case .compact: return mono(9.5, .semibold)
            case .bar, .segment: return mono(11.5, .medium)
            }
        }
        /// Horizontal padding on each side of the label (unscaled).
        var padding: CGFloat {
            switch self {
            case .compact: return 7
            case .bar: return 8
            case .segment: return 9
            }
        }
        var radius: CGFloat { self == .bar ? 6 : 5 }
    }

    var onClick: (() -> Void)?
    let style: Style
    private let text: NSTextField
    private(set) var title = ""
    private var base: NSColor?
    private var hover: NSColor?
    private var tracking: NSTrackingArea?

    init(style: Style = .compact) {
        self.style = style
        text = label("", style.font, .white, align: .center)
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(text)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Set the label and state; returns the width the pill wants.
    @discardableResult
    func update(title: String, active: Bool, theme t: Theme) -> CGFloat {
        let font = style.font
        if title != self.title {
            self.title = title
            text.stringValue = title
        }
        text.font = font
        text.textColor = active ? t.accent : t.txt3
        base = active ? t.accentbg2 : nil
        hover = active ? t.accentbg2 : t.hover
        layer?.backgroundColor = base?.cgColor
        layer?.cornerRadius = z(style.radius)
        needsLayout = true
        return fitW(title, font) + z(style.padding * 2)
    }

    /// Recolor the label (e.g. the "Needs you" filter is amber unless it is the active filter).
    func tint(_ color: NSColor) { text.textColor = color }

    override func layout() {
        super.layout()
        text.sizeToFit()
        text.frame = NSRect(x: 0, y: (bounds.height - text.frame.height) / 2, width: bounds.width,
                            height: text.frame.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = hover?.cgColor }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = base?.cgColor }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// The "working" mark in a tile header (the demo's `.sdot.working`): a thin ring with its right
/// quarter open, turning once a second. It stands still while Reduce Motion is on, while `running` is
/// off (the window isn't seen, #155), and while it or an ancestor is
/// hidden (an off-page tile, the classic layout). The turn is capped at 24 fps: an 8pt ring reads as
/// turning just as well, and the window server composites a third of the frames.
final class RingSpinnerView: NSView {
    private let ring = CAShapeLayer()
    private static let spinKey = "spin"
    static let frameRate = CAFrameRateRange(minimum: 12, maximum: 24, preferred: 24)

    /// Whether the ring may turn; the owner turns it off while nobody can see it move.
    var running: Bool {
        didSet { if running != oldValue { spin() } }
    }

    init(size: CGFloat, lineWidth: CGFloat, color: NSColor, running: Bool = true) {
        self.running = running
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        ring.fillColor = nil
        ring.strokeColor = color.cgColor
        ring.lineWidth = lineWidth
        layer?.addSublayer(ring)
        shapeRing()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        shapeRing()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ring.contentsScale = window?.backingScaleFactor ?? 2
        spin()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        ring.contentsScale = window?.backingScaleFactor ?? 2
    }

    /// Also sent when an ancestor is hidden or shown.
    override func viewDidHide() {
        super.viewDidHide()
        spin()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        spin()
    }

    /// A 270° arc: the demo draws the ring as a circle border with a transparent right border, which
    /// leaves out the quarter between -45° and 45°.
    private func shapeRing() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // a standalone layer would animate the change
        defer { CATransaction.commit() }
        ring.frame = bounds
        let radius = max(0, (min(bounds.width, bounds.height) - ring.lineWidth) / 2)
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: radius,
                    startAngle: .pi / 4, endAngle: 2 * .pi - .pi / 4, clockwise: false)
        ring.path = path
    }

    /// (Re)start the turn when the ring can be seen turning, stop it otherwise. The turn is phase-locked
    /// to the clock: a ring made anew (a rebuilt header) or resumed picks up where a ring would be
    /// rather than jumping back to 0.
    private func spin() {
        ring.removeAnimation(forKey: Self.spinKey)
        guard window != nil, running, !isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let period: CFTimeInterval = 1
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * CGFloat.pi
        turn.duration = period
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        turn.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: period)
        turn.preferredFrameRateRange = Self.frameRate
        ring.add(turn, forKey: Self.spinKey)
    }
}

/// Turn every `RingSpinnerView` under `root` on or off — for a region whose rows each may carry one.
func setSpinners(in root: NSView, running: Bool) {
    for view in root.subviews {
        if let spinner = view as? RingSpinnerView {
            spinner.running = running
        } else {
            setSpinners(in: view, running: running)
        }
    }
}

/// A dashed rounded outline (CALayer borders can't dash), for "related" cards and tiles. It never
/// takes clicks; put it above the view it outlines, at the same frame.
final class DashedOutlineView: NSView {
    private let outline = CAShapeLayer()
    /// Settable so an outline can follow the UI zoom without being recreated.
    var cornerRadius: CGFloat { didSet { if oldValue != cornerRadius { updatePath() } } }

    init(color: NSColor, lineWidth: CGFloat = 1, cornerRadius: CGFloat, dash: [CGFloat] = [4, 3]) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        outline.fillColor = nil
        outline.strokeColor = color.cgColor
        outline.lineWidth = lineWidth
        outline.lineDashPattern = dash.map { NSNumber(value: Double($0)) }
        layer?.addSublayer(outline)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Restyle the line in place — e.g. an empty grid slot turning into a drop target.
    func setStroke(_ color: NSColor, lineWidth: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // a standalone layer would animate the change
        defer { CATransaction.commit() }
        outline.strokeColor = color.cgColor
        guard outline.lineWidth != lineWidth else { return }
        outline.lineWidth = lineWidth
        updatePath()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updatePath()
    }

    private func updatePath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // a standalone layer would animate the change
        defer { CATransaction.commit() }
        outline.frame = bounds
        // Stroke centred on a rect inset by half the line, so the whole line stays inside the bounds.
        let inset = outline.lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        guard rect.width > 0, rect.height > 0 else { outline.path = nil; return }
        let radius = max(0, min(cornerRadius - inset, rect.width / 2, rect.height / 2))
        outline.path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        outline.contentsScale = window?.backingScaleFactor ?? 2
    }
}

/// One line of text centred in a rounded fill, `padding` wide on each side — the shape shared by the
/// tile key chip and the demo's `.badge` / `.pill`. Returns a sized view; the caller positions it.
func missionChip(_ text: String, font: NSFont, color: NSColor, fill: NSColor?, padding: CGFloat,
                 height: CGFloat, radius: CGFloat, kern: CGFloat = 0) -> BoxView {
    let size = NSAttributedString(string: text, attributes: [.font: font, .kern: kern]).size()
    let width = ceil(size.width) + padding * 2
    let chip = BoxView(bg: fill, radius: radius)
    chip.frame = NSRect(x: 0, y: 0, width: width, height: height)
    // Centred across the whole chip: the cell's own inset is symmetric, so the text sits in the middle.
    let l = trackedLabel(text, font, color, kern: kern, align: .center)
    l.sizeToFit()
    l.frame = NSRect(x: 0, y: ((height - l.frame.height) / 2).rounded(), width: width, height: l.frame.height)
    chip.addSubview(l)
    return chip
}

/// The demo's `.badge`: a kind badge ("PR", "IS", "EP") in bold mono 9.5, `tone` on a 16 % wash of it.
func ownersBadge(_ text: String, tone: NSColor) -> BoxView {
    missionChip(text, font: mono(9.5, .bold), color: tone, fill: tone.withAlphaComponent(0.16), padding: z(4),
                height: z(14), radius: z(3), kern: z(0.19))
}

/// The demo's `.pill`: a status pill ("ready", "blocked by #468", "waiting 2d") in mono 10.5, `color`
/// on `fill` (nil = no fill).
func ownersPill(_ text: String, color: NSColor, fill: NSColor?) -> BoxView {
    missionChip(text, font: mono(10.5, .medium), color: color, fill: fill, padding: z(6), height: z(17),
                radius: z(4))
}

/// "PR" / "IS" chip in the item's kind color.
func missionKindChip(_ item: Item, theme t: Theme) -> NSView {
    let isPR = item.kind == .pr
    let text = isPR ? "PR" : "IS"
    let color = isPR ? t.accent : Status.yellow
    let font = mono(8)
    let w = fitW(text, font) + z(4)
    let chip = BoxView(bg: color.withAlphaComponent(0.15), radius: z(3))
    chip.frame = NSRect(x: 0, y: 0, width: w, height: z(13))
    let l = label(text, font, color, align: .center)
    l.sizeToFit()
    l.frame = NSRect(x: 0, y: (z(13) - l.frame.height) / 2, width: w, height: l.frame.height)
    chip.addSubview(l)
    return chip
}

/// One issue/PR row (tracker and board): kind chip, number, status, title, and how many sessions
/// are on it.
func missionItemRow(_ item: Item, sessions: Int, selected: Bool, width: CGFloat, height: CGFloat,
                    theme t: Theme, action: @escaping () -> Void) -> ClickRow {
    let row = ClickRow(bg: selected ? t.accentbg : t.card, radius: z(7))
    row.hoverColor = selected ? t.accentbg : t.hover
    row.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let kind = missionKindChip(item, theme: t)
    kind.frame.origin = NSPoint(x: z(8), y: z(7))
    row.addSubview(kind)
    let num = label(item.num, mono(10, .semibold), t.txt)
    num.sizeToFit()
    num.frame.origin = NSPoint(x: kind.frame.maxX + z(6), y: z(6))
    row.addSubview(num)
    let status = label(item.statusLabel, mono(8.5), item.statusColor, align: .right)
    status.frame = NSRect(x: width - z(78), y: z(7), width: z(70), height: z(13))
    row.addSubview(status)
    let title = label(item.title, sys(10.5), t.txt2)
    title.frame = NSRect(x: z(8), y: z(24), width: width - z(16) - (sessions > 0 ? z(34) : 0), height: z(15))
    row.addSubview(title)
    if sessions > 0 {
        let on = label("◆ \(sessions)", mono(8.5), t.accent, align: .right)
        on.frame = NSRect(x: width - z(38), y: z(25), width: z(30), height: z(13))
        row.addSubview(on)
    }
    row.onClick = action
    return row
}

func missionSectionTitle(_ text: String, width: CGFloat, theme t: Theme) -> NSTextField {
    let l = label(text, mono(8.5, .bold), t.txt4)
    l.frame = NSRect(x: z(13), y: 0, width: width - z(26), height: z(13))
    return l
}

func missionLine(_ frame: NSRect, theme t: Theme) -> NSView {
    let line = BoxView(bg: t.line)
    line.frame = frame
    return line
}

/// A vertical list that is rebuilt from scratch but keeps its scroll offset across rebuilds.
final class MissionListView: NSScrollView {
    let doc = FlippedView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        documentView = doc
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Clear the rows and size the document for `contentHeight`, keeping the current offset.
    func reset(contentHeight: CGFloat) {
        doc.subviews.forEach { $0.removeFromSuperview() }
        resize(contentHeight: contentHeight)
    }

    /// Size the document for `contentHeight` and keep the current offset, leaving the rows in place
    /// (for a list that updates its rows itself).
    func resize(contentHeight: CGFloat) {
        let offset = contentView.bounds.origin
        doc.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, contentHeight))
        doc.scroll(offset)
    }
}
