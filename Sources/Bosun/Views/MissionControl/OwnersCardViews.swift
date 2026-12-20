import AppKit
import Domain

// The Owners sidebar's row views, drawn from the specs in `OwnersSidebarModel` after the demo's CSS
// (`.owner-row`, `.g-label`, `.card`, `.ghost`, `.badge`, `.pill`). Each builder returns a sized view;
// `OwnersSidebarView` stacks them.

/// The palette an owner's initials swatch takes its tone from (stable per login).
private let ownerTones: [ConnectionColor] = [.blue, .purple, .teal, .orange, .green, .yellow, .red]

// MARK: Badge and pills

/// "PR" / "IS" / "EP" in the kind's tone.
func ownersBadgeView(_ kind: OwnersItemBadge, theme t: Theme) -> BoxView {
    switch kind {
    case .pullRequest: return ownersBadge("PR", tone: t.accent)
    case .issue: return ownersBadge("IS", tone: t.swatch(.yellow))
    case .epic: return ownersBadge("EP", tone: t.swatch(.purple))
    }
}

/// A status pill in its demo colors; a stale wait is hatched.
func ownersPillView(_ spec: OwnersPillSpec, theme t: Theme) -> BoxView {
    let (color, fill) = pillColors(spec.style, theme: t)
    let pill = ownersPill(spec.text, color: color, fill: fill)
    if spec.style == .stale {
        pill.layer?.masksToBounds = true
        let hatch = HatchView(color: t.hatch)
        hatch.frame = pill.bounds
        pill.addSubview(hatch, positioned: .below, relativeTo: nil)
    }
    return pill
}

private func pillColors(_ style: OwnersPillStyle, theme t: Theme) -> (NSColor, NSColor) {
    func tinted(_ color: NSColor, _ alpha: CGFloat) -> (NSColor, NSColor) { (color, color.withAlphaComponent(alpha)) }
    switch style {
    case .ready: return tinted(t.swatch(.green), 0.13)
    case .yourMove: return tinted(t.swatch(.yellow), 0.15)
    case .blocked: return tinted(t.swatch(.red), 0.12)
    case .epic: return tinted(t.swatch(.purple), 0.13)
    case .frees: return (t.accent, t.accentbg2)
    case .stale: return (t.txt2, t.hover)
    case .waiting, .theirMove: return (t.txt3, t.hover)
    case .draft, .closed: return (t.txt4, t.hover)
    }
}

/// The demo's `.p-stale` stripes: 3pt bands every 6pt, running up to the right.
final class HatchView: NSView {
    private let color: NSColor
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setStroke()
        let h = bounds.height
        let step = z(6) * 2.squareRoot()   // 6pt apart measured across the stripes
        var x = -h
        while x < bounds.width {
            let stripe = NSBezierPath()
            stripe.move(to: NSPoint(x: x, y: h))
            stripe.line(to: NSPoint(x: x + h, y: 0))
            stripe.lineWidth = z(3)
            stripe.stroke()
            x += step
        }
    }
}

/// A session's 8pt status mark, as in a tile header: amber while it needs you, the ring while working
/// (turning while `running`, #155).
func ownersSessionMark(_ activity: MissionTileActivity, theme t: Theme, running: Bool) -> NSView {
    let size = z(8)
    switch activity {
    case .working: return RingSpinnerView(size: size, lineWidth: z(1.5), color: t.txt3, running: running)
    case .attention: return Dot(t.swatch(.yellow), size)
    case .done, .idle: return Dot(t.swatch(.green), size)
    }
}

// MARK: Owner row

