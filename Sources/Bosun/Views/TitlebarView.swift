import AppKit
import Domain

final class TitlebarView: FlippedView {
    let store: Store
    var onToggleSidebar: (() -> Void)?
    var onTogglePanel: (() -> Void)?
    /// Flip the detail/terminal split between vertical (stacked) and horizontal (side by side).
    var onToggleSplitAxis: (() -> Void)?
    /// Swap which side the terminal and detail occupy (top/bottom or left/right).
    var onSwapSides: (() -> Void)?
    /// Reload all live data (orgs/repos + the selected repo's items). Wired to the data controller.
    var onRefresh: (() -> Void)?

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply() { needsLayout = true }

    /// Everything `rebuild()` draws from. The bar rebuilds only when one of these changed (#124): it
    /// is relaid out on every store change and every window layout pass, and almost none of them
    /// touch it. Hover state lives in the `ClickRow`s themselves. The console title stays out (#159):
    /// an agent's spinner changes it ten times a second, and `updateTitle()` sets it in place.
    private struct Inputs: Equatable {
        let themeKey: String
        let scale: CGFloat
        let size: NSSize
        let railCollapsed: Bool
        let panelCollapsed: Bool
        /// In Mission Control the right icon toggles the Owners sidebar instead of the repo panel.
        let missionControl: Bool
        let refreshing: Bool
        let splitAxis: SplitAxis
        let terminalLeading: Bool
    }
    private var gate = RebuildGate<Inputs>()
    /// The console-title label of the current build, updated in place by `updateTitle()`.
    private weak var nameLabel: NSTextField?
    /// The bar's SF Symbols, looked up once each rather than on every rebuild (#159).
    private var symbolImages: [String: NSImage] = [:]

    override func layout() {
        super.layout()
        let inputs = Inputs(themeKey: store.themeKey, scale: uiScale, size: bounds.size,
                            railCollapsed: store.railCollapsed, panelCollapsed: rightPanelCollapsed,
                            missionControl: store.workspaceLayout == .missionControl,
                            refreshing: store.isRefreshing, splitAxis: store.splitAxis,
                            terminalLeading: store.terminalLeading)
        if gate.shouldRebuild(for: inputs) {
            rebuild()
        } else {
            updateTitle()
        }
    }

    /// Show the current console title in the existing label, sized to fit, when it changed.
    private func updateTitle() {
        guard let nameLabel, nameLabel.stringValue != consoleTitle else { return }
        nameLabel.stringValue = consoleTitle
        nameLabel.setFrameSize(NSSize(width: fitW(nameLabel), height: nameLabel.frame.height))
    }

    private func symbol(_ name: String) -> NSImage? {
        if let image = symbolImages[name] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        symbolImages[name] = image
        return image
    }

    /// The panel the right icon shows or hides: the Owners sidebar in Mission Control (hidden unless
    /// `missionTracker` is `.list`), the organizations panel in the classic layout.
    private var rightPanelCollapsed: Bool {
        store.workspaceLayout == .missionControl ? store.missionTracker != .list : store.repoPanelCollapsed
    }

    /// The active console tab — the terminal you're in (#73) — so switching or renaming a console is
    /// visible in the always-on chrome (`NSWindow.title` tracks the same value for Mission Control).
    /// Falls back to the selected connection's name until a console title exists (briefly, at launch).
    private var consoleTitle: String {
        store.activeConsoleTitle.isEmpty ? store.selectedConnTabTitle : store.activeConsoleTitle
    }

