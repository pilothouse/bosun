import AppKit
import Domain

/// Tile chrome sizes (unscaled points) for a grid of `columns`: denser grids get slimmer headers. Two
/// columns or fewer match the Owners demo (30pt header, mono 11.5). Pure styling, so it lives here
/// rather than in Domain.
struct MissionTileMetrics: Equatable {
    let headerHeight: Double
    let nameFontSize: Double
    let cornerRadius: Double
    let gap: Double

    static func forColumns(_ columns: Int) -> MissionTileMetrics {
        switch columns {
        case 4...: return MissionTileMetrics(headerHeight: 22, nameFontSize: 10.5, cornerRadius: 6, gap: 5)
        case 3: return MissionTileMetrics(headerHeight: 26, nameFontSize: 11, cornerRadius: 7, gap: 6)
        default: return MissionTileMetrics(headerHeight: 30, nameFontSize: 11.5, cornerRadius: 8, gap: 8)
        }
    }

    /// The tallest header, which the smallest usable tile (Auto's minimum) has to make room for.
    static let tallestHeader = forColumns(1).headerHeight
}

/// One Mission Control tile: a slim header (activity, session title, linked item, close) over the
/// session's live terminal surface, which the tile hosts while Mission Control borrows it from the
/// dock. Tiles are pooled per session, so a surface is reparented once when the layout switches in.
///
/// Cheap to repaint: `configure` is a no-op when nothing changed, and the header is rebuilt only when
/// its content or width changes — a busy shell flipping titles doesn't churn the other tiles, and a
/// working tile's spinner keeps animating instead of restarting.
final class MissionTileView: FlippedView {

    /// What the header shows and how the tile is emphasized. Built by `MissionControlView`.
    struct Content: Equatable {
        let title: String
        let activity: MissionTileActivity
        let linkLabel: String?
        /// The linked item's full key (`owner/repo#n`), shown after the title as "· owner/repo#n".
        let linkRef: String?
        /// Why the session is linked ("follows branch …", "pinned", "tab title"), on hover of the chip.
        let linkTooltip: String?
        /// The linked repo's name, shown when tiles are grouped by repo.
        let repoLabel: String?
        /// How the tile shows against the selected item (Owners demo): its own session gets a solid
        /// accent outline, a related item's session a dashed one, the rest dim. Plain when nothing is
        /// selected or the selection has no sessions.
        let emphasis: OwnersTileEmphasis
        /// "blocked by #480" when the tile's item is blocked: a red pill in the header.
        let blockedLabel: String?
        /// The tile holds the active pane (keyboard focus goes here).
        let focused: Bool
        /// The session's connection color (#102): a stripe at the header's leading edge, and the
        /// background around the surface takes the surface's tint. Nil for a local or uncolored session.
        let color: ConnectionColor?
        /// "Highlight activity" is on (#103): quiet sessions show a gray dot, so green means "done".
        let highlightActivity: Bool
        /// The activity outline and body dim from `MissionHighlightPolicy` (#103).
        let treatment: MissionTileTreatment
        /// The session's connection dropped and it is reconnecting (#109): a faded ring replaces the
        /// status dot; the overlay inside the terminal says the rest.
        var reconnecting = false
        /// The session's Claude Code activity (#137): its latest tool call, drawn dim after the title when
        /// there's room, and the hover text listing recent calls and context size. Nil when unknown.
        var agentLabel: String?
        var agentTooltip: String?
    }

    /// Everything the tile's look depends on; compared to skip redundant repaints.
    private struct Style: Equatable {
        let content: Content
        let geometry: MissionTileMetrics
        let themeKey: String
        let scale: CGFloat
    }

