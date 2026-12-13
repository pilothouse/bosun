import AppKit
import Domain

/// Mission Control's control bar (the Owners demo's `.mc-bar`). Left to right: view (Grid · Focus) in
/// a segmented control, layout presets drawn as outlined grid glyphs (Grid only), the activity filter
/// with live counts and the "Needs you" ▾ menu, the waiting sessions as amber chips (#135), then —
/// right-aligned — the repo scope chip (when narrowed), the pager (only when there's more than one
/// page) and the options menu. Built once; `update` re-styles in place and is a no-op when nothing
/// changed. When the bar is too narrow for every preset it folds them all into the ▾ menu (compact),
/// so the left and right groups never collide. The waiting chips only take the space left between the
/// two groups; the ones that don't fit fold into a "+N" that opens the "Needs you" menu. They live here
/// rather than in a strip of their own so a bell never moves or resizes a tile.
final class MissionBarView: FlippedView {

    /// A session that rang the bell, as its chip and menu item show it.
    struct Waiting: Equatable {
        let id: UUID
        let title: String
    }

    struct State: Equatable {
        let view: MissionView
        let preset: MissionLayoutPreset
        /// What `auto` resolved to — outlined so the user sees the shape Auto picked.
        let resolved: MissionLayoutPreset
        let filter: MissionFilter
        let counts: [Int]   // all, working, attention
        /// Every session waiting for the user, in tile order (also when the filter or scope hides it).
        let waiting: [Waiting]
        let page: Int
        let pageCount: Int
        /// Fixed presets whose tiles would be narrower/shorter than a usable terminal in this area.
        let cramped: Set<MissionLayoutPreset>
        let repoTitle: String?
        let themeKey: String
        let scale: CGFloat
    }

    var onView: ((MissionView) -> Void)?
    var onPreset: ((MissionLayoutPreset) -> Void)?
    var onFilter: ((MissionFilter) -> Void)?
    var onPage: ((Int) -> Void)?
    var onClearRepo: (() -> Void)?
    /// Asks the owner to show the options menu anchored under the given view.
    var onOptions: ((NSView) -> Void)?
    /// Jump to a waiting session (its chip or its "Needs you" menu item was clicked).
    var onJump: ((UUID) -> Void)?
    /// Jump to the next waiting session (the menu's "Next Waiting Session", same as ⌃⌘J).
    var onJumpNext: (() -> Void)?

    /// Unscaled spacing, from the demo's CSS: bar padding and gap between groups, and the gap between
    /// buttons inside a group.
    private static let edge: CGFloat = 12
    private static let groupGap: CGFloat = 12
    private static let buttonGap: CGFloat = 2
    private static let pillHeight: CGFloat = 22
    /// The segmented control is 1pt border + 2pt padding around its buttons.
    private static let segmentHeight: CGFloat = 26
    private static let segmentInset: CGFloat = 3
    /// Waiting chips: height, gap between them, and the widest one (a long title truncates).
    private static let chipHeight: CGFloat = 20
    private static let chipGap: CGFloat = 6
    private static let chipMaxWidth: CGFloat = 220