    /// Standard titlebar behaviour on the empty background: drag to move the window, and
    /// double-click to zoom / minimise per the user's "Double-click a window's title bar to…"
    /// System Setting (default: zoom — fill the screen, then restore to the previous frame on the
    /// next double-click, exactly like a native titlebar). The icon buttons are `ClickRow`s that
    /// consume their own clicks, so this only fires on the background between them.
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.zoom(nil)   // "Maximize" / unset → zoom
            }
            return
        }
        window.performDrag(with: event)
    }

    private func iconButton(_ symbol: String, tint: NSColor, frame: NSRect, point: CGFloat = 14) -> ClickRow {
        let row = ClickRow(radius: z(6))
        row.hoverColor = store.theme.hover
        row.frame = frame
        let iv = NSImageView(frame: row.bounds.insetBy(dx: frame.width/2 - z(9), dy: frame.height/2 - z(9)))
        iv.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.image = self.symbol(symbol)
        iv.contentTintColor = tint
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: point, weight: .regular)
        row.addSubview(iv)
        return row
    }

    private func rebuild() {
        Log.ui.debug("title bar rebuild")
        subviews.forEach { $0.removeFromSuperview() }
        let t = store.theme
        let h = bounds.height
        layer?.backgroundColor = t.bar.cgColor

        // Vertically center every titlebar control on the bar's own centre. The bar height scales
        // with the UI zoom (BosunView sets it to z(34)), so centring on `h/2` keeps the icons and
        // breadcrumb centred at every zoom level. We deliberately do NOT anchor to the macOS traffic
        // lights here: they're OS chrome drawn at a fixed, unscaled position, so anchoring to them
        // left the controls hugging the top of a zoomed-in bar (and overflowing a zoomed-out one).
        let cy = h / 2
        // The breadcrumb labels render their glyphs a touch high in the frame, so they read as
        // tight to the top next to the geometrically-centred icons; nudge just the text down ~2pt
        // (scaled, so it tracks the larger glyphs at higher zoom).
        let textY = cy - z(8) + z(2)

        let border = BoxView(bg: t.line)
        border.frame = NSRect(x: 0, y: h - 1, width: bounds.width, height: 1)
        addSubview(border)

        // Left group (leave ~78pt for the traffic lights).
        var x: CGFloat = 78
        let toggle = iconButton("sidebar.left",
                                tint: store.railCollapsed ? t.accent : t.txt3,
                                frame: NSRect(x: x, y: cy - z(12), width: z(30), height: z(24)), point: z(15))
        toggle.onClick = { [weak self] in self?.onToggleSidebar?() }
        toggle.toolTip = store.railCollapsed ? "Show sidebar" : "Hide sidebar"
        addSubview(toggle)
        x += z(40)

        // Only the console title: the selected repo / org scope is already the repo panel's heading,
        // so repeating it here was noise (#108).
        let name = label(consoleTitle, sys(12.5, .semibold), t.txt)
        name.frame = NSRect(x: x, y: textY, width: fitW(name), height: z(16))
        addSubview(name)
        nameLabel = name

        // Right group, anchored to the right edge so it tracks window resizes. One icon-stride (40pt)
        // apart, left→right: refresh-all, split-orientation, swap-sides, organizations-panel toggle.
        // Each layout toggle accent-tints in its non-default state, mirroring the sidebar/panel ones.
        let horizontal = store.splitAxis == .horizontal

        // Global "refresh all" at the left of the cluster. Swaps to a spinner while a refresh is in
        // flight (clicks debounced by the controller's `isRefreshing`).
        let refreshFrame = NSRect(x: bounds.width - z(160), y: cy - z(12), width: z(30), height: z(24))
        if store.isRefreshing {
            let row = ClickRow(radius: z(6))
            row.frame = refreshFrame
            let spinner = makeSpinner(size: z(14))
            spinner.frame = NSRect(x: z(8), y: z(5), width: z(14), height: z(14)); row.addSubview(spinner)
            addSubview(row)
        } else {
            let refresh = iconButton("arrow.clockwise", tint: t.txt3, frame: refreshFrame, point: 15)
            refresh.onClick = { [weak self] in self?.onRefresh?() }
            refresh.toolTip = "Refresh all"
            addSubview(refresh)
        }

        // Split-orientation toggle. The glyph previews the layout the click switches *to* (stacked
        // vs side-by-side); accent tint marks the non-default horizontal split.
        let splitToggle = iconButton(horizontal ? "rectangle.split.1x2" : "rectangle.split.2x1",
                                     tint: horizontal ? t.accent : t.txt3,
                                     frame: NSRect(x: bounds.width - z(120), y: cy - z(12), width: z(30), height: z(24)), point: z(15))
        splitToggle.onClick = { [weak self] in self?.onToggleSplitAxis?() }
        splitToggle.toolTip = horizontal ? "Stack detail and terminal" : "Split detail and terminal side by side"
        addSubview(splitToggle)

        // Swap which side the terminal and detail occupy (top/bottom when stacked, left/right when
        // side by side). The arrow follows the active axis; accent tint marks the swapped order.
        let swapToggle = iconButton(horizontal ? "arrow.left.arrow.right" : "arrow.up.arrow.down",
                                    tint: store.terminalLeading ? t.accent : t.txt3,
                                    frame: NSRect(x: bounds.width - z(80), y: cy - z(12), width: z(30), height: z(24)), point: z(14))
        swapToggle.onClick = { [weak self] in self?.onSwapSides?() }
        swapToggle.toolTip = "Swap detail and terminal"
        addSubview(swapToggle)

        // Right-panel collapse, mirror of the left sidebar toggle, pinned to the far right: the
        // organizations panel, or the Owners sidebar in Mission Control. An icon only — the title bar
        // keeps exactly one label.
        let collapsed = rightPanelCollapsed
        let panelToggle = iconButton("sidebar.right",
                                     tint: collapsed ? t.accent : t.txt3,
                                     frame: NSRect(x: bounds.width - z(40), y: cy - z(12), width: z(30), height: z(24)), point: z(15))
        panelToggle.onClick = { [weak self] in self?.onTogglePanel?() }
        if store.workspaceLayout == .missionControl {
            panelToggle.toolTip = collapsed ? "Show Owners (⌃⌘T)" : "Hide Owners (⌃⌘T)"
        } else {
            panelToggle.toolTip = collapsed ? "Show organizations" : "Hide organizations"
        }
        addSubview(panelToggle)
    }
}
