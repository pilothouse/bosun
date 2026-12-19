import AppKit
import Domain

/// The look a rail view was last styled for. Theme, zoom and width set every font, color and frame
/// that doesn't depend on the content, so a reused view restyles only when one of them changed.
private struct RailStyleKey: Equatable {
    let theme: String
    let scale: CGFloat
    let width: CGFloat
}

/// A connection row of the rail (the demo's `.r-row`): the icon box, the name over its host / path,
/// and the favorite star. The selected row has the hover fill and, unless the connection has a color
/// stripe, a 2pt accent bar (`.r-row.on`).
///
/// Rows are reused (#153): the rail keeps one per row near its viewport and `configure`s a spare one
/// for the row that scrolls in. The whole row, star aside, takes the mouse — a press that moves is a
/// drag, one that doesn't is a click — and its right-click menu is built as it opens. A click on the
/// star toggles the favorite; a right-click or Control-click on it opens the row's menu.
final class RailConnectionRow: FlippedView {
    private(set) var model: RailRowModel?
    var onPress: ((RailConnectionRow, NSEvent) -> Void)?
    var onDrag: ((RailConnectionRow, NSEvent) -> Void)?
    var onRelease: ((RailConnectionRow, NSEvent) -> Void)?
    var onToggleFavorite: ((RailConnectionRow) -> Void)?
    var menuProvider: ((RailConnectionRow) -> NSMenu?)?

    private let images: RailImageCache
    private let stripe = BoxView()
    private let selectionBar = BoxView()
    private let iconBox = BoxView()
    private let icon = NSImageView()
    private let nameLabel = label("", sys(12.5, .medium), .labelColor)
    private let metaLabel = label("", mono(10.5), .labelColor)
    private let starHit = RailStarButton()
    private let starLabel = label("", sys(11), .labelColor, align: .center)

    private var styledFor: RailStyleKey?
    private var theme: Theme?
    private var isSelected = false
    private var isPickedUp = false
    private var hoverColor: CGColor?
    private var baseColor: CGColor?
    private var tracking: NSTrackingArea?

