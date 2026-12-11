import AppKit
import Domain

/// What the detail panel's rows do. Owned by `OwnersSidebarView`, which forwards to Mission Control.
struct OwnersDetailActions {
    /// A related row whose item is on the board: select it.
    let select: (String) -> Void
    /// A related row whose item isn't on the board: open it on GitHub.
    let openOnGitHub: (String) -> Void
    /// A session row: focus that tile.
    let focusSession: (UUID) -> Void
    /// Pin the focused session to this item, or unpin it.
    let pin: () -> Void
    /// Stage 5 (blocker edits): when set, each "Blocked by" row gets a × that removes that blocker
    /// (its key), and the "Add blocker" control goes at the end of that section (`blockedBySection`).
    var removeBlocker: ((String) -> Void)?
}

/// The selected card's detail (the demo's `.expand`): whose move it is and why, the sessions on it and
/// on related items, what blocks it and what it blocks (or an epic's sub-issues), its epic, its linked
/// items, and where the links are stored. Sizes itself to its content for `width`.
final class OwnersDetailPanel: FlippedView {
    private let spec: OwnersDetailSpec
    private let theme: Theme
    private let actions: OwnersDetailActions
    private let inner: CGFloat
    private var y: CGFloat = 0

    init(_ spec: OwnersDetailSpec, width: CGFloat, theme t: Theme, actions: OwnersDetailActions) {
        self.spec = spec
        self.theme = t
        self.actions = actions
        self.inner = width - z(20)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        wantsLayer = true
        layer?.backgroundColor = t.card.cgColor
        layer?.borderColor = t.cardbr.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = z(7)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        y = z(10)
        addExplanation()
        sessionsSection()
        if let blockedBy = spec.blockedBy { blockedBySection(blockedBy) }
        if let blocks = spec.blocks {
            section("Blocks", count: blocks.count, rows: blocks, none: "It blocks nothing.")
        }
        if let sub = spec.subIssues { subIssuesSection(sub) }
        if let parent = spec.partOf { section("Part of", count: nil, rows: [parent], none: "") }
        if !spec.linked.isEmpty { section("Linked", count: nil, rows: spec.linked, none: "") }
        addSource()
        frame.size.height = y
    }

    // MARK: Pieces

    private func place(_ view: NSView, x: CGFloat = 0, gapAfter: CGFloat) {
        view.frame.origin = NSPoint(x: z(10) + x, y: y)
        addSubview(view)
        y += view.frame.height + gapAfter
    }

    /// A wrapping label sized to its text for the panel's inner width.
    private func paragraph(_ text: NSAttributedString, width: CGFloat) -> NSTextField {
        let l = label("", sys(12.5), theme.txt2, lines: 0)
        l.attributedStringValue = text
        l.preferredMaxLayoutWidth = width
        l.frame.size = NSSize(width: width, height: ceil(l.fittingSize.height))
        return l
    }

    private func addExplanation() {
        let text = NSMutableAttributedString(string: spec.explanation,
                                             attributes: [.font: sys(12.5), .foregroundColor: theme.txt2])
        let strong = min(spec.strongPrefix, (spec.explanation as NSString).length)
        if strong > 0 {
            text.addAttributes([.font: sys(12.5, .semibold), .foregroundColor: theme.txt], range: NSRange(location: 0, length: strong))
        }
        place(paragraph(text, width: inner), gapAfter: z(10))
    }

    private func heading(_ title: String, count: Int?) {
        let head = FlippedView(frame: NSRect(x: 0, y: 0, width: inner, height: z(14)))
        let l = trackedLabel(title.uppercased(), mono(10, .semibold), theme.txt3, kern: z(0.8))
        l.sizeToFit()
        l.frame.origin = .zero
        head.addSubview(l)
        if let count {
            let c = label("\(count)", mono(10, .semibold), theme.txt4)
            c.sizeToFit()
            c.frame.origin = NSPoint(x: l.frame.maxX + z(2), y: 0)
            head.addSubview(c)
        }
        place(head, gapAfter: z(4))
    }

