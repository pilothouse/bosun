import AppKit
import Domain

/// What a connection pane shows while its link is down (#109): the last screen stays visible, dimmed,
/// under a card with a spinner, what is happening, and **Retry now** / **Close**.
///
/// It is a subview of the pane's terminal surface, so it travels with the surface wherever the surface
/// is hosted — the dock's pane or a Mission Control tile — and needs no layout of its own there. The
/// surface never overrides `hitTest`, so the buttons get their clicks; the card's background is
/// click-through so a click elsewhere still reaches the terminal underneath.
final class ReconnectOverlayView: FlippedView {
    var onRetry: (() -> Void)?
    var onClose: (() -> Void)?

    /// Waiting for the next attempt (a countdown), or an attempt in flight.
    enum Phase: Equatable {
        case waiting(attempt: Int, retryAt: Date)
        case connecting
    }

    private let card = BoxView()
    private let spinner = makeSpinner(size: 16)
    private let titleLabel = label("", sys(13, .semibold), .white)
    private let detailLabel = label("", mono(10.5), .gray)
    private let retryPill = MissionPill()
    private let closePill = MissionPill()
    private var phase: Phase = .connecting
    private var name = ""
    private var theme = Theme.operatorTheme
    private var ticker: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        card.wantsLayer = true
        [spinner, titleLabel, detailLabel, retryPill, closePill].forEach(card.addSubview)
        addSubview(card)
        retryPill.onClick = { [weak self] in self?.onRetry?() }
        closePill.onClick = { [weak self] in self?.onClose?() }
        setAccessibilityLabel("Reconnecting")
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }

    /// Put the overlay over `surface` (moving it there if it sat on an older surface) in `phase`.
    func show(on surface: NSView, name: String, phase: Phase, theme t: Theme) {
        if superview !== surface {
            removeFromSuperview()
            frame = surface.bounds
            surface.addSubview(self)
        }
        self.name = name
        self.phase = phase
        theme = t
        layer?.backgroundColor = t.win.withAlphaComponent(0.72).cgColor
        card.layer?.backgroundColor = t.panel.cgColor
        card.layer?.borderColor = t.line.cgColor
        card.layer?.borderWidth = 1
        card.layer?.cornerRadius = z(10)
        titleLabel.textColor = t.txt
        detailLabel.textColor = t.txt3
        retryPill.update(title: "Retry now", active: true, theme: t)
        closePill.update(title: "Close", active: false, theme: t)
        retryPill.isHidden = phase == .connecting
        refreshText()
        startTicker()
        needsLayout = true
    }

    /// Take the overlay down: the connection is back, or the pane is closing.
    func dismiss() {
        ticker?.invalidate()
        ticker = nil
        removeFromSuperview()
    }

    private func refreshText() {
        switch phase {
        case let .waiting(attempt, retryAt):
            titleLabel.stringValue = "Reconnecting to \(name)…"
            let seconds = max(0, Int(retryAt.timeIntervalSinceNow.rounded(.up)))
            detailLabel.stringValue = "Connection lost · attempt \(attempt) · next try in \(seconds) s"
        case .connecting:
            titleLabel.stringValue = "Reconnecting to \(name)…"
            detailLabel.stringValue = "Connecting…"
        }
        setAccessibilityValue(titleLabel.stringValue + " " + detailLabel.stringValue)
        needsLayout = true
    }

    /// A one-second tick for the countdown; stops on its own once the overlay leaves the window.
    private func startTicker() {
        ticker?.invalidate()
        guard case .waiting = phase else { ticker = nil; return }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.window != nil else { self?.ticker?.invalidate(); return }
            self.refreshText()
        }
    }

    override func layout() {
        super.layout()
        titleLabel.font = sys(13, .semibold)
        detailLabel.font = mono(10.5)
        titleLabel.sizeToFit()
        detailLabel.sizeToFit()
        let pad = z(16), pillH = z(22)
        let retryW = retryPill.isHidden ? 0 : fitW(retryPill.title, mono(9.5, .semibold)) + z(14)
        let closeW = fitW(closePill.title, mono(9.5, .semibold)) + z(14)
        let textW = max(titleLabel.frame.width + z(26), detailLabel.frame.width)
        let width = min(bounds.width - z(16), max(textW, retryW + closeW + z(8)) + pad * 2)
        let height = pad * 2 + titleLabel.frame.height + z(6) + detailLabel.frame.height + z(12) + pillH
        card.frame = NSRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2,
                            width: width, height: height).integral
        spinner.frame.origin = NSPoint(x: pad, y: pad + (titleLabel.frame.height - spinner.frame.height) / 2)
        titleLabel.frame.origin = NSPoint(x: pad + z(26), y: pad)
        detailLabel.frame.origin = NSPoint(x: pad, y: titleLabel.frame.maxY + z(6))
        let pillY = detailLabel.frame.maxY + z(12)
        closePill.frame = NSRect(x: width - pad - closeW, y: pillY, width: closeW, height: pillH)
        retryPill.frame = NSRect(x: closePill.frame.minX - z(8) - retryW, y: pillY, width: retryW, height: pillH)
    }

    /// The dim background passes clicks through to the terminal; only the card takes them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
