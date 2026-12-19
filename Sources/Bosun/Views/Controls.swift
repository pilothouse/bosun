import AppKit

/// A flipped container so manual frames lay out top-to-bottom.
class FlippedView: NSView { override var isFlipped: Bool { true } }

/// The app-wide zoom multiplier — the App-layer mirror of `Domain.UIZoom.scale`. Every font helper
/// (`mono`/`sys`) and every laid-out constant (`z`) reads it, so one value scales the whole GUI in
/// lockstep with the terminal (⌘+ / ⌘− / ⌘0). Single writer: `Store` calls `setUIScale` whenever
/// `uiZoom` changes, then triggers a full view rebuild so every `layout()` re-reads it. A plain
/// module global (not on `Store`) because the 153 font call sites and the manual layout math are
/// free functions with no store reference; `Sources/Bosun` is the unconstrained composition layer,
/// so a mirror here crosses no architecture boundary.
private(set) var uiScale: CGFloat = 1.0
func setUIScale(_ scale: CGFloat) { uiScale = scale }

/// The user's Ghostty-style terminal options (#67), the App-layer mirror of the matching
/// `Preferences` fields. `GhosttyApp.makeConfig` reads it when (re)building a surface's libghostty
/// config, so it lives as a module global — like `uiScale` — rather than on `Store`: `makeConfig`
/// runs from `GhosttyApp.start()` before any `Store` exists, and the App layer (`Sources/Bosun`)
/// crosses no architecture boundary with a mirror here. Single writer: `Store` calls
/// `setTerminalConfig` whenever its `terminalConfig` changes (and once at restore), then triggers a
/// terminal re-sync so open surfaces pick up the new values. Defaults reproduce the old hardcoded
/// look. `fontSize` is the base (100%-zoom) size; `makeConfig` multiplies it by `uiScale`.
struct TerminalConfig: Equatable {
    var fontFamily = "JetBrains Mono"
    var fontSize: Double = 13
    var cursorStyle = "block"
    var cursorBlink = true
    var paddingX = 2
    var paddingY = 2
    var optionAsAlt = false
    var desktopNotifications = true
    var systemBell = false
}
private(set) var terminalConfig = TerminalConfig()
func setTerminalConfig(_ config: TerminalConfig) { terminalConfig = config }

/// Scale a layout constant (point size, width, padding, radius) by the current zoom. The seam the
/// manual `layout()` passes wrap their literals in so geometry grows with the fonts.
func z(_ value: CGFloat) -> CGFloat { value * uiScale }

func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size * uiScale, weight: weight)
}
func sys(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.systemFont(ofSize: size * uiScale, weight: weight)
}

/// The width an `NSTextField` needs to render `text` in `font` without truncating.
/// `intrinsicContentSize.width` is the bare glyph-run width and omits the cell's
/// ~4px horizontal inset, so a frame sized to it clips the trailing glyph(s) (AppKit
/// even drops extra characters to make room for the "…"). Add the inset + 1px slack.
func fitW(_ text: String, _ font: NSFont) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: font]).width) + 5
}
/// Same, measured from a label's own string and font.
func fitW(_ l: NSTextField) -> CGFloat { fitW(l.stringValue, l.font ?? sys(13)) }

/// A single-line glyph centered on both axes within a box of `size`. A plain
/// `NSTextField` top-aligns its text, so a small glyph in a taller box sits high; we
/// center the line box and nudge down by half the descender (which the line box reserves
/// but glyphs like ✓ / ● / ○ don't occupy) so the visible mark optically centers.
func centeredGlyph(_ text: String, _ font: NSFont, _ color: NSColor, in size: CGSize) -> NSTextField {
    let l = label(text, font, color, align: .center)
    l.sizeToFit()
    let lh = l.frame.height
    let y = (size.height - lh) / 2 - 1
    l.frame = NSRect(x: 0, y: y, width: size.width, height: lh)
    return l
}