    let sessionId: UUID
    /// Fired by a click on the header — clicks in the body go straight to the terminal surface.
    var onFocus: (() -> Void)?
    /// Fired by a double-click on the header (#106): switch between Grid and Focus on this tile.
    var onDoubleClick: (() -> Void)?
    /// Fired by the header's × (close this session).
    var onClose: (() -> Void)?
    /// A header drag (reorder): begins past a small threshold, then reports each mouse event, then ends.
    var onDragBegin: ((NSEvent) -> Void)?
    var onDragMove: ((NSEvent) -> Void)?
    var onDragEnd: (() -> Void)?
    /// The header's right-click menu (#111: "Move to page"), built by the owner on demand; nil for none.
    var menuProvider: (() -> NSMenu?)? {
        get { header.menuProvider }
        set { header.menuProvider = newValue }
    }
    /// Whether the header can be dragged (off in focus mode, where there's only the hero).
    var dragEnabled: Bool {
        get { header.dragEnabled }
        set { header.dragEnabled = newValue }
    }
    /// Outlines the tile as the place a dragged tile would land.
    var isDropTarget = false { didSet { if oldValue != isDropTarget { applyBorder() } } }

    private let header = MissionTileHeader()
    private let body = FlippedView()
    /// Dims a quiet tile's terminal while "Highlight activity" is on (#103). Above the surface, below
    /// the header (which stays readable) and the ring. Clicks pass through to the terminal.
    private let scrim = PassThroughView()
    private let ring = PaneFocusRingView()
    /// The "related to the selection" outline: dashed, so it reads apart from the solid highlight.
    private var relatedOutline: DashedOutlineView?
    private weak var hosted: NSView?
    private var style: Style?
    private var theme = Theme.operatorTheme
    /// The (style, width) the header was last built for.
    private var headerBuiltFor: (Style, CGFloat)?
    /// The color the working-pulse animation runs with; nil while no pulse runs. Lets a repaint that
    /// changes nothing else (a Claude title tick) keep the pulse going instead of restarting it.
    private var pulseColor: NSColor?
    private var pulsePeriod: CFTimeInterval = 0
    private static let pulseKey = "activityPulse"