    private func note(_ text: String) {
        let l = label(text, sys(12), theme.txt4, lines: 0)
        l.preferredMaxLayoutWidth = inner
        l.frame.size = NSSize(width: inner, height: ceil(l.fittingSize.height))
        place(l, gapAfter: z(4))
    }

    /// Close a section: the demo's 10pt between sections (rows already left 4).
    private func endSection() { y += z(6) }

    // MARK: Sections

    private func sessionsSection() {
        heading("Sessions", count: spec.ownSessions)
        if spec.ownSessions == 0 { note("No session works on it.") }
        for session in spec.sessions { place(sessionRow(session), x: -z(4), gapAfter: z(2)) }
        if let pin = spec.pinTitle {
            y += z(2)
            place(button(pin, action: actions.pin), gapAfter: z(4))
        }
        endSection()
    }

    private func blockedBySection(_ rows: [OwnersRelationRowSpec]) {
        heading("Blocked by", count: rows.count)
        if rows.isEmpty { note("Nothing blocks it.") }
        for row in rows { place(relationRow(row, remove: actions.removeBlocker), x: -z(4), gapAfter: z(2)) }
        // Stage 5: the "Add blocker" control goes here.
        endSection()
    }

    private func section(_ title: String, count: Int?, rows: [OwnersRelationRowSpec], none: String) {
        heading(title, count: count)
        if rows.isEmpty, !none.isEmpty { note(none) }
        for row in rows { place(relationRow(row, remove: nil), x: -z(4), gapAfter: z(2)) }
        endSection()
    }

    private func subIssuesSection(_ sub: OwnersSubIssuesSpec) {
        heading("Sub-issues", count: sub.total)
        let progress = FlippedView(frame: NSRect(x: 0, y: 0, width: inner, height: z(16)))
        let trackW = min(z(160), inner * 0.5)
        let track = BoxView(bg: theme.line2, radius: z(3))
        track.layer?.masksToBounds = true
        track.frame = NSRect(x: 0, y: (z(16) - z(5)) / 2, width: trackW, height: z(5))
        let fill = BoxView(bg: theme.swatch(.green))
        fill.frame = NSRect(x: 0, y: 0, width: trackW * CGFloat(sub.done) / CGFloat(max(1, sub.total)), height: z(5))
        track.addSubview(fill)
        progress.addSubview(track)
        let text = label("\(sub.done) of \(sub.total) done · \(sub.openOnBoard) open", sys(11.5), theme.txt3)
        text.frame = NSRect(x: trackW + z(8), y: 0, width: inner - trackW - z(8), height: z(16))
        progress.addSubview(text)
        place(progress, gapAfter: z(4))
        for row in sub.rows { place(relationRow(row, remove: nil), x: -z(4), gapAfter: z(2)) }
        if sub.moreOnGitHub > 0 { note("\(sub.moreOnGitHub) more on GitHub") }
        endSection()
    }

    private func addSource() {
        let line = BoxView(bg: theme.line)
        line.frame = NSRect(x: 0, y: 0, width: inner, height: 1)
        place(line, gapAfter: z(8))
        let text = NSAttributedString(string: "Stored on GitHub: blockedBy, blocking, sub-issues. Bosun keeps no copy.",
                                      attributes: [.font: sys(11), .foregroundColor: theme.txt4])
        place(paragraph(text, width: inner), gapAfter: z(10))
    }

    // MARK: Rows