    private let segment = BoxView()
    private let viewPills = MissionView.allCases.map { _ in MissionPill(style: .segment) }
    /// The dense presets (#107) share one button with a menu, so the bar still fits the minimum
    /// window width with the pager showing.
    static let densePresets: [MissionLayoutPreset] = [.fourByThree, .fiveByThree, .fourByFour, .fourByFive]
    private let presetButtons = MissionLayoutPreset.allCases
        .filter { !MissionBarView.densePresets.contains($0) }
        .map { MissionPresetButton(preset: $0) }
    /// Shows the dense preset in use (or the one Auto picked), else 4×3; a click opens the dense menu.
    /// While compact it shows the layout on screen and its menu holds every preset.
    private let denseButton = MissionPresetButton(preset: .fourByThree, showsMenu: true)
    private let filterPills = MissionFilter.allCases.map { _ in MissionPill(style: .bar) }
    /// The ▾ right after "Needs you N": a menu of every waiting session (the pill itself filters).
    private let needsYouMenu = MissionPill(style: .bar)
    /// One amber chip per waiting session, rebuilt only when the sessions, theme or zoom change.
    private var waitingChips: [ClickRow] = []
    /// "+N" after the chips that fit; opens the same menu as the ▾.
    private let moreChip = MissionPill(style: .bar)
    private let repoChip = MissionPill(style: .bar)
    private let previousPage = MissionPill(style: .bar)
    private let pageLabel = label("", mono(11.5, .medium), .gray, align: .center)
    private let nextPage = MissionPill(style: .bar)
    private let optionsPill = MissionPill(style: .bar)
    private let line = BoxView()
    private var state: State?
    private var theme = Theme.operatorTheme
    private var widths: [ObjectIdentifier: CGFloat] = [:]
    /// Every preset folded into the ▾ menu because the bar is too narrow for them (Grid only).
    private var compact = false
    /// Numbered page chips that replace the page label while a tile is dragged (#111): drop on one to
    /// move the tile to that page, or hover it to flip there. Pooled; nil `dropPages` hides them.
    private var dropChips: [MissionPill] = []
    private var dropPages: Int?
    private var dropCurrent = 0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for (pill, view) in zip(viewPills, MissionView.allCases) {
            pill.onClick = { [weak self] in self?.onView?(view) }
            pill.toolTip = "⌃⌘\((MissionView.allCases.firstIndex(of: view) ?? 0) + 1)"
        }
        for button in presetButtons {
            // Capture the preset value, not `button`: the closure is stored on that button.
            let preset = button.preset
            button.onClick = { [weak self] in self?.onPreset?(preset) }
        }
        denseButton.onClick = { [weak self] in self?.showDenseMenu() }
        for (pill, filter) in zip(filterPills, MissionFilter.allCases) {
            pill.onClick = { [weak self] in self?.onFilter?(filter) }
        }
        needsYouMenu.onClick = { [weak self] in
            guard let self else { return }
            self.showNeedsYouMenu(from: self.needsYouMenu)
        }
        needsYouMenu.toolTip = "Sessions waiting for you (⌃⌘J jumps to the next)"
        moreChip.onClick = { [weak self] in
            guard let self else { return }
            self.showNeedsYouMenu(from: self.moreChip)
        }
        moreChip.toolTip = "More sessions waiting for you"
        moreChip.isHidden = true
        repoChip.onClick = { [weak self] in self?.onClearRepo?() }
        repoChip.toolTip = "Click to show all repos"
        previousPage.onClick = { [weak self] in self?.onPage?(-1) }
        previousPage.toolTip = "Previous page (⌃⌘↑)"
        nextPage.onClick = { [weak self] in self?.onPage?(1) }
        nextPage.toolTip = "Next page (⌃⌘↓)"
        optionsPill.onClick = { [weak self] in
            guard let self else { return }
            self.onOptions?(self.optionsPill)
        }
        optionsPill.toolTip = "Repo scope, grouping and tracker"
        addSubview(segment)   // behind the Grid · Focus pills
        (viewPills + filterPills).forEach(addSubview)
        presetButtons.forEach(addSubview)
        addSubview(denseButton)
        [needsYouMenu, moreChip, repoChip, previousPage, pageLabel, nextPage, optionsPill, line].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Which pager arrow (−1 / +1) is under `point` (this view's coordinates), for spring-loaded
    /// page flips while dragging a tile; nil when over neither or when there's only one page.
    func pageArrow(at point: NSPoint) -> Int? {
        if !previousPage.isHidden, previousPage.frame.insetBy(dx: -z(6), dy: -z(6)).contains(point) { return -1 }
        if !nextPage.isHidden, nextPage.frame.insetBy(dx: -z(6), dy: -z(6)).contains(point) { return 1 }
        return nil
    }

    /// Show the page chips for a drag across `count` pages (current page `current`, 0-based), or hide
    /// them with nil (#111).
    func showDropPages(_ count: Int?, current: Int) {
        dropPages = count
        dropCurrent = current
        while dropChips.count < (count ?? 0) {
            let chip = MissionPill(style: .bar)
            addSubview(chip)
            dropChips.append(chip)
        }
        for (index, chip) in dropChips.enumerated() {
            chip.isHidden = index >= (count ?? 0)
            guard !chip.isHidden else { continue }
            widths[ObjectIdentifier(chip)] = chip.update(title: "\(index + 1)", active: index == current, theme: theme)
            chip.toolTip = "Drop here to move the tile to page \(index + 1)"
        }
        pageLabel.isHidden = count != nil || nextPage.isHidden
        needsLayout = true
    }

    /// The page (0-based) whose chip is under `point` (this view's coordinates) during a drag, or nil.
    func dropPage(at point: NSPoint) -> Int? {
        guard dropPages != nil else { return nil }
        return dropChips.indices.first { index in
            !dropChips[index].isHidden && dropChips[index].frame.insetBy(dx: -z(2), dy: -z(6)).contains(point)
        }
    }

    /// Highlight the chip a dragged tile is over (it flips to that page after a short delay).
    func highlightDropPage(_ page: Int?) {
        for (index, chip) in dropChips.enumerated() where !chip.isHidden {
            chip.tint(index == page ? theme.swatch(.yellow) : index == dropCurrent ? theme.accent : theme.txt3)
        }
    }

    /// Highlight the arrow a dragged tile is hovering (it flips the page after a short delay).
    func highlightArrow(_ direction: Int?) {
        previousPage.tint(direction == -1 ? theme.swatch(.yellow) : theme.txt3)
        nextPage.tint(direction == 1 ? theme.swatch(.yellow) : theme.txt3)
    }

    func update(_ next: State, theme t: Theme) {
        guard next != state else { return }
        let rebuildChips = next.waiting != state?.waiting || next.themeKey != state?.themeKey
            || next.scale != state?.scale
        state = next
        theme = t
        layer?.backgroundColor = t.win.cgColor
        line.style(bg: t.line)
        segment.style(bg: t.card, border: t.cardbr)
        segment.layer?.borderWidth = 1
        segment.layer?.cornerRadius = z(7)
        func set(_ pill: MissionPill, _ text: String, _ active: Bool) {
            widths[ObjectIdentifier(pill)] = pill.update(title: text, active: active, theme: t)
        }
        for (pill, view) in zip(viewPills, MissionView.allCases) { set(pill, view.rawValue.capitalized, next.view == view) }
        let labels = ["All", "Working", "Needs you"]
        for (index, (pill, filter)) in zip(filterPills, MissionFilter.allCases).enumerated() {
            set(pill, "\(labels[index]) \(next.counts[index])", next.filter == filter)
        }
        // "Needs you" always reads amber, as in the demo, unless it is the active filter (accent).
        if next.filter != .attention { filterPills[2].tint(t.swatch(.yellow)) }
        set(needsYouMenu, "▾", false)
        needsYouMenu.tint(next.waiting.isEmpty ? t.txt4 : t.swatch(.yellow))
        if rebuildChips { buildWaitingChips(next.waiting, theme: t) }
        for button in presetButtons {
            let cramped = next.cramped.contains(button.preset)
            button.update(active: next.preset == button.preset,
                          resolved: next.preset == .auto && next.resolved == button.preset,
                          cramped: cramped, theme: t)
            button.toolTip = button.preset == .auto
                ? "Auto — picks the biggest grid that keeps terminals usable (now \(next.resolved.title))"
                : "\(button.preset.title) — \(button.preset.shape.map { $0.columns * $0.rows } ?? 0) per page"
                    + (cramped ? " (cramped here: terminals under 64×16)" : "")
        }
        updateDenseButton(next, theme: t)
        repoChip.isHidden = next.repoTitle == nil
        if let repo = next.repoTitle { set(repoChip, "\(repo)  ✕", true) }
        let paged = next.view == .grid && next.pageCount > 1
        [previousPage, pageLabel, nextPage].forEach { $0.isHidden = !paged }
        if dropPages != nil { pageLabel.isHidden = true }   // the drag's page chips stand in for it (#111)
        set(previousPage, "‹", false)
        set(nextPage, "›", false)
        pageLabel.stringValue = "\(next.page + 1) / \(next.pageCount)"
        pageLabel.font = mono(11.5, .medium)
        pageLabel.textColor = t.txt2
        set(optionsPill, "options ▾", false)
        needsLayout = true
    }

    /// The ▾ button shows the dense preset that matters right now: the one picked, else the one Auto
    /// resolved to, else 4×3 as a neutral icon. While compact it shows the layout on screen instead,
    /// since every preset is in its menu.
    private func updateDenseButton(_ next: State, theme t: Theme) {
        if compact {
            let auto = next.preset == .auto
            denseButton.preset = auto ? next.resolved : next.preset
            denseButton.update(active: !auto, resolved: auto, cramped: false, theme: t)
            denseButton.toolTip = "Layout: " + (auto ? "Auto (now \(next.resolved.title))" : next.preset.title)
            return
        }
        let dense = Self.densePresets
        let picked = dense.contains(next.preset)
        let autoDense = next.preset == .auto && dense.contains(next.resolved)
        denseButton.preset = picked ? next.preset : autoDense ? next.resolved : .fourByThree
        denseButton.update(active: picked, resolved: autoDense,
                           cramped: !picked && dense.allSatisfy(next.cramped.contains), theme: t)
        denseButton.toolTip = "More tiles per page: " + dense.map(\.title).joined(separator: ", ")
    }

    /// The dense presets as a menu under their button (every preset while compact); cramped ones say
    /// so, like the buttons' tooltips.
    private func showDenseMenu() {
        let menu = NSMenu()
        let presets = compact ? MissionLayoutPreset.allCases : Self.densePresets
        for preset in presets {
            if compact, preset == Self.densePresets.first { menu.addItem(.separator()) }
            let item = NSMenuItem(title: menuTitle(preset), action: #selector(pickDensePreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = state?.preset == preset ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: denseButton.bounds.maxY + z(4)), in: denseButton)
    }

    private func menuTitle(_ preset: MissionLayoutPreset) -> String {
        guard let shape = preset.shape else { return "Auto — now \(state?.resolved.title ?? "")" }
        let cramped = state?.cramped.contains(preset) == true ? "  (cramped here)" : ""
        return "\(preset.title) — \(shape.columns * shape.rows) per page\(cramped)"
    }

    @objc private func pickDensePreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let preset = MissionLayoutPreset(rawValue: raw) else { return }
        onPreset?(preset)
    }

    // MARK: Waiting sessions (#135)

    /// One amber chip per waiting session (dot + title, like a tile's "needs you" mark); a click jumps
    /// there. Sized here, placed by `layoutWaiting`.
    private func buildWaitingChips(_ waiting: [Waiting], theme t: Theme) {
        waitingChips.forEach { $0.removeFromSuperview() }
        let yellow = t.swatch(.yellow)
        let font = mono(11, .medium)
        let height = z(Self.chipHeight)
        waitingChips = waiting.map { session in
            // 8pt padding, a 6pt dot and a 4pt gap before the text; the label's own inset is in fitW.
            let width = min(fitW(session.title, font) + z(24), z(Self.chipMaxWidth))
            let chip = ClickRow(bg: yellow.withAlphaComponent(0.14), radius: z(5))
            chip.hoverColor = yellow.withAlphaComponent(0.24)
            chip.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let dot = Dot(yellow, z(6))
            dot.frame.origin = NSPoint(x: z(8), y: ((height - z(6)) / 2).rounded())
            chip.addSubview(dot)
            let title = label(session.title, font, t.txt)
            title.sizeToFit()
            title.frame = NSRect(x: z(18), y: ((height - title.frame.height) / 2).rounded(), width: width - z(24),
                                 height: title.frame.height)
            chip.addSubview(title)
            chip.toolTip = "\(session.title) needs you — click to go there"
            chip.onClick = { [weak self] in self?.onJump?(session.id) }
            addSubview(chip)
            return chip
        }
        needsLayout = true
    }

    /// The waiting sessions as a menu under `anchor` (the ▾ or the "+N"): every one of them, then
    /// "Next Waiting Session" with its ⌃⌘J shortcut.
    private func showNeedsYouMenu(from anchor: NSView) {
        let waiting = state?.waiting ?? []
        let menu = NSMenu()
        menu.autoenablesItems = false
        let head = NSMenuItem(title: waiting.isEmpty ? "Nobody is waiting for you" : "Waiting for you",
                              action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for session in waiting {
            let item = NSMenuItem(title: session.title, action: #selector(pickWaiting(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = session.id
            menu.addItem(item)
        }
        if !waiting.isEmpty {
            menu.addItem(.separator())
            let next = NSMenuItem(title: "Next Waiting Session", action: #selector(pickNextWaiting), keyEquivalent: "j")
            next.keyEquivalentModifierMask = [.control, .command]
            next.target = self
            menu.addItem(next)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + z(4)), in: anchor)
    }

    @objc private func pickWaiting(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        onJump?(id)
    }

    @objc private func pickNextWaiting() { onJumpNext?() }

    // MARK: Layout

    private func width(of view: NSView, or fallback: CGFloat) -> CGFloat { widths[ObjectIdentifier(view)] ?? z(fallback) }

    /// Width of the Grid · Focus segmented control.
    private var segmentWidth: CGFloat {
        viewPills.reduce(z(Self.segmentInset * 2) - z(Self.buttonGap)) { $0 + width(of: $1, or: 44) + z(Self.buttonGap) }
    }

    /// Width of the preset buttons, all of them or only the ▾ button.
    private func presetsWidth(compact folded: Bool) -> CGFloat {
        let shown = folded ? [] : presetButtons
        return shown.reduce(denseButton.preferredWidth) { $0 + $1.preferredWidth + z(Self.buttonGap) }
    }

    /// The filter pills plus the "Needs you" ▾ after them.
    private var filtersWidth: CGFloat {
        filterPills.reduce(width(of: needsYouMenu, or: 22)) { $0 + width(of: $1, or: 50) + z(Self.buttonGap) }
    }

    override func layout() {
        super.layout()
        line.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        let grid = state?.view == .grid
        let rightStart = layoutRight()
        // The waiting chips are left out on purpose: they take what's left and never fold the presets.
        let full = z(Self.edge) + segmentWidth + z(Self.groupGap) + presetsWidth(compact: false) + z(Self.groupGap)
            + filtersWidth + z(Self.groupGap)
        let fold = grid && full > rightStart
        if fold != compact {
            compact = fold
            if let state { updateDenseButton(state, theme: theme) }
        }
        presetButtons.forEach { $0.isHidden = !grid || compact }
        denseButton.isHidden = !grid
        let leftEnd = layoutLeft(grid: grid)
        layoutWaiting(from: leftEnd + z(Self.groupGap), to: rightStart - z(Self.groupGap))
    }

    /// The waiting chips that fit between `start` and `end`, in order, then "+N" for the rest
    /// (`MissionAttentionPolicy` decides how many). Nothing here can move the left or right group.
    private func layoutWaiting(from start: CGFloat, to end: CGFloat) {
        let gap = z(Self.chipGap)
        // Room for the widest "+N" it could need, so the count never outgrows its slot.
        let moreWidth = fitW("+\(waitingChips.count)", MissionPill.Style.bar.font) + z(MissionPill.Style.bar.padding * 2)
        let fit = MissionAttentionPolicy.chipsThatFit(widths: waitingChips.map { Double($0.frame.width) },
                                                      available: Double(end - start), gap: Double(gap),
                                                      moreWidth: Double(moreWidth))
        var x = start
        for (index, chip) in waitingChips.enumerated() {
            chip.isHidden = index >= fit.shown
            guard !chip.isHidden else { continue }
            chip.frame.origin = NSPoint(x: x, y: centredY(chip.frame.height))
            x += chip.frame.width + gap
        }
        moreChip.isHidden = !fit.showsMore
        guard fit.showsMore else { return }
        let width = moreChip.update(title: "+\(waitingChips.count - fit.shown)", active: false, theme: theme)
        moreChip.tint(theme.swatch(.yellow))
        moreChip.frame = NSRect(x: x, y: centredY(z(Self.pillHeight)), width: width, height: z(Self.pillHeight))
    }

    /// The vertical origin that centres `height` in the bar above its bottom line.
    private func centredY(_ height: CGFloat) -> CGFloat { ((bounds.height - 1 - height) / 2).rounded() }

    /// Grid · Focus, then the presets (Grid only), then the filters and the "Needs you" ▾, from the left
    /// edge. Returns where the left group ends (its rightmost x).
    private func layoutLeft(grid: Bool) -> CGFloat {
        let h = z(Self.pillHeight), y = centredY(h)
        var x = z(Self.edge)
        segment.frame = NSRect(x: x, y: centredY(z(Self.segmentHeight)), width: segmentWidth, height: z(Self.segmentHeight))
        x += z(Self.segmentInset)
        let segmentPillH = z(Self.segmentHeight - Self.segmentInset * 2)
        for pill in viewPills {
            let w = width(of: pill, or: 44)
            pill.frame = NSRect(x: x, y: centredY(segmentPillH), width: w, height: segmentPillH)
            x += w + z(Self.buttonGap)
        }
        x = segment.frame.maxX + z(Self.groupGap)
        func place(_ view: NSView, width: CGFloat) {
            view.frame = NSRect(x: x, y: y, width: width, height: h)
            x += width + z(Self.buttonGap)
        }
        if grid {
            if !compact { presetButtons.forEach { place($0, width: $0.preferredWidth) } }
            place(denseButton, width: denseButton.preferredWidth)
            x += z(Self.groupGap) - z(Self.buttonGap)
        }
        for pill in filterPills { place(pill, width: width(of: pill, or: 50)) }
        place(needsYouMenu, width: width(of: needsYouMenu, or: 22))
        return needsYouMenu.frame.maxX
    }

    /// Options, the pager (or the drag's page chips) and the repo chip, from the right edge. Returns
    /// where the right group starts (its leftmost x).
    private func layoutRight() -> CGFloat {
        let h = z(Self.pillHeight), y = centredY(h)
        var right = bounds.width - z(Self.edge)
        var start = right
        func placeRight(_ view: NSView, width: CGFloat, gap: CGFloat = z(Self.buttonGap)) {
            right -= width
            view.frame = NSRect(x: right, y: y, width: width, height: h)
            start = right
            right -= gap
        }
        placeRight(optionsPill, width: width(of: optionsPill, or: 70), gap: z(Self.groupGap))
        if !nextPage.isHidden, let pages = dropPages {
            // Mid-drag: ‹ 1 2 3 › — the chips are drop targets (#111).
            placeRight(nextPage, width: z(24))
            // 28pt for a one-digit page, so scripts can aim at a chip before the drag reveals it.
            for chip in dropChips.prefix(pages).reversed() {
                placeRight(chip, width: max(z(28), width(of: chip, or: 28)))
            }
            placeRight(previousPage, width: z(24), gap: z(Self.groupGap))
        } else if !nextPage.isHidden {
            placeRight(nextPage, width: z(24))
            pageLabel.sizeToFit()
            let labelW = max(z(44), pageLabel.frame.width + z(8))
            right -= labelW
            pageLabel.frame = NSRect(x: right, y: centredY(pageLabel.frame.height), width: labelW,
                                     height: pageLabel.frame.height)
            right -= z(Self.buttonGap)
            placeRight(previousPage, width: z(24), gap: z(Self.groupGap))
        }
        if !repoChip.isHidden { placeRight(repoChip, width: width(of: repoChip, or: 120), gap: z(Self.groupGap)) }
        return start
    }
}

extension MissionLayoutPreset {
    /// Display name: the literal shape ("2×2"), or "Auto".
    var title: String {
        guard let shape else { return "Auto" }
        return shape.columns == 1 && shape.rows == 1 ? "1" : "\(shape.columns)×\(shape.rows)"
    }
}

/// A layout preset button (the demo's `.lay`): an outlined 18×14 glyph of the grid shape, so the icon
/// *is* the layout you get — accent outline and cells when in use, a dashed accent outline for the
/// shape Auto picked, quiet otherwise. Auto shows the word.
final class MissionPresetButton: FlippedView {
    /// A `var` only for the ▾ button, which shows whichever shape is relevant.
    var preset: MissionLayoutPreset { didSet { if oldValue != preset { needsDisplay = true } } }
    /// Draws a small "▾" after the icon: a click opens a menu instead of picking `preset` (#107).
    let showsMenu: Bool
    var onClick: (() -> Void)?
    private var active = false
    private var resolved = false
    /// Dimmed (still clickable) when the shape would make terminals too small in this area.
    private var cramped = false
    private var hovering = false
    private var theme = Theme.operatorTheme
    private var tracking: NSTrackingArea?

    init(preset: MissionLayoutPreset, showsMenu: Bool = false) {
        self.preset = preset
        self.showsMenu = showsMenu
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The width the bar gives this button: the word for Auto, the glyph (plus ▾) otherwise.
    var preferredWidth: CGFloat {
        if showsMenu { return z(34) }
        guard preset.shape == nil else { return z(22) }
        return ceil(("Auto" as NSString).size(withAttributes: [.font: mono(11.5)]).width) + z(10)
    }

    func update(active: Bool, resolved: Bool, cramped: Bool, theme t: Theme) {
        self.active = active
        self.resolved = resolved
        self.cramped = cramped
        alphaValue = cramped && !active ? 0.4 : 1
        theme = t
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = theme
        if hovering {
            t.hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: z(5), yRadius: z(5)).fill()
        }
        guard let shape = preset.shape else {
            let ink = active ? t.accent : t.txt4
            let text = NSAttributedString(string: "Auto", attributes: [.font: mono(11.5), .foregroundColor: ink])
            let size = text.size()
            text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
            return
        }
        let mark = showsMenu ? z(9) : 0
        let glyph = NSRect(x: ((bounds.width - z(18) - mark) / 2).rounded(), y: ((bounds.height - z(14)) / 2).rounded(),
                           width: z(18), height: z(14))
        let ink = active || resolved ? t.accent : t.txt5
        let outline = NSBezierPath(roundedRect: glyph.insetBy(dx: 0.5, dy: 0.5), xRadius: z(3), yRadius: z(3))
        outline.lineWidth = 1
        if resolved && !active { outline.setLineDash([2, 1], count: 2, phase: 0) }
        ink.setStroke()
        outline.stroke()
        if showsMenu {
            let menuMark = NSAttributedString(string: "▾", attributes: [.font: sys(8), .foregroundColor: active ? t.accent : t.txt4])
            let size = menuMark.size()
            menuMark.draw(at: NSPoint(x: glyph.maxX + z(2), y: (bounds.height - size.height) / 2))
        }
        // Cells sit 1pt inside the 1pt border, 1pt apart; five rows or columns need a tighter gap.
        let cells = glyph.insetBy(dx: z(2), dy: z(2))
        let gap: CGFloat = max(shape.columns, shape.rows) >= 4 ? 0.5 : z(1)
        let cellW = (cells.width - gap * CGFloat(shape.columns - 1)) / CGFloat(shape.columns)
        let cellH = (cells.height - gap * CGFloat(shape.rows - 1)) / CGFloat(shape.rows)
        let radius = min(1, cellW / 2, cellH / 2)
        (resolved && !active ? t.accent.withAlphaComponent(0.7) : ink).setFill()
        for row in 0..<shape.rows {
            for column in 0..<shape.columns {
                let cell = NSRect(x: cells.minX + CGFloat(column) * (cellW + gap), y: cells.minY + CGFloat(row) * (cellH + gap),
                                  width: cellW, height: cellH)
                NSBezierPath(roundedRect: cell, xRadius: radius, yRadius: radius).fill()
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// Mission Control's bottom bar (the demo's `.statusbar`): where you are ("Sessions 5–8 of 12 · page
/// 2/3 · 2×2"), a short-lived message, and the shortcuts. Updated in place.
final class MissionStatusView: FlippedView {
    /// How long a `flash` message stays.
    private static let messageSeconds: TimeInterval = 7
    private let position = label("", mono(11), .gray)
    private let message = label("", mono(11), .gray)
    private let hints = label("", mono(11), .gray, align: .right)
    private let line = BoxView()
    private var last: [String] = []
    private var clearMessage: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        message.isHidden = true
        [position, message, hints, line].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }

    func update(position text: String, hints hintText: String, theme t: Theme) {
        let next = [text, hintText, t.key, "\(uiScale)"]
        guard next != last else { return }
        last = next
        layer?.backgroundColor = t.win.cgColor
        line.style(bg: t.line)
        position.stringValue = text
        position.font = mono(11)
        position.textColor = t.txt3
        message.font = mono(11)
        message.textColor = t.accent
        hints.stringValue = hintText
        hints.font = mono(11)
        hints.textColor = t.txt4
        needsLayout = true
    }

    /// Show `text` in the accent color after the position for 7 s, replacing any message still up.
    func flash(_ text: String) {
        clearMessage?.cancel()
        message.stringValue = text
        message.isHidden = false
        needsLayout = true
        let clear = DispatchWorkItem { [weak self] in
            self?.message.stringValue = ""
            self?.message.isHidden = true
            self?.needsLayout = true
        }
        clearMessage = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.messageSeconds, execute: clear)
    }

    override func layout() {
        super.layout()
        line.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        let gap = z(16)
        position.sizeToFit()
        position.frame.origin = NSPoint(x: z(12), y: ((bounds.height - position.frame.height) / 2).rounded())
        var x = position.frame.maxX + gap
        let right = bounds.width - z(12)
        if !message.isHidden {
            message.sizeToFit()
            let w = max(0, min(message.frame.width, right - x))
            message.frame = NSRect(x: x, y: ((bounds.height - message.frame.height) / 2).rounded(), width: w,
                                   height: message.frame.height)
            x += w + gap
        }
        // The hints give way (truncated) before they ever cover the position or the message.
        hints.sizeToFit()
        let w = max(0, min(hints.frame.width, right - x))
        hints.frame = NSRect(x: right - w, y: ((bounds.height - hints.frame.height) / 2).rounded(), width: w,
                             height: hints.frame.height)
    }
}