    init(images: RailImageCache) {
        self.images = images
        super.init(frame: .zero)
        wantsLayer = true
        icon.imageScaling = .scaleProportionallyDown
        iconBox.addSubview(icon)
        starHit.addSubview(starLabel)
        starHit.onClick = { [weak self] in
            guard let self else { return }
            self.onToggleFavorite?(self)
        }
        starHit.menuProvider = { [weak self] in
            guard let self else { return nil }
            return self.menuProvider?(self)
        }
        // Under the content: the color stripe and the selection bar sit at the leading edge.
        for view in [stripe, selectionBar, iconBox, nameLabel, metaLabel, starHit] as [NSView] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Show `model`, selected or not, in theme `t` at `width`.
    func configure(_ model: RailRowModel, selected: Bool, theme t: Theme, width: CGFloat) {
        applyStyle(t, width: width)
        self.model = model
        let c = model.connection
        set(nameLabel, c.name)
        set(metaLabel, c.meta)
        icon.image = images.symbol(c.kind == .ssh ? "terminal" : "folder", pointSize: z(10), weight: .medium)
        set(starLabel, c.isFavorite ? "★" : "☆")
        starLabel.textColor = c.isFavorite ? t.accent : t.txt5
        // Connection color (#102): a solid leading stripe marks the connection, selected or not, in
        // place of the accent bar. No wash over the row, so the names read the same on every row.
        stripe.isHidden = c.color == nil
        if let color = c.color { stripe.layer?.backgroundColor = t.swatch(color).cgColor }
        isPickedUp = false
        layer?.shadowOpacity = 0
        setSelected(selected)
    }

    /// Restyle for a selection change: the hover fill, and the accent bar on an uncolored row.
    func setSelected(_ selected: Bool) {
        isSelected = selected
        selectionBar.isHidden = !(selected && model?.connection.color == nil)
        applyBase()
    }

    /// A dragged row looks picked up: a card fill and a drop shadow, until the drag ends.
    func setPickedUp(_ pickedUp: Bool) {
        isPickedUp = pickedUp
        if pickedUp {
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.35
            layer?.shadowRadius = z(8)
            layer?.shadowOffset = CGSize(width: 0, height: z(2))
            layer?.masksToBounds = false
        } else {
            layer?.shadowOpacity = 0
        }
        applyBase()
    }

    private func applyBase() {
        guard let t = theme else { return }
        baseColor = isPickedUp ? t.card.cgColor : (isSelected ? t.hover.cgColor : nil)
        layer?.backgroundColor = baseColor
    }

    private func applyStyle(_ t: Theme, width: CGFloat) {
        theme = t
        let key = RailStyleKey(theme: t.key, scale: uiScale, width: width)
        guard key != styledFor else { return }
        styledFor = key
        let h = z(44)
        frame.size = NSSize(width: width, height: h)
        hoverColor = t.hover.cgColor
        stripe.frame = NSRect(x: 0, y: 0, width: z(3), height: h)
        selectionBar.frame = NSRect(x: 0, y: 0, width: z(2), height: h)
        selectionBar.layer?.backgroundColor = t.accent.cgColor

        // The 22pt icon box (the demo's `.r-ico`): card fill, cardbr border, a 12pt SF Symbol.
        let box = z(22)
        iconBox.frame = NSRect(x: z(16), y: ((h - box) / 2).rounded(), width: box, height: box)
        iconBox.layer?.backgroundColor = t.card.cgColor
        iconBox.layer?.cornerRadius = z(6)
        iconBox.layer?.borderColor = t.cardbr.cgColor
        iconBox.layer?.borderWidth = 1
        icon.frame = NSRect(x: (box - z(12)) / 2, y: (box - z(12)) / 2, width: z(12), height: z(12))
        icon.contentTintColor = t.txt3

        // The UI test finds the row's left edge 48pt left of the name label (BosunUITests).
        let textX = z(48), textW = width - z(48) - z(38)
        nameLabel.font = sys(12.5, .medium)
        nameLabel.textColor = t.txt
        nameLabel.frame = NSRect(x: textX, y: z(6), width: textW, height: z(17))
        metaLabel.font = mono(10.5)
        metaLabel.textColor = t.txt4
        metaLabel.frame = NSRect(x: textX, y: z(23), width: textW, height: z(14))

        // The star's 12pt column ends 16pt from the edge; the hit zone is wider than the glyph.
        let hit = z(24)
        starHit.frame = NSRect(x: width - z(16) - z(6) - hit / 2, y: ((h - hit) / 2).rounded(), width: hit, height: hit)
        starHit.layer?.cornerRadius = z(5)
        starHit.hoverColor = t.hover
        starLabel.font = sys(11)
        starLabel.stringValue = "★"
        starLabel.sizeToFit()
        let starH = starLabel.frame.height
        starLabel.frame = NSRect(x: 0, y: ((hit - starH) / 2).rounded(), width: hit, height: starH)
        starLabel.stringValue = ""   // the content pass sets the real glyph
    }

    private func set(_ field: NSTextField, _ text: String) {
        if field.stringValue != text { field.stringValue = text }
    }

    // MARK: Mouse

    /// The whole row is the drag handle (no visible grip), so its labels never take the mouse; only
    /// the star has a hit zone of its own.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return starHit.frame.contains(convert(point, from: superview)) ? starHit : self
    }
    override func mouseDown(with event: NSEvent) {
        // A Control-click is a right-click for one-button mice and trackpads: open the menu, don't
        // start a press (AppKit usually opens it before `mouseDown`; this covers the case it doesn't).
        if event.modifierFlags.contains(.control), let menu = menuProvider?(self) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        onPress?(self, event)
    }
    override func mouseDragged(with event: NSEvent) { onDrag?(self, event) }
    override func mouseUp(with event: NSEvent) { onRelease?(self, event) }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?(self) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = hoverColor }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = baseColor }
}

/// A rail row's favorite star hit zone: highlights on hover and toggles the favorite on a click. Its
/// right-click and Control-click open the row's menu (`menuProvider`) and never toggle the favorite.
private final class RailStarButton: FlippedView {
    var onClick: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    var hoverColor: NSColor?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The star glyph is a label; the whole zone takes the mouse.
    override func hitTest(_ point: NSPoint) -> NSView? {
        !isHidden && frame.contains(point) ? self : nil
    }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let menu = menuProvider?() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        onClick?()
    }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = hoverColor?.cgColor }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = nil }
}