    init(sessionId: UUID) {
        self.sessionId = sessionId
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        body.wantsLayer = true
        scrim.wantsLayer = true
        scrim.isHidden = true
        ring.wantsLayer = true
        addSubview(body)
        addSubview(scrim)
        addSubview(header)
        addSubview(ring)
        header.onClick = { [weak self] in self?.onFocus?() }
        header.onDoubleClick = { [weak self] in self?.onDoubleClick?() }
        header.onDragBegin = { [weak self] event in self?.onDragBegin?(event) }
        header.onDragMove = { [weak self] event in self?.onDragMove?(event) }
        header.onDragEnd = { [weak self] in self?.onDragEnd?() }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Move `view` (a lent terminal surface) into this tile. A no-op when it's already here.
    func host(_ view: NSView) {
        guard view.superview !== body else { return }
        body.addSubview(view)
        view.isHidden = false      // the dock hides its inactive tabs' panes; a tile always shows its pane
        view.alphaValue = 1
        hosted = view
        needsLayout = true
    }

    func configure(_ content: Content, geometry: MissionTileMetrics, theme t: Theme) {
        let next = Style(content: content, geometry: geometry, themeKey: t.key, scale: uiScale)
        guard next != style else { return }
        style = next
        theme = t
        let radius = z(geometry.cornerRadius)
        layer?.cornerRadius = radius
        // The tile's own background shows around the hosted surface; match the surface's tint.
        layer?.backgroundColor = t.connectionTerminalBackground(content.color).cgColor
        applyBorder()
        alphaValue = content.emphasis == .dimmed ? 0.45 : 1
        // The scrim is never an ancestor of the terminal (first responder), so hiding it is safe.
        scrim.layer?.backgroundColor = t.win.withAlphaComponent(0.55).cgColor
        scrim.isHidden = !content.treatment.dimmed
        ring.layer?.cornerRadius = radius
        ring.layer?.borderWidth = content.focused ? 1.6 : 0
        ring.layer?.borderColor = t.accent.cgColor
        // Opaque fills: the tile's own background (the surface's tint) must not show through the header.
        header.colors = (t.panel, t.hover.flattened(over: t.panel))
        updateRelatedOutline(radius: radius)
        needsLayout = true
    }

    /// Outline precedence: drop target, then "needs you" (#112), then the Owners highlight (the tile
    /// works on the selected item), then the activity outline (#103), then the plain tile border (the
    /// demo's `line2`, none under the dashed "related" outline; the connection color is the header
    /// stripe). The focus ring is a separate overlay and draws on top.
    private func applyBorder() {
        guard let content = style?.content else { return }
        relatedOutline?.isHidden = !showsRelatedOutline
        if isDropTarget {
            setBorder(width: 2, color: theme.accent, pulsing: false)
            return
        }
        if content.emphasis == .highlighted, content.treatment.border != .attention {
            setBorder(width: 2, color: theme.accent, pulsing: false)
            return
        }
        switch content.treatment.border {
        case .attention:
            // Faster than the working pulse, so "waiting for you" and "busy" read differently. The
            // tile clips its layer, so this is an inside outline, not an outer glow.
            setBorder(width: 2.5, color: Status.yellow, pulsing: true, period: 0.6)
        case .working:
            setBorder(width: 2, color: theme.accent, pulsing: true)
        case .done:
            setBorder(width: 2, color: Status.green, pulsing: false)
        case .standard:
            setBorder(width: showsRelatedOutline ? 0 : 1, color: theme.line2, pulsing: false)
        }
    }

    /// The dashed outline stands in for the plain border only; an activity outline or a drop target wins.
    private var showsRelatedOutline: Bool {
        guard let content = style?.content else { return false }
        return content.emphasis == .related && content.treatment.border == .standard && !isDropTarget
    }

    /// (Re)build the dashed outline for the current theme and corner radius, above everything but the
    /// focus ring. It never takes clicks.
    private func updateRelatedOutline(radius: CGFloat) {
        relatedOutline?.removeFromSuperview()
        relatedOutline = nil
        guard style?.content.emphasis == .related else { return }
        let outline = DashedOutlineView(color: theme.accent, lineWidth: 1, cornerRadius: radius)
        outline.frame = bounds
        outline.isHidden = !showsRelatedOutline
        addSubview(outline, positioned: .below, relativeTo: ring)
        relatedOutline = outline
    }

    /// Set the outline, starting or stopping the slow working pulse. Reduce Motion keeps it static.
    private func setBorder(width: CGFloat, color: NSColor, pulsing: Bool, period: CFTimeInterval = 0.9) {
        guard let layer else { return }
        layer.borderWidth = width
        layer.borderColor = color.cgColor
        let pulse = pulsing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !pulse {
            layer.removeAnimation(forKey: Self.pulseKey)
            pulseColor = nil
            return
        }
        guard pulseColor != color || pulsePeriod != period || layer.animation(forKey: Self.pulseKey) == nil else { return }
        let animation = CABasicAnimation(keyPath: "borderColor")
        animation.fromValue = color.cgColor
        animation.toValue = color.withAlphaComponent(0.45).cgColor   // never fades out: the outline stays readable
        animation.duration = period
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: Self.pulseKey)
        pulseColor = color
        pulsePeriod = period
    }