/// Chevron, initials swatch, name over its counts line, and whose move it is (`.owner-row`).
func ownersOwnerRow(_ spec: OwnerRowSpec, width w: CGFloat, theme t: Theme, onToggle: @escaping () -> Void) -> ClickRow {
    let h = z(42)
    let row = ClickRow(radius: z(7))
    row.hoverColor = t.hover
    row.frame = NSRect(x: 0, y: 0, width: w, height: h)
    row.onClick = onToggle
    row.toolTip = spec.expanded ? "Fold \(spec.name)" : "Show \(spec.name)'s items"

    let chevron = NSImageView()
    chevron.image = NSImage(systemSymbolName: spec.expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: z(9), weight: .semibold))
    chevron.contentTintColor = t.txt4
    chevron.imageScaling = .scaleProportionallyDown
    chevron.frame = NSRect(x: z(6), y: (h - z(12)) / 2, width: z(12), height: z(12))
    row.addSubview(chevron)

    let tone = t.swatch(ownerTones[spec.tone % ownerTones.count])
    let swatch = BoxView(bg: tone.withAlphaComponent(0.16), radius: z(7))
    swatch.frame = NSRect(x: z(26), y: (h - z(28)) / 2, width: z(28), height: z(28))
    swatch.addSubview(centeredGlyph(spec.initials, mono(11, .bold), tone, in: swatch.frame.size))
    row.addSubview(swatch)

    var right = w - z(6)
    if let ball = ballPill(spec.ball) {
        let pill = ownersPillView(ball, theme: t)
        pill.frame.origin = NSPoint(x: right - pill.frame.width, y: ((h - pill.frame.height) / 2).rounded())
        row.addSubview(pill)
        right = pill.frame.minX - z(8)
    }
    let textX = z(62), textW = max(0, right - textX)
    let name = NSMutableAttributedString(string: spec.name, attributes: [.font: sys(13, .semibold), .foregroundColor: t.txt])
    if spec.isPersonal {
        name.append(NSAttributedString(string: " · personal", attributes: [.font: sys(11.5), .foregroundColor: t.txt3]))
    }
    let nameLabel = label("", sys(13, .semibold), t.txt)
    nameLabel.attributedStringValue = name
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.frame = NSRect(x: textX, y: z(5), width: textW, height: z(17))
    row.addSubview(nameLabel)

    let counts = label("", sys(11.5), t.txt3)
    counts.attributedStringValue = countsLine(spec.counts, theme: t)
    counts.lineBreakMode = .byTruncatingTail
    counts.frame = NSRect(x: textX, y: z(22), width: textW, height: z(15))
    row.addSubview(counts)
    return row
}

private func ballPill(_ ball: OwnersBall) -> OwnersPillSpec? {
    switch ball {
    case .you: return OwnersPillSpec(text: "your move", style: .yourMove)
    case .them: return OwnersPillSpec(text: "their move", style: .theirMove)
    case .nobody: return nil
    }
}

/// "2 ready · 1 waiting" with the numbers stronger, or "nothing open".
private func countsLine(_ parts: [OwnersCountPart], theme t: Theme) -> NSAttributedString {
    let line = NSMutableAttributedString()
    let word: [NSAttributedString.Key: Any] = [.font: sys(11.5), .foregroundColor: t.txt3]
    let number: [NSAttributedString.Key: Any] = [.font: sys(11.5, .medium), .foregroundColor: t.txt2]
    guard !parts.isEmpty else { return NSAttributedString(string: "nothing open", attributes: word) }
    for (index, part) in parts.enumerated() {
        if index > 0 { line.append(NSAttributedString(string: " · ", attributes: word)) }
        line.append(NSAttributedString(string: "\(part.count)", attributes: number))
        line.append(NSAttributedString(string: " \(part.word)", attributes: word))
    }
    return line
}

// MARK: Repo group label

/// A book icon, `owner/` + repo, and the open count at the right (`.g-label`).
func ownersGroupLabel(_ spec: OwnersGroupSpec, width w: CGFloat, theme t: Theme) -> FlippedView {
    let h = z(20)
    let view = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: h))
    let textY = z(4)
    let icon = NSImageView()
    icon.image = NSImage(systemSymbolName: "book.closed", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: z(9.5), weight: .regular))
    icon.contentTintColor = t.txt4
    icon.imageScaling = .scaleProportionallyDown
    icon.frame = NSRect(x: z(4), y: textY + z(2), width: z(12), height: z(12))
    view.addSubview(icon)
    let font = mono(11, .medium)
    let count = label("\(spec.openCount)", font, t.txt4, align: .right)
    count.frame = NSRect(x: w - z(4) - z(36), y: textY, width: z(36) + z(2), height: z(15))
    view.addSubview(count)
    let path = NSMutableAttributedString(string: "\(spec.owner)/", attributes: [.font: font, .foregroundColor: t.txt4])
    path.append(NSAttributedString(string: spec.repo, attributes: [.font: font, .foregroundColor: t.txt3]))
    let pathLabel = label("", font, t.txt3)
    pathLabel.attributedStringValue = path
    pathLabel.lineBreakMode = .byTruncatingTail
    pathLabel.frame = NSRect(x: z(20), y: textY, width: max(0, count.frame.minX - z(24)), height: z(15))
    view.addSubview(pathLabel)
    return view
}