    /// A session (`.sess-row`): status mark, tile title, and why it's here; a click focuses the tile.
    private func sessionRow(_ session: OwnersSessionRowSpec) -> ClickRow {
        let w = inner + z(8), h = z(24)
        let row = ClickRow(radius: z(5))
        row.hoverColor = theme.hover
        row.frame = NSRect(x: 0, y: 0, width: w, height: h)
        row.onClick = { [actions] in actions.focusSession(session.id) }
        row.toolTip = "Focus \(session.title)"
        let mark = ownersSessionMark(session.activity, theme: theme)
        mark.frame.origin = NSPoint(x: z(6), y: (h - z(8)) / 2)
        row.addSubview(mark)
        let why = label(session.label, sys(11), theme.txt3, align: .right)
        why.sizeToFit()
        let whyW = min(fitW(why), w * 0.5)
        why.frame = NSRect(x: w - z(6) - whyW, y: (h - why.frame.height) / 2, width: whyW, height: why.frame.height)
        row.addSubview(why)
        let who = label(session.title, mono(11.5, .medium), theme.txt)
        who.sizeToFit()
        who.frame = NSRect(x: z(20), y: (h - who.frame.height) / 2, width: max(0, why.frame.minX - z(26)),
                           height: who.frame.height)
        row.addSubview(who)
        return row
    }

    /// A related item (`.rel-link`): badge, key, title and its state pill. A click selects it when it is
    /// on the board, else opens it on GitHub. `remove` adds the Stage 5 ×.
    private func relationRow(_ rel: OwnersRelationRowSpec, remove: ((String) -> Void)?) -> NSView {
        let w = inner + z(8), h = z(24)
        let removeW: CGFloat = remove == nil ? 0 : z(24)
        let container = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        let row = ClickRow(radius: z(5))
        row.hoverColor = theme.hover
        row.frame = NSRect(x: 0, y: 0, width: w - removeW, height: h)
        row.onClick = { [actions] in rel.onBoard ? actions.select(rel.key) : actions.openOnGitHub(rel.key) }
        row.toolTip = rel.onBoard ? rel.title : "Open \(rel.key) on GitHub"
        let badge = ownersBadgeView(rel.badge, theme: theme)
        badge.frame.origin = NSPoint(x: z(6), y: ((h - badge.frame.height) / 2).rounded())
        row.addSubview(badge)
        let key = label(rel.shortKey, mono(11.5, .semibold), theme.txt)
        key.sizeToFit()
        key.frame = NSRect(x: badge.frame.maxX + z(4), y: (h - key.frame.height) / 2, width: fitW(key),
                           height: key.frame.height)
        row.addSubview(key)
        var right = row.frame.width - z(6)
        if let pillSpec = rel.pill {
            let pill = ownersPillView(pillSpec, theme: theme)
            pill.frame.origin = NSPoint(x: right - pill.frame.width, y: ((h - pill.frame.height) / 2).rounded())
            row.addSubview(pill)
            right = pill.frame.minX - z(6)
        }
        let title = label(rel.title, sys(12), theme.txt2)
        title.sizeToFit()
        title.frame = NSRect(x: key.frame.maxX + z(2), y: (h - title.frame.height) / 2,
                             width: max(0, right - key.frame.maxX - z(2)), height: title.frame.height)
        row.addSubview(title)
        container.addSubview(row)
        if let remove {
            let x = ClickRow(radius: z(5))
            x.hoverColor = theme.hover
            x.frame = NSRect(x: w - removeW, y: (h - z(22)) / 2, width: z(22), height: z(22))
            x.toolTip = "Remove this blocker"
            x.onClick = { remove(rel.key) }
            x.addSubview(centeredGlyph("×", sys(14), theme.txt4, in: x.frame.size))
            container.addSubview(x)
        }
        return container
    }

    /// The demo's `.btn`: bordered, on the bar color.
    private func button(_ title: String, action: @escaping () -> Void) -> ClickRow {
        let font = sys(11.5)
        let w = fitW(title, font) + z(14), h = z(26)
        let button = ClickRow(bg: theme.bar, radius: z(5))
        button.hoverColor = theme.hover
        button.layer?.borderWidth = 1
        button.layer?.borderColor = theme.line2.cgColor
        button.frame = NSRect(x: 0, y: 0, width: w, height: h)
        button.onClick = action
        let l = label(title, font, theme.txt, align: .center)
        l.sizeToFit()
        l.frame = NSRect(x: 0, y: ((h - l.frame.height) / 2).rounded(), width: w, height: l.frame.height)
        button.addSubview(l)
        return button
    }
}
