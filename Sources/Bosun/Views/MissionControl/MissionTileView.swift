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
/// Cheap to repaint: `configure` is a no-op when nothing changed; a change to the header's text only
/// (a title tick, the agent's latest tool call) updates its labels in place (#154); the rest of the
/// header is rebuilt only when something else in it, or its width, changes — so a working tile's
/// spinner keeps turning through every title tick.
///
/// Cheap to composite (#155): nothing here clips or fades the container that hosts the live surface —
/// `masksToBounds` + `cornerRadius` or `alphaValue` there made Core Animation redraw the whole tile,
/// surface included, offscreen on every frame. The corners are covered by small wedges in the window's
/// color, a dimmed tile gets the scrim on top, and the outline is its own layer whose opacity pulses at
/// 8–15 fps — only while the window is seen and the app is frontmost (`animates`), and for a waiting
/// tile only its first ten seconds (`AttentionPulseBudget`).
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

        /// What the header's text row shows: changes on every title tick, applied in place.
        var text: HeaderText {
            HeaderText(title: title, linkRef: linkRef, agentLabel: agentLabel, agentTooltip: agentTooltip)
        }

        /// The same content without the text row: what everything else in the tile is drawn from.
        var withoutText: Content {
            Content(title: "", activity: activity, linkLabel: linkLabel, linkRef: nil, linkTooltip: linkTooltip,
                    repoLabel: repoLabel, emphasis: emphasis, blockedLabel: blockedLabel, focused: focused, color: color,
                    highlightActivity: highlightActivity, treatment: treatment, reconnecting: reconnecting,
                    agentLabel: nil, agentTooltip: nil)
        }
    }

    /// The header's text row: the title, "· owner/repo#n", and the agent's latest tool call with its
    /// hover text (on the title too).
    struct HeaderText: Equatable {
        let title: String
        let linkRef: String?
        let agentLabel: String?
        let agentTooltip: String?
    }

    /// Everything the tile's look depends on; compared to skip redundant repaints.
    private struct Style: Equatable {
        let content: Content
        let geometry: MissionTileMetrics
        let themeKey: String
        let scale: CGFloat

        var withoutText: Style {
            Style(content: content.withoutText, geometry: geometry, themeKey: themeKey, scale: scale)
        }

        /// What the header draws besides its text row; it is rebuilt only when this changes, so focus,
        /// emphasis and title ticks leave it (and a working tile's ring) alone.
        var headerChrome: HeaderChrome {
            HeaderChrome(mark: content.reconnecting ? .working : content.activity, reconnecting: content.reconnecting,
                         highlightActivity: content.highlightActivity, waiting: content.treatment.border == .attention,
                         color: content.color, linkLabel: content.linkLabel, linkTooltip: content.linkTooltip,
                         blockedLabel: content.blockedLabel, repoLabel: content.repoLabel, geometry: geometry,
                         themeKey: themeKey, scale: scale)
        }
    }

    /// See `Style.headerChrome`.
    private struct HeaderChrome: Equatable {
        let mark: MissionTileActivity
        let reconnecting: Bool
        let highlightActivity: Bool
        /// Waiting under Highlight "needs you" (#112): the faint amber header.
        let waiting: Bool
        let color: ConnectionColor?
        let linkLabel: String?
        let linkTooltip: String?
        let blockedLabel: String?
        let repoLabel: String?
        let geometry: MissionTileMetrics
        let themeKey: String
        let scale: CGFloat
    }

    /// The outline's two pulses: "needs you" runs faster than "working", so the two read differently.
    private enum Pulse: Equatable {
        case working, attention

        var period: CFTimeInterval { self == .attention ? 0.6 : 0.9 }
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
    /// Whether the outline may pulse and the header's ring turn: the window is seen and the app is
    /// frontmost (`WindowPresence.animates`, #155). Off holds both still.
    var animates = true {
        didSet {
            guard animates != oldValue else { return }
            headerSpinner?.running = animates
            syncPulse()
        }
    }

    private let header = MissionTileHeader()
    private let body = FlippedView()
    /// Dims a quiet tile's terminal while "Highlight activity" is on (#103): above the surface, below
    /// the header (which stays readable). A tile dimmed against the Owners selection is dimmed whole:
    /// the scrim then covers the tile and sits on top. Clicks pass through to the terminal.
    private let scrim = PassThroughView()
    /// Rounds the tile's corners without clipping it (see the type's comment).
    private let corners = TileCornersView()
    /// The tile's outline: the plain border, an activity outline, "needs you", or the drop target.
    private let outline = PassThroughView()
    private let ring = PaneFocusRingView()
    /// The "related to the selection" outline: dashed, so it reads apart from the solid highlight.
    private var relatedOutline: DashedOutlineView?
    private weak var hosted: NSView?
    private var style: Style?
    private var theme = Theme.operatorTheme
    /// The (chrome, width) the header was last built for.
    private var headerBuiltFor: (HeaderChrome, CGFloat)?
    /// The header's text row: its labels (the agent's and the ref only while shown), the span it may
    /// fill between the status mark and the trailing chips, and the text it shows.
    private var titleLabel: NSTextField?
    private var refLabel: NSTextField?
    private var toolLabel: NSTextField?
    private var textSpan: (start: CGFloat, end: CGFloat, mid: CGFloat) = (0, 0, 0)
    private var shownText: HeaderText?
    private weak var headerSpinner: RingSpinnerView?
    /// The pulse the outline should run (nil: a steady outline), and the one on its layer now.
    private var wantedPulse: Pulse?
    private var runningPulse: Pulse?
    /// What is left of the current wait's ten pulsing seconds; a new wait starts a fresh one.
    private var attentionBudget = AttentionPulseBudget()
    private static let pulseKey = "activityPulse"
    /// 8–15 fps: a slow fade reads the same as at the display's 60/120 Hz, for an eighth of the frames.
    private static let pulseFrameRate = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 15)

    init(sessionId: UUID) {
        self.sessionId = sessionId
        super.init(frame: .zero)
        wantsLayer = true
        body.wantsLayer = true
        scrim.wantsLayer = true
        scrim.isHidden = true
        outline.wantsLayer = true
        ring.wantsLayer = true
        [body, scrim, header, corners, outline, ring].forEach(addSubview)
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
        let textOnly = style.map { $0.withoutText == next.withoutText } ?? false
        style = next
        theme = t
        // The text row updates in place either way; a header rebuild in `layout()` writes it again.
        applyHeaderText()
        if textOnly { return }
        let radius = z(geometry.cornerRadius)
        // The tile's own background shows around the hosted surface; match the surface's tint. Rounded
        // without clipping: the corner wedges cover what pokes out.
        layer?.cornerRadius = radius
        layer?.backgroundColor = t.connectionTerminalBackground(content.color).cgColor
        corners.color = t.win
        corners.radius = radius
        outline.layer?.cornerRadius = radius
        applyBorder()
        scrim.layer?.backgroundColor = t.win.withAlphaComponent(0.55).cgColor
        placeScrim(content)
        ring.layer?.cornerRadius = radius
        ring.layer?.borderWidth = content.focused ? 1.6 : 0
        ring.layer?.borderColor = t.accent.cgColor
        // Opaque fills: the tile's own background (the surface's tint) must not show through the header.
        header.colors = (t.panel, t.hover.flattened(over: t.panel))
        updateRelatedOutline(radius: radius)
        needsLayout = true
    }

    /// A quiet tile under "Highlight activity" dims its terminal only; a tile dimmed against the Owners
    /// selection dims whole — what `alphaValue = 0.45` did, without the offscreen pass: the scrim's
    /// 55 % of the window color over the tile is the same mix.
    private func placeScrim(_ content: Content) {
        let whole = content.emphasis == .dimmed
        scrim.isHidden = !whole && !content.treatment.dimmed
        let onTop = subviews.last === scrim
        if whole, !onTop {
            addSubview(scrim)
        } else if !whole, onTop {
            addSubview(scrim, positioned: .above, relativeTo: body)
        }
        scrim.frame = whole ? bounds : body.frame
    }

    /// Outline precedence: drop target, then "needs you" (#112), then the Owners highlight (the tile
    /// works on the selected item), then the activity outline (#103), then the plain tile border (the
    /// demo's `line2`, none under the dashed "related" outline; the connection color is the header
    /// stripe). The focus ring is a separate overlay and draws on top.
    private func applyBorder() {
        guard let content = style?.content else { return }
        relatedOutline?.isHidden = !showsRelatedOutline
        // A wait that ended (or never began) leaves a full budget for the next one.
        if content.treatment.border != .attention { attentionBudget = AttentionPulseBudget() }
        if isDropTarget {
            setBorder(width: 2, color: theme.accent, pulse: nil)
            return
        }
        if content.emphasis == .highlighted, content.treatment.border != .attention {
            setBorder(width: 2, color: theme.accent, pulse: nil)
            return
        }
        switch content.treatment.border {
        case .attention:
            // An inside outline, like the tile's own border was, not an outer glow.
            setBorder(width: 2.5, color: Status.yellow, pulse: .attention)
        case .working:
            setBorder(width: 2, color: theme.accent, pulse: .working)
        case .done:
            setBorder(width: 2, color: Status.green, pulse: nil)
        case .standard:
            setBorder(width: showsRelatedOutline ? 0 : 1, color: theme.line2, pulse: nil)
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

    private func setBorder(width: CGFloat, color: NSColor, pulse: Pulse?) {
        outline.layer?.borderWidth = width
        outline.layer?.borderColor = color.cgColor
        wantedPulse = pulse
        syncPulse()
    }

    /// Start, keep or stop the outline's pulse: it runs while the content asks for one, the tile can be
    /// seen (`animates`, in a window, not hidden on another page) and Reduce Motion is off. The pulse
    /// fades the outline's opacity and never fades it out, so the outline stays readable; a "needs you"
    /// pulse ends after the wait's budget and leaves the steady outline.
    private func syncPulse() {
        guard let layer = outline.layer else { return }
        let now = CACurrentMediaTime()
        let visible = animates && window != nil && !isHiddenOrHasHiddenAncestor
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let pulse = wantedPulse, visible else {
            if runningPulse == .attention { attentionBudget.pause(at: now) }
            stopPulse()
            return
        }
        if pulse == runningPulse, layer.animation(forKey: Self.pulseKey) != nil { return }
        stopPulse()
        let repeats: Float
        switch pulse {
        case .working:
            repeats = .infinity
        case .attention:
            guard let left = attentionBudget.start(at: now) else { return }   // spent: steady outline
            repeats = Float((left / (2 * pulse.period)).rounded(.up))   // whole cycles end at full opacity
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0.45
        fade.duration = pulse.period
        fade.autoreverses = true
        fade.repeatCount = repeats
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.preferredFrameRateRange = Self.pulseFrameRate
        layer.add(fade, forKey: Self.pulseKey)
        runningPulse = pulse
    }

    private func stopPulse() {
        outline.layer?.removeAnimation(forKey: Self.pulseKey)
        runningPulse = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncPulse()
    }

    /// Also sent when an ancestor is hidden or shown (a page flip, the classic layout).
    override func viewDidHide() {
        super.viewDidHide()
        syncPulse()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncPulse()
    }

    override func layout() {
        super.layout()
        let headerHeight = z(style?.geometry.headerHeight ?? 22)
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight)
        body.frame = NSRect(x: 0, y: headerHeight, width: bounds.width, height: max(0, bounds.height - headerHeight))
        if let hosted, hosted.superview === body, hosted.frame != body.bounds { hosted.frame = body.bounds }
        scrim.frame = style?.content.emphasis == .dimmed ? bounds : body.frame
        corners.frame = bounds
        outline.frame = bounds
        ring.frame = bounds
        relatedOutline?.frame = bounds
        if let chrome = style?.headerChrome, headerBuiltFor.map({ $0.0 != chrome || $0.1 != bounds.width }) ?? true {
            headerBuiltFor = (chrome, bounds.width)
            buildHeader(chrome, height: headerHeight)
            applyHeaderText()
        }
    }

    /// The demo's tile header, left to right: the connection stripe, status (8pt dot, ring while
    /// working, check when done), the title, "· owner/repo#n" when linked, then — from the right edge —
    /// ×, the key chip ("#n" / "pin #n") and the repo label when grouping by repo.
    private func buildHeader(_ chrome: HeaderChrome, height h: CGFloat) {
        header.subviews.forEach { $0.removeFromSuperview() }
        let t = theme
        let content = chrome
        let w = bounds.width
        // A waiting tile under Highlight "needs you" (#112) also gets a faint amber header.
        if chrome.waiting {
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
        switch chrome.mark {
        case .working:
            let ring = RingSpinnerView(size: dotSize, lineWidth: z(1.5), color: t.txt3, running: animates)
            ring.alphaValue = content.reconnecting ? 0.45 : 1
            ring.frame.origin = NSPoint(x: dotX, y: (mid - dotSize / 2).rounded())
            header.addSubview(ring)
            headerSpinner = ring
        case .done:
            let check = NSImageView()
            check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Done")
            check.contentTintColor = Status.green
            check.imageScaling = .scaleProportionallyUpOrDown
            check.frame = NSRect(x: dotX - z(1), y: (mid - z(5)).rounded(), width: z(10), height: z(10))
            header.addSubview(check)
        case .attention, .idle:
            let quiet = content.highlightActivity ? Status.dim : t.swatch(.green)
            let dot = Dot(chrome.mark == .attention ? t.swatch(.yellow) : quiet, dotSize)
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
            let l = label(repo, mono(max(7, chrome.geometry.nameFontSize - 1)), t.txt3, align: .right)
            l.sizeToFit()
            let lw = min(l.frame.width, w * 0.35)
            l.frame = NSRect(x: trailing - lw, y: (mid - l.frame.height / 2).rounded(), width: lw,
                             height: l.frame.height)
            trailingViews.append(l)
            trailing = l.frame.minX - z(8)
        }

        // The text row (title, ref, agent) fills what's left; `applyHeaderText` writes it, here and on
        // every text-only change.
        let titleX = dotX + dotSize + z(5)
        textSpan = (titleX, trailing, mid)
        let name = label("", mono(chrome.geometry.nameFontSize, .semibold), t.txt)
        header.addSubview(name)
        titleLabel = name
        refLabel = nil
        toolLabel = nil
        shownText = nil
        trailingViews.forEach(header.addSubview)
    }

    /// Write the text row in place: the title in txt, then the linked item's key in txt2 (the demo's 7pt
    /// gap, less the labels' insets), then the agent's latest tool call (#137), dimmer — each of the
    /// last two only when it fits. The ref and the agent label sit right after the title in the
    /// header's subviews, before the trailing chips (the GUI scripts read them in that order).
    private func applyHeaderText() {
        guard let style, let name = titleLabel else { return }
        let text = style.content.text
        guard text != shownText else { return }
        shownText = text
        let t = theme
        let size = style.geometry.nameFontSize
        let (start, trailing, mid) = textSpan
        if name.stringValue != text.title { name.stringValue = text.title }
        name.sizeToFit()
        name.frame = NSRect(x: start, y: (mid - name.frame.height / 2).rounded(),
                            width: min(fitW(name), max(0, trailing - start)), height: name.frame.height)
        name.toolTip = text.agentTooltip
        var textEnd = name.frame.maxX
        if let key = text.linkRef, trailing - name.frame.maxX > z(40) {
            let ref = refLabel ?? label("", mono(size, .medium), t.txt2)
            ref.stringValue = "· " + key
            ref.sizeToFit()
            let refX = name.frame.maxX + z(2)
            ref.frame = NSRect(x: refX, y: (mid - ref.frame.height / 2).rounded(), width: min(fitW(ref), trailing - refX),
                               height: ref.frame.height)
            if refLabel == nil { header.addSubview(ref, positioned: .above, relativeTo: name) }
            refLabel = ref
            textEnd = ref.frame.maxX
        } else {
            refLabel?.removeFromSuperview()
            refLabel = nil
        }
        if let agent = text.agentLabel, trailing - textEnd > z(40) {
            let tool = toolLabel ?? label("", mono(size, .regular), t.txt3)
            tool.stringValue = "· " + agent
            tool.sizeToFit()
            let toolX = textEnd + z(2)
            tool.frame = NSRect(x: toolX, y: (mid - tool.frame.height / 2).rounded(),
                                width: min(fitW(tool), trailing - toolX), height: tool.frame.height)
            tool.toolTip = text.agentTooltip
            if toolLabel == nil {
                tool.setAccessibilityIdentifier("mission-tile-agent")
                header.addSubview(tool, positioned: .above, relativeTo: refLabel ?? name)
            }
            toolLabel = tool
        } else {
            toolLabel?.removeFromSuperview()
            toolLabel = nil
        }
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

/// Four small wedges in the color behind a tile that cover the square corners of its header and its
/// live terminal surface, so the tile reads as rounded without clipping anything (#155). Its frame is
/// the tile's bounds; it never takes clicks.
final class TileCornersView: NSView {
    private let wedges = (0..<4).map { _ in CAShapeLayer() }
    /// Set on every repaint of the tile; standalone layers would fade to a new color, so the change
    /// lands at once, and only when the color really changed.
    var color: NSColor = .clear {
        didSet {
            guard color != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wedges.forEach { $0.fillColor = color.cgColor }
            CATransaction.commit()
        }
    }
    var radius: CGFloat = 0 {
        didSet { if radius != oldValue { needsLayout = true } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        wedges.forEach { layer?.addSublayer($0) }
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wedges.forEach { $0.contentsScale = window?.backingScaleFactor ?? 2 }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // standalone layers would animate the change
        defer { CATransaction.commit() }
        let r = min(radius, bounds.width / 2, bounds.height / 2)
        for (index, wedge) in wedges.enumerated() {
            let atMinX = index % 2 == 0, atMinY = index < 2
            wedge.frame = CGRect(x: atMinX ? 0 : bounds.width - r, y: atMinY ? 0 : bounds.height - r,
                                 width: r, height: r)
            wedge.path = r > 0 ? Self.wedge(radius: r, atMinX: atMinX, atMinY: atMinY) : nil
        }
    }

    /// The part of an r×r corner square outside the rounded corner: from the corner point along both
    /// edges, closed by the arc that a `cornerRadius` of r draws there.
    private static func wedge(radius r: CGFloat, atMinX: Bool, atMinY: Bool) -> CGPath {
        let corner = CGPoint(x: atMinX ? 0 : r, y: atMinY ? 0 : r)
        let alongX = CGPoint(x: atMinX ? r : 0, y: corner.y)
        let alongY = CGPoint(x: corner.x, y: atMinY ? r : 0)
        let path = CGMutablePath()
        path.move(to: alongX)
        path.addLine(to: corner)
        path.addLine(to: alongY)
        path.addArc(tangent1End: corner, tangent2End: alongX, radius: r)
        path.closeSubpath()
        return path
    }
}
