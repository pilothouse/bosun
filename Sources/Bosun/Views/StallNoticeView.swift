import AppKit

/// The strip under the titlebar while the app's dispatch pool is stalled (`Store.dispatchStalled`). In
/// that state macOS drops the Dock's and Activity Monitor's Quit before Bosun sees it, so the strip says
/// so and offers a Quit that always works (the quit watchdog ends the process if AppKit can't).
final class StallNoticeView: FlippedView {
    static let message = "Bosun's background work is stuck, so Quit from the Dock won't work. "
        + "Quit here and reopen Bosun. A report was saved to ~/Library/Logs/Bosun."

    var onQuit: (() -> Void)?
    private let text = label(StallNoticeView.message, sys(12, .medium), .labelColor)
    private let quit = NSButton(title: "Quit Bosun", target: nil, action: nil)
    private let rule = NSView()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        rule.wantsLayer = true
        quit.target = self
        quit.action = #selector(quitTapped)
        quit.bezelStyle = .push
        quit.controlSize = .small
        addSubview(text)
        addSubview(quit)
        addSubview(rule)
        setAccessibilityIdentifier("stall-notice")
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        let tint = theme.swatch(.yellow).withAlphaComponent(theme.isLight ? 0.22 : 0.28)
        layer?.backgroundColor = tint.flattened(over: theme.bar).cgColor
        rule.layer?.backgroundColor = theme.line.cgColor
        text.textColor = theme.txt
        text.font = sys(12, .medium)
        quit.font = sys(12)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        quit.sizeToFit()
        let buttonSize = quit.frame.size
        quit.frame = NSRect(x: bounds.width - buttonSize.width - z(12), y: (bounds.height - buttonSize.height) / 2,
                            width: buttonSize.width, height: buttonSize.height)
        let textHeight = ceil(text.intrinsicContentSize.height)
        text.frame = NSRect(x: z(14), y: (bounds.height - textHeight) / 2,
                            width: max(0, quit.frame.minX - z(26)), height: textHeight)
        rule.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
    }

    @objc private func quitTapped() { onQuit?() }
}