    override func layout() {
        super.layout()
        let headerHeight = z(style?.geometry.headerHeight ?? 22)
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight)
        body.frame = NSRect(x: 0, y: headerHeight, width: bounds.width, height: max(0, bounds.height - headerHeight))
        if let hosted, hosted.superview === body, hosted.frame != body.bounds { hosted.frame = body.bounds }
        scrim.frame = body.frame
        ring.frame = bounds
        relatedOutline?.frame = bounds
        if let style, headerBuiltFor.map({ $0.0 != style || $0.1 != bounds.width }) ?? true {
            headerBuiltFor = (style, bounds.width)
            buildHeader(style, height: headerHeight)
        }
    }

    /// The demo's tile header, left to right: the connection stripe, status (8pt dot, ring while
    /// working, check when done), the title, "· owner/repo#n" when linked, then — from the right edge —
    /// ×, the key chip ("#n" / "pin #n") and the repo label when grouping by repo.
    private func buildHeader(_ style: Style, height h: CGFloat) {
        header.subviews.forEach { $0.removeFromSuperview() }
        let t = theme
        let content = style.content
        let w = bounds.width
        // A waiting tile under Highlight "needs you" (#112) also gets a faint amber header.
        if content.treatment.border == .attention {
            let wash = BoxView(bg: Status.yellow.withAlphaComponent(0.16))
            wash.frame = NSRect(x: 0, y: 0, width: w, height: h)
            header.addSubview(wash)
        }
        // The connection's color (#102) marks the tile like its rail row: a solid leading stripe.
        if let color = content.color {
            let stripe = BoxView(bg: t.swatch(color))
            stripe.frame = NSRect(x: 0, y: 0, width: z(3), height: h)
            header.addSubview(stripe)
        }
        let bottomLine = BoxView(bg: t.line)
        bottomLine.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
        header.addSubview(bottomLine)

        let mid = (h - 1) / 2   // the content row's centre, above the bottom line
        let dotX = z(10), dotSize = z(8)
        switch content.reconnecting ? .working : content.activity {
        case .working:
            let ring = RingSpinnerView(size: dotSize, lineWidth: z(1.5), color: t.txt3)
            ring.alphaValue = content.reconnecting ? 0.45 : 1
            ring.frame.origin = NSPoint(x: dotX, y: (mid - dotSize / 2).rounded())
            header.addSubview(ring)
        case .done:
            let check = NSImageView()
            check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Done")
            check.contentTintColor = Status.green
            check.imageScaling = .scaleProportionallyUpOrDown
            check.frame = NSRect(x: dotX - z(1), y: (mid - z(5)).rounded(), width: z(10), height: z(10))
            header.addSubview(check)
        case .attention, .idle:
            let quiet = content.highlightActivity ? Status.dim : t.swatch(.green)
            let dot = Dot(content.activity == .attention ? t.swatch(.yellow) : quiet, dotSize)
            dot.frame.origin = NSPoint(x: dotX, y: (mid - dotSize / 2).rounded())
            header.addSubview(dot)
        }

        // Close (×) at the far right — the tab strip's × isn't visible in Mission Control. Added before
        // the title on purpose: the GUI scripts find a tile's title as the label right after its "×".
        let closeSize = min(z(18), h - z(4))
        let close = ClickRow(radius: z(4))
        close.hoverColor = t.hover
        close.toolTip = "Close session (⌘W)"
        close.frame = NSRect(x: w - z(8) - closeSize, y: (mid - closeSize / 2).rounded(), width: closeSize,
                             height: closeSize)
        let glyph = label("×", sys(14), t.txt4, align: .center)
        glyph.sizeToFit()
        glyph.frame = NSRect(x: 0, y: ((closeSize - glyph.frame.height) / 2).rounded(), width: closeSize,
                             height: glyph.frame.height)
        close.addSubview(glyph)
        close.onHoverChange = { [weak glyph] hovering in glyph?.textColor = hovering ? t.txt2 : t.txt4 }
        close.onClick = { [weak self] in self?.onClose?() }
        header.addSubview(close)

        // Right to left before ×: the key chip, the "blocked by" pill, then the repo label. Added after
        // the title.
        var trailing = close.frame.minX - z(6)
        var trailingViews: [NSView] = []
        if let link = content.linkLabel {
            let chip = missionChip(link, font: mono(10.5, .semibold), color: t.accent, fill: t.accentbg2,
                                   padding: z(6), height: min(z(15), h - z(6)), radius: z(4))
            chip.frame.origin = NSPoint(x: trailing - chip.frame.width, y: (mid - chip.frame.height / 2).rounded())
            chip.toolTip = content.linkTooltip
            chip.subviews.forEach { $0.toolTip = content.linkTooltip }
            trailingViews.append(chip)
            trailing = chip.frame.minX - z(8)
        }
        if let blocked = content.blockedLabel {
            let red = t.swatch(.red)
            let pill = ownersPill(blocked, color: red, fill: red.withAlphaComponent(0.12))
            pill.frame.origin = NSPoint(x: trailing - pill.frame.width, y: (mid - pill.frame.height / 2).rounded())
            trailingViews.append(pill)
            trailing = pill.frame.minX - z(6)
        }
        if let repo = content.repoLabel {
            let l = label(repo, mono(max(7, style.geometry.nameFontSize - 1)), t.txt3, align: .right)
            l.sizeToFit()
            let lw = min(l.frame.width, w * 0.35)
            l.frame = NSRect(x: trailing - lw, y: (mid - l.frame.height / 2).rounded(), width: lw,
                             height: l.frame.height)
            trailingViews.append(l)
            trailing = l.frame.minX - z(8)
        }

        // Title in txt, then the linked item's key in txt2 (the demo's 7pt gap, less the labels' insets).
        let titleX = dotX + dotSize + z(5)
        let name = label(content.title, mono(style.geometry.nameFontSize, .semibold), t.txt)
        name.sizeToFit()
        let nameW = min(fitW(name), max(0, trailing - titleX))
        name.frame = NSRect(x: titleX, y: (mid - name.frame.height / 2).rounded(), width: nameW,
                            height: name.frame.height)
        header.addSubview(name)
        name.toolTip = content.agentTooltip
        var textEnd = name.frame.maxX
        if let key = content.linkRef, trailing - name.frame.maxX > z(40) {
            let ref = label("· " + key, mono(style.geometry.nameFontSize, .medium), t.txt2)
            ref.sizeToFit()
            let refX = name.frame.maxX + z(2)
            ref.frame = NSRect(x: refX, y: (mid - ref.frame.height / 2).rounded(), width: min(fitW(ref), trailing - refX),
                               height: ref.frame.height)
            header.addSubview(ref)
            textEnd = ref.frame.maxX
        }
        // The agent's latest tool call (#137), dimmer than the title and the ref, only when it fits.
        if let agent = content.agentLabel, trailing - textEnd > z(40) {
            let tool = label("· " + agent, mono(style.geometry.nameFontSize, .regular), t.txt3)
            tool.sizeToFit()
            let toolX = textEnd + z(2)
            tool.frame = NSRect(x: toolX, y: (mid - tool.frame.height / 2).rounded(),
                                width: min(fitW(tool), trailing - toolX), height: tool.frame.height)
            tool.toolTip = content.agentTooltip
            tool.setAccessibilityIdentifier("mission-tile-agent")
            header.addSubview(tool)
        }
        trailingViews.forEach(header.addSubview)
    }
}