// MARK: Card

/// An item card (`.card`): badge, key and pills on top; the title and "◆ N" below. Selected: accent
/// fill and outline. Related to the selection: a dashed outline.
func ownersCardView(_ spec: OwnersCardSpec, width w: CGFloat, theme t: Theme, onClick: @escaping () -> Void) -> ClickRow {
    let h = z(52)
    let card = ClickRow(bg: spec.selected ? t.accentbg : t.card, radius: z(7))
    card.hoverColor = spec.selected ? t.accentbg : t.hover
    card.frame = NSRect(x: 0, y: 0, width: w, height: h)
    card.onClick = onClick
    card.toolTip = spec.title
    if spec.related && !spec.selected {
        let outline = DashedOutlineView(color: t.accent.withAlphaComponent(0.55), lineWidth: 1, cornerRadius: z(7))
        outline.frame = card.bounds
        card.addSubview(outline)
    } else {
        card.layer?.borderWidth = 1
        card.layer?.borderColor = (spec.selected ? t.accent : t.cardbr).cgColor
    }

    let pad = z(9), topY = z(7), lineH = z(17)
    let badge = ownersBadgeView(spec.badge, theme: t)
    badge.frame.origin = NSPoint(x: pad, y: (topY + (lineH - badge.frame.height) / 2).rounded())
    card.addSubview(badge)
    let keyFont = mono(12, .semibold)
    let key = label(spec.shortKey, keyFont, t.txt)
    key.sizeToFit()
    let keyX = badge.frame.maxX + z(4)
    // Pills sit at the right; ones that would reach the key are left off (the demo clips them).
    var right = w - pad
    for pillSpec in spec.pills.reversed() {
        let pill = ownersPillView(pillSpec, theme: t)
        guard right - pill.frame.width > keyX + fitW(key) + z(4) || pillSpec == spec.pills.first else { continue }
        pill.frame.origin = NSPoint(x: right - pill.frame.width, y: topY)
        card.addSubview(pill)
        right = pill.frame.minX - z(4)
    }
    key.frame = NSRect(x: keyX, y: topY + (lineH - key.frame.height) / 2, width: min(fitW(key), max(0, right - keyX)),
                       height: key.frame.height)
    card.addSubview(key)

    let titleY = topY + lineH + z(3)
    var titleRight = w - pad
    if spec.sessions > 0 {
        let mark = label("◆ \(spec.sessions)", mono(10.5, .semibold),
                         spec.sessionNeedsYou ? t.swatch(.yellow) : t.accent, align: .right)
        mark.sizeToFit()
        let markW = fitW(mark)
        mark.frame = NSRect(x: titleRight - markW, y: titleY + (lineH - mark.frame.height) / 2, width: markW,
                            height: mark.frame.height)
        mark.toolTip = spec.sessions == 1 ? "1 linked session" : "\(spec.sessions) linked sessions"
        card.addSubview(mark)
        titleRight = mark.frame.minX - z(6)
    }
    let title = label(spec.title, sys(12.5), spec.isBlocked ? t.txt3 : t.txt2)
    title.frame = NSRect(x: pad - z(2), y: titleY, width: max(0, titleRight - pad + z(2)), height: lineH)
    card.addSubview(title)
    return card
}

// MARK: Ghost

/// "#480 sits under atlas-web#12" (`.ghost`): a click selects the item where it actually sits.
func ownersGhostRow(_ spec: OwnersGhostSpec, theme t: Theme, onClick: @escaping () -> Void) -> ClickRow {
    let text = label(spec.text, mono(11), t.txt4)
    text.sizeToFit()
    let row = ClickRow(radius: z(4))
    row.frame = NSRect(x: 0, y: 0, width: fitW(text) + z(4), height: z(16))
    text.frame = NSRect(x: z(2), y: (row.frame.height - text.frame.height) / 2, width: fitW(text), height: text.frame.height)
    row.addSubview(text)
    row.onClick = onClick
    row.onHoverChange = { [weak text] hovering in text?.textColor = hovering ? t.accent : t.txt4 }
    row.cursor = .pointingHand
    return row
}