/// A section header of the rail (the demo's `.r-sec`): an uppercase, letter-spaced label in txt3 with
/// its count in txt4 at the right. A folder header adds a disclosure chevron, highlights on hover, and
/// takes clicks (collapse, or rename on a quick second click) and a right-click menu; while it's being
/// renamed it shows the rail's inline editor in place of its name. Reused like `RailConnectionRow`.
final class RailSectionHeader: FlippedView {
    private(set) var model: RailHeaderModel?
    var onClick: ((RailSectionHeader) -> Void)?
    var menuProvider: ((RailSectionHeader) -> NSMenu?)?
    /// The inline rename editor while this folder is being renamed (`showRenameField`).
    private(set) var renameField: NSTextField?

    private let chevron = label("", sys(9), .labelColor)
    private let titleLabel = label("", mono(10.5, .semibold), .labelColor)
    private let countLabel = label("", mono(10.5, .semibold), .labelColor, align: .right)
    private var hoverColor: CGColor?
    private var highlight: CGColor?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for view in [chevron, titleLabel, countLabel] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Show `model` in theme `t` at `width`; `highlight` tints it as a drag's drop target.
    func configure(_ model: RailHeaderModel, theme t: Theme, width w: CGFloat, highlight: NSColor?) {
        self.model = model
        frame.size = NSSize(width: w, height: z(26))
        let title: String
        let nameX: CGFloat
        switch model.kind {
        case .favorites: title = "Favorites"; nameX = z(16)
        case .ungrouped: title = "Ungrouped"; nameX = z(16)
        case let .folder(_, name, collapsed):
            title = name; nameX = z(28)
            chevron.stringValue = collapsed ? "▸" : "▾"
            chevron.font = sys(9)
            chevron.textColor = t.txt4
            chevron.frame = NSRect(x: z(14), y: z(8), width: z(12), height: z(14))
        }
        let isFolder = model.folderId != nil
        chevron.isHidden = !isFolder
        hoverColor = isFolder ? t.hover.cgColor : nil

        let text = title.uppercased()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        titleLabel.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: mono(10.5, .semibold), .foregroundColor: t.txt3, .kern: z(0.84), .paragraphStyle: paragraph])
        titleLabel.frame = NSRect(x: nameX, y: z(8), width: w - nameX - z(58), height: z(15))
        titleLabel.isHidden = renameField != nil

        // The count is right-aligned with the rows' stars.
        countLabel.stringValue = "\(model.count)"
        countLabel.font = mono(10.5, .semibold)
        countLabel.textColor = t.txt4
        countLabel.frame = NSRect(x: w - z(14) - z(40), y: z(8), width: z(40), height: z(15))
        renameField?.frame = renameFrame
        setDropHighlight(highlight)
    }

    func setDropHighlight(_ color: NSColor?) {
        highlight = color?.cgColor
        layer?.backgroundColor = highlight
    }

    /// Swap the name for the inline rename `field` (made by the rail, which owns the editing state).
    func showRenameField(_ field: NSTextField) {
        renameField?.removeFromSuperview()
        field.frame = renameFrame
        addSubview(field)
        renameField = field
        titleLabel.isHidden = true
    }

    func removeRenameField() {
        renameField?.removeFromSuperview()
        renameField = nil
        titleLabel.isHidden = false
    }

    private var renameFrame: NSRect {
        NSRect(x: z(28), y: z(5), width: bounds.width - z(28) - z(58), height: z(18))
    }

    // MARK: Mouse

    /// The header takes its clicks itself; only the rename editor, while shown, has its own.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        if let renameField, renameField.frame.contains(convert(point, from: superview)) {
            return super.hitTest(point)
        }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        if model?.folderId != nil { onClick?(self) } else { super.mouseDown(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?(self) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        if let hoverColor { layer?.backgroundColor = hoverColor }
    }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = highlight }
}