func label(_ text: String, _ font: NSFont, _ color: NSColor,
           align: NSTextAlignment = .left, lines: Int = 1) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = font
    l.textColor = color
    l.alignment = align
    l.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    l.maximumNumberOfLines = lines
    l.cell?.truncatesLastVisibleLine = true
    return l
}

/// A single-line label with letter-spacing (`kern`, in points; pass it through `z`), such as the
/// uppercase section labels. Its value (what accessibility and the GUI scripts read) is `text`.
func trackedLabel(_ text: String, _ font: NSFont, _ color: NSColor, kern: CGFloat,
                  align: NSTextAlignment = .left) -> NSTextField {
    let l = label(text, font, color, align: align)
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = align
    paragraph.lineBreakMode = .byTruncatingTail
    l.attributedStringValue = NSAttributedString(string: text, attributes: [
        .font: font, .foregroundColor: color, .kern: kern, .paragraphStyle: paragraph])
    return l
}

/// Layer-backed view with solid background, rounded corners, optional border.
final class BoxView: FlippedView {
    init(bg: NSColor? = nil, radius: CGFloat = 0, border: NSColor? = nil, borderWidth: CGFloat = 1) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = bg?.cgColor
        layer?.cornerRadius = radius
        if let border {
            layer?.borderColor = border.cgColor
            layer?.borderWidth = borderWidth
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func style(bg: NSColor? = nil, border: NSColor? = nil) {
        if let bg { layer?.backgroundColor = bg.cgColor }
        if let border { layer?.borderColor = border.cgColor }
    }
}

/// A clickable row that highlights on hover and runs a closure on click.
final class ClickRow: FlippedView {
    var onClick: (() -> Void)?
    var hoverColor: NSColor?
    /// Fired as the cursor enters (`true`) and leaves (`false`) the row — used to reveal a row's
    /// drag grip only on hover, so reorderable rows stay uncluttered at rest. Default nil: rows
    /// that don't set it behave exactly as before.
    var onHoverChange: ((Bool) -> Void)?
    /// When set, the row shows this cursor on hover (e.g. a pointing hand for link-like rows).
    var cursor: NSCursor?
    /// Builds the row's right-click menu as it opens, so a row holds no menu while it isn't open
    /// (#153). Default nil: the row falls back to `menu`, like any view.
    var menuProvider: (() -> NSMenu?)?
    private var baseColor: CGColor?
    private var tracking: NSTrackingArea?

    init(bg: NSColor? = nil, radius: CGFloat = 0) {
        super.init(frame: .zero)
        wantsLayer = true
        baseColor = bg?.cgColor
        layer?.backgroundColor = baseColor
        layer?.cornerRadius = radius
    }
    required init?(coder: NSCoder) { fatalError() }

    func setBase(_ c: NSColor?) {
        baseColor = c?.cgColor
        layer?.backgroundColor = baseColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                               owner: self)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) {
        if let h = hoverColor { layer?.backgroundColor = h.cgColor }
        onHoverChange?(true)
    }
    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = baseColor
        onHoverChange?(false)
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { if let cursor { addCursorRect(bounds, cursor: cursor) } }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() ?? super.menu(for: event) }
}

/// A bare view that forwards its mouse-tracking events; used as a ☰ reorder grip so a drag on it
/// moves the row while a click elsewhere on the row does the row's normal action. Shared by the
/// connection rail and the Manage-organizations sheet.
final class DragGrip: NSView {
    var onDown: ((NSEvent) -> Void)?
    var onDrag: ((NSEvent) -> Void)?
    var onUp: ((NSEvent) -> Void)?
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) { onDown?(event) }
    override func mouseDragged(with event: NSEvent) { onDrag?(event) }
    override func mouseUp(with event: NSEvent) { onUp?(event) }
}