/// A tile's header: hover highlight, a click to focus the tile, a double-click to switch views, and a
/// drag to reorder it. The drag runs its own tracking loop (like `DragHandle`) so the gesture survives
/// Mission Control relaying out mid-drag; a press that never moves past the threshold is a plain click.
final class MissionTileHeader: FlippedView {
    var onClick: (() -> Void)?
    /// The second press of a double-click (#106). Its first press already fired `onClick`, so the tile
    /// has keyboard focus by the time this runs.
    var onDoubleClick: (() -> Void)?
    var onDragBegin: ((NSEvent) -> Void)?
    var onDragMove: ((NSEvent) -> Void)?
    var onDragEnd: (() -> Void)?
    var dragEnabled = true { didSet { window?.invalidateCursorRects(for: self) } }
    var menuProvider: (() -> NSMenu?)?
    var colors: (base: NSColor, hover: NSColor) = (.clear, .clear) {
        didSet { layer?.backgroundColor = colors.base.cgColor }
    }
    private var tracking: NSTrackingArea?
    private static let dragThreshold: CGFloat = 4

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        if dragEnabled { addCursorRect(bounds, cursor: .openHand) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }
    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = colors.hover.cgColor }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = colors.base.cgColor }

    override func mouseDown(with event: NSEvent) {
        guard let window else { onClick?(); return }
        let start = event.locationInWindow
        var dragging = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                          inMode: .eventTracking, dequeue: true) {
            if next.type == .leftMouseUp { break }
            let p = next.locationInWindow
            if !dragging, dragEnabled, hypot(p.x - start.x, p.y - start.y) >= Self.dragThreshold {
                dragging = true
                NSCursor.closedHand.push()
                onDragBegin?(event)
            }
            if dragging {
                onDragMove?(next)
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }
        if dragging {
            NSCursor.pop()
            onDragEnd?()
        } else if event.clickCount == 2, let onDoubleClick {
            onDoubleClick()
        } else {
            onClick?()
        }
    }
}

/// A view that never takes clicks: they fall through to whatever is underneath (the terminal).
private final class PassThroughView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