/// A horizontal scroll view (the terminal tab strip, #21) that floats its own thin scroll indicator
/// instead of using an AppKit scroller. A native scroller can't do what the strip needs: a *legacy*
/// one reserves a band that shrinks the clip and clips each tab's bottom border (the active green /
/// bell amber underline), while an *overlay* one turns back into that legacy band under a mouse or the
/// "Always show scroll bars" setting. So we hide the native scroller entirely (it never reserves space
/// → the underline always shows) and draw a slim knob that overlays the strip, mirrors the scroll
/// offset, and is revealed only while the user scrolls — fading out ~1s after the last scroll.
/// Programmatic scrolls (restoring the saved offset, bringing the active tab into view) go through
/// `reflectScrolledClipView` to reposition the knob but NOT `scrollWheel`, so a relabel never flashes it.
final class AutoHideScrollView: NSScrollView {
    /// Seconds the indicator lingers after the last scroll before it fades out.
    private static let lingerAfterScroll: TimeInterval = 1.0
    private static let knobThickness: CGFloat = 3
    private static let minKnobWidth: CGFloat = 24

    private var hideTimer: Timer?
    private let knob = BoxView(radius: AutoHideScrollView.knobThickness / 2)

    /// Color of the floating indicator; set from the strip's theme.
    var knobColor: NSColor = .gray { didSet { knob.style(bg: knobColor) } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasHorizontalScroller = false   // no native scroller → no reserved band, no clipped underline
        hasVerticalScroller = false
        knob.alphaValue = 0
        knob.style(bg: knobColor)
        addSubview(knob)                // sibling of the clip view → floats over the tabs, doesn't scroll
    }
    required init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        revealKnob()
    }

    // Repositions the knob on every scroll (user *and* programmatic) without revealing it.
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        layoutKnob()
    }

    override func tile() {
        super.tile()
        layoutKnob()
    }

    /// Hide the indicator immediately — the resting state, set once the strip is laid out.
    func hideKnobNow() {
        hideTimer?.invalidate()
        knob.alphaValue = 0
    }

    /// Show the indicator now and (re)arm the fade-out. Idempotent under rapid scroll: each tick resets
    /// the timer, so it stays up until a full second of quiet, then animates away.
    private func revealKnob() {
        guard overflowing else { return }   // nothing to scroll → nothing to hint at
        hideTimer?.invalidate()
        knob.alphaValue = 1
        hideTimer = Timer.scheduledTimer(withTimeInterval: Self.lingerAfterScroll, repeats: false) { [weak self] _ in
            self?.knob.animator().alphaValue = 0
        }
    }

    private var overflowing: Bool {
        guard let doc = documentView else { return false }
        return doc.frame.width > contentView.bounds.width + 0.5
    }

    /// Size + position the knob to mirror the scroll offset (proportional, like a real scroller), pinned
    /// to the strip's top edge so it never sits over the tabs' bottom underline. Hidden when the tabs fit.
    private func layoutKnob() {
        let clipW = contentView.bounds.width
        guard let doc = documentView, doc.frame.width > clipW + 0.5, clipW > 0 else {
            knob.isHidden = true; return
        }
        knob.isHidden = false
        let docW = doc.frame.width
        let knobW = max(Self.minKnobWidth, clipW * (clipW / docW))
        let maxScroll = docW - clipW
        let frac = maxScroll > 0 ? min(1, max(0, contentView.bounds.origin.x / maxScroll)) : 0
        knob.frame = NSRect(x: frac * (clipW - knobW), y: bounds.height - Self.knobThickness - 1,
                            width: knobW, height: Self.knobThickness)
    }

    deinit { hideTimer?.invalidate() }
}

/// A solid colored dot / rounded square.
final class Dot: NSView {
    init(_ color: NSColor, _ diameter: CGFloat, radius: CGFloat? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius ?? diameter / 2
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// An avatar / org icon: shows a colored-initials placeholder immediately, then async-loads the
/// real image (via `AvatarLoader`) and swaps it in, clipped to `cornerRadius`. Pass
/// `cornerRadius == size/2` for a circle (users) or a small radius for a rounded square (orgs).
/// `ring` draws a thin accent border (used for bot/agent accounts). Because the panels rebuild
/// every `layout()`, a cache hit renders synchronously here — no initials flash on relayout — and
/// a load that finishes after the view is gone is a harmless no-op (the completion captures `self`
/// weakly).
final class AvatarView: NSView {
    private weak var initials: NSTextField?

    init(size: CGFloat, cornerRadius: CGFloat, url: URL?,
         placeholderColor: NSColor, initials: String,
         initialsFont: NSFont, initialsColor: NSColor,
         ring: NSColor? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.contentsScale = Self.backingScale(for: nil)
        if let ring {
            layer?.borderWidth = 1.5
            layer?.borderColor = ring.cgColor
        }

        // Placeholder: solid fill + centered initials. The 12pt label height reproduces the prior
        // hand-tuned offsets for the 20/22/26pt avatars exactly (y = 4/5/7); it scales with the zoom
        // so the centering stays exact as `size`/`initialsFont` grow.
        layer?.backgroundColor = placeholderColor.cgColor
        let il = label(initials, initialsFont, initialsColor, align: .center)
        il.frame = NSRect(x: 0, y: (size - z(12)) / 2, width: size, height: z(12))
        addSubview(il)
        self.initials = il

        guard let url else { return }
        let loader = AvatarLoader.shared
        if let cached = loader.cachedImage(for: url) { apply(cached); return }
        loader.load(url) { [weak self] image in self?.apply(image) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func apply(_ image: NSImage) {
        layer?.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        layer?.contentsScale = Self.backingScale(for: window)
        layer?.backgroundColor = nil   // image now covers the placeholder fill
        initials?.removeFromSuperview()
        initials = nil
    }

    // Keep the layer's scale matched to the screen so the avatar stays sharp on Retina and when the
    // window is dragged between displays of different scale.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.contentsScale = Self.backingScale(for: window)
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = Self.backingScale(for: window)
    }

    private static func backingScale(for window: NSWindow?) -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }
}

/// An indeterminate spinning indicator, already animating and sized to `size`. The caller
/// positions it and adds it to the view being (re)built; like `DeviceFlowSheet.addSpinner`
/// it needs no explicit stop — the next `layout()` removes it from the window, halting the timer.
func makeSpinner(size: CGFloat = 20) -> NSProgressIndicator {
    let s = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: size, height: size))
    s.style = .spinning
    s.controlSize = size <= 14 ? .small : .regular
    s.isIndeterminate = true
    s.startAnimation(nil)
    return s
}

/// A determinate circular ("pie") indicator showing `percent` (0–100) filled, for a console tab
/// reporting OSC 9;4 progress (#94). Same `.spinning` style and sizing as `makeSpinner` so it sits
/// in the same dot slot; a determinate pie doesn't animate, so it needs no `startAnimation` and,
/// like `makeSpinner`, self-removes on the next `layout()`.
func makeProgressRing(size: CGFloat = 14, percent: Int) -> NSProgressIndicator {
    let s = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: size, height: size))
    s.style = .spinning
    s.controlSize = size <= 14 ? .small : .regular
    s.isIndeterminate = false
    s.minValue = 0
    s.maxValue = 100
    s.doubleValue = Double(max(0, min(100, percent)))
    return s
}

/// A small badge: text inside a rounded, tinted, bordered pill.
func badge(_ text: String, fg: NSColor, bg: NSColor? = nil, border: NSColor? = nil, mono monospaced: Bool = true) -> BoxView {
    let b = BoxView(bg: bg, radius: z(5), border: border)
    let f = monospaced ? mono(10.5) : sys(10.5, .semibold)
    let l = label(text, f, fg)
    // A plain NSTextField top-aligns its text, so a fixed-height frame leaves slack at the bottom and
    // the word sits high. Collapse the label to its exact line height (sizeToFit) and center that in
    // the box, so ISSUE / PR / EPIC sit vertically centered inside the bordered chip. The pill's
    // height/padding scale with the zoom so the chip grows with its (already-scaled) text.
    l.sizeToFit()
    let w = fitW(text, f)
    let h: CGFloat = z(19)
    l.frame = NSRect(x: z(7), y: ((h - l.frame.height) / 2).rounded(), width: w, height: l.frame.height)
    b.addSubview(l)
    b.frame.size = NSSize(width: w + z(14), height: h)
    return b
}
