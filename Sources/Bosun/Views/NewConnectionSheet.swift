import AppKit
import Application
import Domain

/// Modal overlay for adding or editing a connection. The canonical sheet pattern
/// (full-bounds dim backdrop, centered themed card) but holds editable `NSTextField`s. Form
/// state lives in plain vars so a rebuild (kind toggle / validation error) never loses input;
/// fields are only recreated, never the source of truth.
final class NewConnectionSheet: FlippedView, NSTextViewDelegate {
    private let store: Store
    private let save: SaveConnectionUseCase
    private let editing: Domain.Connection?
    var onSaved: ((Domain.Connection) -> Void)?
    var onClose: (() -> Void)?

    // Form state — survives rebuilds.
    private var kind: ConnKind
    private var name: String
    private var host: String
    private var port: String
    private var user: String
    private var path: String
    private var customCommand: String
    /// The Tailscale address checkbox (#138) and its field. The text survives unticking until save, so
    /// a mis-click doesn't lose what was typed; only a ticked box sends it.
    private var tailscaleOn: Bool
    private var tailscaleHost: String
    private var focusTailscale = false
    private var isFavorite: Bool
    private var folderId: UUID?
    private var color: ConnectionColor?
    private var errors: [ConnectionValidationError] = []
    private var didFocus = false

    // Live field refs — rebuilt on every layout().
    private weak var nameField: NSTextField?
    private weak var hostField: NSTextField?
    private weak var tailscaleField: NSTextField?
    private weak var portField: NSTextField?
    private weak var userField: NSTextField?
    private weak var pathField: NSTextField?
    private weak var customCommandView: NSTextView?

    init(store: Store, save: SaveConnectionUseCase, editing: Domain.Connection?) {
        self.store = store
        self.save = save
        self.editing = editing
        if let e = editing {
            name = e.name
            isFavorite = e.isFavorite
            customCommand = e.customCommand ?? ""
            folderId = e.folderId
            color = e.color
            tailscaleOn = e.tailscaleHost != nil
            tailscaleHost = e.tailscaleHost ?? ""
            switch e.kind {
            case let .ssh(h, p, u):
                kind = .ssh; host = h; port = String(p); user = u ?? ""; path = ""
            case let .localFolder(pth):
                kind = .folder; path = pth; host = ""; port = "22"; user = ""
            }
        } else {
            kind = .ssh; name = ""; host = ""; port = "22"; user = ""; path = ""
            customCommand = ""; isFavorite = false; folderId = nil; color = nil
            tailscaleOn = false; tailscaleHost = ""
        }
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    // Clicks on the dim backdrop dismiss; Esc dismisses. The card (a ClickRow) swallows clicks.
    override func mouseDown(with event: NSEvent) { onClose?() }
    override func cancelOperation(_ sender: Any?) { onClose?() }

    private func syncFromFields() {
        if let f = nameField { name = f.stringValue }
        if let f = hostField { host = f.stringValue }
        if let f = tailscaleField { tailscaleHost = f.stringValue }
        if let f = portField { port = f.stringValue }
        if let f = userField { user = f.stringValue }
        if let f = pathField { path = f.stringValue }
        if let f = customCommandView { customCommand = f.string }
    }

    /// Everything the card draws from the store. The sheet is relaid out on every store change while
    /// it's open (`BosunView.onChange`), and rebuilds only when one of these changed or its own state
    /// did (#159) — a rebuild recreates the fields under the user's typing.
    private struct Inputs: Equatable {
        let themeKey: String
        let scale: CGFloat
        let size: NSSize
        let folders: [Domain.Folder]
    }
    private var gate = RebuildGate<Inputs>()

    /// For a change to the sheet's own state, which `Inputs` doesn't carry.
    private func setNeedsRebuild() {
        gate.invalidate()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inputs = Inputs(themeKey: store.themeKey, scale: uiScale, size: bounds.size, folders: store.domainFolders)
        guard gate.shouldRebuild(for: inputs) else { return }
        syncFromFields()   // the fields are about to be recreated: keep what's typed in them
        subviews.forEach { $0.removeFromSuperview() }
        let t = store.theme
        layer?.backgroundColor = NSColor.blackA(0.45).cgColor

        // SSH cards are taller to fit the optional CUSTOM COMMAND field; folder cards stay compact.
        // Both gained a FOLDER picker row and a COLOR swatch row (#102) above the favorite toggle,
        // each z(46) tall. A ticked Tailscale box (#138) adds its address row under HOST.
        let cardW: CGFloat = z(380)
        let cardH: CGFloat = kind == .ssh ? z(578) + tailscaleShift : z(496)
        let card = ClickRow(bg: t.panel, radius: z(12))
        card.layer?.borderWidth = 1
        card.layer?.borderColor = t.line2.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.5
        card.layer?.shadowRadius = z(24)
        card.layer?.shadowOffset = CGSize(width: 0, height: z(-8))
        card.layer?.masksToBounds = false
        card.frame = NSRect(x: (bounds.width - cardW) / 2,
                            y: max(z(56), (bounds.height - cardH) / 2),
                            width: cardW, height: cardH)
        // The shadow's shape is the card's rounded rect: without a path Core Animation renders the
        // card offscreen every frame to find it (#159).
        card.layer?.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: z(12), cornerHeight: z(12),
                                        transform: nil)
        addSubview(card)
        buildCard(card, t: t, w: cardW, h: cardH)
        focusIfNeeded()
    }

    // MARK: Build

    private func buildCard(_ card: ClickRow, t: Theme, w: CGFloat, h: CGFloat) {
        let pad: CGFloat = z(20)
        let innerW = w - pad * 2

        let title = label(editing == nil ? "New connection" : "Edit connection", sys(15, .semibold), t.txt)
        title.frame = NSRect(x: pad, y: z(18), width: innerW, height: z(22)); card.addSubview(title)

        // Kind segmented toggle.
        let gap: CGFloat = z(6)
        let halfW = (innerW - gap) / 2
        let sshSeg = segButton("SSH remote", selected: kind == .ssh, t: t,
                               frame: NSRect(x: pad, y: z(50), width: halfW, height: z(32))) { [weak self] in self?.selectKind(.ssh) }
        let dirSeg = segButton("Local folder", selected: kind == .folder, t: t,
                               frame: NSRect(x: pad + halfW + gap, y: z(50), width: halfW, height: z(32))) { [weak self] in self?.selectKind(.folder) }
        card.addSubview(sshSeg); card.addSubview(dirSeg)

        // Name (always).
        card.addSubview(caption("NAME", t: t, frame: NSRect(x: pad, y: z(96), width: innerW, height: z(12))))
        let nf = field(name, placeholder: kind == .ssh ? "prod-vm-01" : "api-gateway", t: t)
        nf.frame = NSRect(x: pad, y: z(112), width: innerW, height: z(26)); card.addSubview(nf); nameField = nf

        // Kind-specific fields.
        if kind == .ssh {
            // The Tailscale checkbox (#138) sits on the HOST caption line, right-aligned, so the card
            // only grows when it is ticked — the sheet must still fit the 720pt minimum window.
            let tailscaleW = z(170)
            card.addSubview(caption("HOST", t: t, frame: NSRect(x: pad, y: z(150), width: innerW - tailscaleW, height: z(12))))
            card.addSubview(tailscaleCheckbox(t: t, frame: NSRect(x: pad + innerW - tailscaleW, y: z(144),
                                                                   width: tailscaleW, height: z(20))))
            let hf = field(host, placeholder: "10.0.2.11 or gpu.ts.net", t: t)
            hf.frame = NSRect(x: pad, y: z(166), width: innerW, height: z(26)); card.addSubview(hf); hostField = hf

            let shift = tailscaleShift
            if tailscaleOn {
                card.addSubview(caption("TAILSCALE ADDRESS · USED WHEN THE HOST DOESN'T ANSWER", t: t,
                                        frame: NSRect(x: pad, y: z(200), width: innerW, height: z(12))))
                let tf = field(tailscaleHost, placeholder: "studio.tail1234.ts.net", t: t)
                tf.frame = NSRect(x: pad, y: z(216), width: innerW, height: z(26)); card.addSubview(tf); tailscaleField = tf
            }

            card.addSubview(caption("PORT", t: t, frame: NSRect(x: pad, y: z(200) + shift, width: z(96), height: z(12))))
            let pf = field(port, placeholder: "22", t: t)
            pf.frame = NSRect(x: pad, y: z(216) + shift, width: z(96), height: z(26)); card.addSubview(pf); portField = pf

            card.addSubview(caption("USER (OPTIONAL)", t: t, frame: NSRect(x: pad + z(108), y: z(200) + shift, width: innerW - z(108), height: z(12))))
            let uf = field(user, placeholder: "root", t: t)
            uf.frame = NSRect(x: pad + z(108), y: z(216) + shift, width: innerW - z(108), height: z(26)); card.addSubview(uf); userField = uf

            // Optional post-connect command, embedded into the launch line as `ssh … -t '<cmd>'`.
            // A tall, wrapping text box (not a single-line field) so a long command stays fully
            // visible without scrolling horizontally inside the input.
            card.addSubview(caption("CUSTOM COMMAND (OPTIONAL)", t: t, frame: NSRect(x: pad, y: z(250) + shift, width: innerW, height: z(12))))
            let cmdBox = commandBox(t: t, frame: NSRect(x: pad, y: z(266) + shift, width: innerW, height: z(58)))
            card.addSubview(cmdBox)
        } else {
            card.addSubview(caption("FOLDER PATH", t: t, frame: NSRect(x: pad, y: z(150), width: innerW, height: z(12))))
            let chooseW: CGFloat = z(84)
            let pf = field(path, placeholder: "~/dev/api-gateway", t: t)
            pf.frame = NSRect(x: pad, y: z(166), width: innerW - chooseW - z(8), height: z(26)); card.addSubview(pf); pathField = pf
            let choose = textButton("Choose…", t: t, accent: false,
                                    frame: NSRect(x: pad + innerW - chooseW, y: z(166), width: chooseW, height: z(26))) { [weak self] in self?.chooseFolder() }
            card.addSubview(choose)
        }

        // The sidebar-folder picker, color swatches, favorite toggle, and validation errors stack below
        // the kind-specific fields; the SSH card's taller CUSTOM COMMAND row pushes the whole stack
        // down (matched by the taller cardH). The picker and swatches apply to both kinds.
        let groupY: CGFloat = kind == .ssh ? z(338) + tailscaleShift : z(256)
        card.addSubview(caption("FOLDER", t: t, frame: NSRect(x: pad, y: groupY, width: innerW, height: z(12))))
        card.addSubview(folderPicker(t: t, frame: NSRect(x: pad, y: groupY + z(16), width: innerW, height: z(26))))

        let colorY: CGFloat = groupY + z(46)
        card.addSubview(caption("COLOR", t: t, frame: NSRect(x: pad, y: colorY, width: innerW, height: z(12))))
        addColorSwatches(to: card, t: t, left: pad, top: colorY + z(16))

        let favY: CGFloat = colorY + z(46)
        let errY: CGFloat = favY + z(34)
        let fav = ClickRow(radius: z(6))
        fav.hoverColor = t.hover
        fav.frame = NSRect(x: pad - z(6), y: favY, width: innerW + z(12), height: z(26))
        fav.onClick = { [weak self] in self?.toggleFavorite() }
        let star = label(isFavorite ? "★" : "☆", sys(13), isFavorite ? t.accent : t.txt4)
        star.frame = NSRect(x: z(6), y: z(5), width: z(16), height: z(16)); fav.addSubview(star)
        let favLabel = label("Add to favorites", sys(12), t.txt2)
        favLabel.frame = NSRect(x: z(26), y: z(5), width: innerW - z(26), height: z(16)); fav.addSubview(favLabel)
        card.addSubview(fav)

        // Validation errors.
        if !errors.isEmpty {
            let msg = errors.map(message(for:)).joined(separator: "  ·  ")
            let err = label(msg, sys(11), Status.red, lines: 2)
            err.frame = NSRect(x: pad, y: errY, width: innerW, height: z(32)); card.addSubview(err)
        }

        // Buttons.
        let btnW: CGFloat = z(84), btnH: CGFloat = z(30), btnY = h - z(44)
        let cancel = textButton("Cancel", t: t, accent: false,
                                frame: NSRect(x: pad + innerW - btnW * 2 - z(8), y: btnY, width: btnW, height: btnH)) { [weak self] in self?.onClose?() }
        let add = textButton(editing == nil ? "Add" : "Save", t: t, accent: true,
                             frame: NSRect(x: pad + innerW - btnW, y: btnY, width: btnW, height: btnH)) { [weak self] in self?.submit() }
        card.addSubview(cancel); card.addSubview(add)

        // Tab / Shift-Tab cycle through the visible fields. The fields are rebuilt on every layout,
        // so the key-view loop has to be re-linked here each time; AppKit derives the reverse
        // (Shift-Tab) traversal from this forward chain.
        if kind == .ssh {
            nameField?.nextKeyView = hostField
            if let tailscaleField {
                hostField?.nextKeyView = tailscaleField
                tailscaleField.nextKeyView = portField
            } else {
                hostField?.nextKeyView = portField
            }
            portField?.nextKeyView = userField
            userField?.nextKeyView = customCommandView
            customCommandView?.nextKeyView = nameField
        } else {
            nameField?.nextKeyView = pathField
            pathField?.nextKeyView = nameField
        }
    }

    /// How far the rows under HOST move down when the Tailscale address row shows (#138).
    private var tailscaleShift: CGFloat { kind == .ssh && tailscaleOn ? z(50) : 0 }

    /// "☑ Also via Tailscale": the themed checkbox row (the same glyph pattern as the PR close sheet's
    /// delete-branch box). A click flips `tailscaleOn` and rebuilds the card.
    private func tailscaleCheckbox(t: Theme, frame: NSRect) -> ClickRow {
        let row = ClickRow(radius: z(5))
        row.hoverColor = t.hover
        row.frame = frame
        row.onClick = { [weak self] in self?.toggleTailscale() }
        let labelW = frame.width - z(26)
        let box = label(tailscaleOn ? "☑" : "☐", sys(13), tailscaleOn ? t.accent : t.txt3, align: .right)
        box.frame = NSRect(x: frame.width - z(20), y: z(1), width: z(18), height: z(18)); row.addSubview(box)
        let text = label("Also via Tailscale", sys(11.5), t.txt2, align: .right)
        text.frame = NSRect(x: 0, y: z(3), width: labelW, height: z(15)); row.addSubview(text)
        return row
    }

    private func caption(_ s: String, t: Theme, frame: NSRect) -> NSTextField {
        let l = label(s, mono(9.5, .semibold), t.txt4)
        l.frame = frame
        return l
    }

    private func field(_ value: String, placeholder: String, t: Theme) -> NSTextField {
        let tf = NSTextField(string: value)
        tf.font = sys(12.5)
        tf.placeholderString = placeholder
        tf.isBezeled = true
        tf.bezelStyle = .roundedBezel
        tf.focusRingType = .none
        tf.lineBreakMode = .byTruncatingTail
        tf.appearance = NSAppearance(named: t.key == "light" ? .aqua : .darkAqua)
        // Intentionally no target/action: pressing Return inside a field must NOT submit and
        // dismiss the sheet (that made it feel impossible to finish editing, e.g. the user field).
        // Submission is an explicit "Add"/"Save" click.
        return tf
    }

    /// A themed, wrapping, multi-line text box for the custom command — mirrors the card-style
    /// container used by the comment composer. A single-line `NSTextField` would scroll a long
    /// command horizontally; this keeps the whole command visible (wrapping, then vertical scroll).
    private func commandBox(t: Theme, frame: NSRect) -> NSView {
        let box = BoxView(bg: t.card, radius: z(8), border: t.cardbr)
        box.frame = frame

        let scroll = NSScrollView(frame: NSRect(x: 1, y: 1, width: frame.width - 2, height: frame.height - 2))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.autoresizingMask = [.width, .height]

        let tv = PlaceholderTextView(frame: NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: frame.height - 2))
        tv.string = customCommand
        tv.placeholder = "tmux new -n dev"
        tv.placeholderColor = t.txt4
        tv.font = sys(12.5)
        tv.textColor = t.txt
        tv.insertionPointColor = t.txt
        tv.drawsBackground = false
        tv.isRichText = false
        tv.isEditable = true
        tv.isSelectable = true
        tv.allowsUndo = true
        // It's a shell command, not prose: turn off every "smart" substitution so a typed single
        // quote stays `'` (not a curly `'`), `--` stays `--`, paths aren't auto-linked, etc.
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.textContainerInset = NSSize(width: z(6), height: z(6))
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.delegate = self
        tv.appearance = NSAppearance(named: t.key == "light" ? .aqua : .darkAqua)

        scroll.documentView = tv
        box.addSubview(scroll)
        customCommandView = tv
        return box
    }

    /// Tab / Shift-Tab inside the command box move focus (instead of inserting a tab), keeping the
    /// form's key-view loop intact. Return is left to insert a newline — submission is an explicit
    /// "Add"/"Save" click, matching the single-line fields.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertTab(_:)):
            textView.window?.selectNextKeyView(nil); return true
        case #selector(NSResponder.insertBacktab(_:)):
            textView.window?.selectPreviousKeyView(nil); return true
        default:
            return false
        }
    }

    // Keep the box's value in sync and repaint so the placeholder clears/returns as it empties.
    func textDidChange(_ notification: Notification) {
        if let tv = notification.object as? NSTextView {
            customCommand = tv.string
            tv.needsDisplay = true
        }
    }

    private func segButton(_ title: String, selected: Bool, t: Theme, frame: NSRect, action: @escaping () -> Void) -> ClickRow {
        let r = ClickRow(bg: selected ? t.accentbg : t.card, radius: z(7))
        r.hoverColor = selected ? nil : t.hover
        r.frame = frame
        r.onClick = action
        let l = label(title, sys(12, selected ? .semibold : .regular), selected ? t.accent : t.txt3, align: .center)
        l.frame = NSRect(x: 0, y: (frame.height - z(16)) / 2, width: frame.width, height: z(16))
        r.addSubview(l)
        return r
    }

    private func textButton(_ title: String, t: Theme, accent: Bool, frame: NSRect, action: @escaping () -> Void) -> ClickRow {
        let r = ClickRow(bg: accent ? t.accent : t.card, radius: z(7))
        r.hoverColor = accent ? nil : t.hover
        if !accent { r.layer?.borderWidth = 1; r.layer?.borderColor = t.line2.cgColor }
        r.frame = frame
        r.onClick = action
        let l = label(title, sys(12, .semibold), accent ? t.onacc : t.txt2, align: .center)
        l.frame = NSRect(x: 0, y: (frame.height - z(16)) / 2, width: frame.width, height: z(16))
        r.addSubview(l)
        return r
    }

    /// A field-styled dropdown for choosing the sidebar folder. Shows the current folder's name
    /// (or "Ungrouped" when unset or dangling) and pops an `NSMenu` on click — mirroring the rail's
    /// "Move to folder" menu. The selection lives in `folderId` (the source of truth); this control
    /// is rebuilt to reflect it on every `layout()`, like the text fields.
    private func folderPicker(t: Theme, frame: NSRect) -> ClickRow {
        let r = ClickRow(bg: t.card, radius: z(7))
        r.hoverColor = t.hover
        r.layer?.borderWidth = 1
        r.layer?.borderColor = t.line2.cgColor
        r.frame = frame
        let name = label(currentFolderName(), sys(12.5), t.txt)
        name.frame = NSRect(x: z(8), y: (frame.height - z(16)) / 2, width: frame.width - z(30), height: z(16))
        r.addSubview(name)
        let chevron = label("⌄", sys(13), t.txt4, align: .center)
        chevron.frame = NSRect(x: frame.width - z(24), y: (frame.height - z(16)) / 2 - z(2), width: z(16), height: z(16))
        r.addSubview(chevron)
        r.onClick = { [weak self, weak r] in self?.showFolderMenu(from: r) }
        return r
    }

    /// The COLOR row (#102): None plus the eight palette colors as round swatches in this theme's
    /// shades, the current choice ringed. Like the favorite toggle, a click updates `color` (the
    /// source of truth) and the row is rebuilt to reflect it on the next `layout()`.
    private func addColorSwatches(to card: NSView, t: Theme, left: CGFloat, top: CGFloat) {
        let size = z(26), gap = z(8), dot = z(16)
        let options: [ConnectionColor?] = [nil] + ConnectionColor.allCases
        for (index, option) in options.enumerated() {
            let hit = ClickRow(radius: size / 2)
            hit.hoverColor = t.hover
            hit.frame = NSRect(x: left + CGFloat(index) * (size + gap), y: top, width: size, height: size)
            hit.toolTip = option?.label ?? "None"
            if option == color {
                hit.layer?.borderWidth = z(1.5)
                hit.layer?.borderColor = t.txt.cgColor
            }
            let inset = (size - dot) / 2
            if let option {
                let fill = Dot(t.swatch(option), dot)
                fill.frame.origin = NSPoint(x: inset, y: inset)
                hit.addSubview(fill)
            } else {
                let ring = BoxView(radius: dot / 2, border: t.txt4)
                ring.frame = NSRect(x: inset, y: inset, width: dot, height: dot)
                hit.addSubview(ring)
                let slash = centeredGlyph("╱", sys(10), t.txt4, in: CGSize(width: size, height: size))
                hit.addSubview(slash)
            }
            hit.onClick = { [weak self] in self?.selectColor(option) }
            card.addSubview(hit)
        }
    }

    private func currentFolderName() -> String {
        guard let folderId, let folder = store.domainFolders.first(where: { $0.id == folderId })
        else { return "Ungrouped" }
        return folder.name
    }

    /// Pop the folder menu just under the dropdown: an "Ungrouped" item plus one per folder (in rail
    /// order), the current one check-marked. Each carries its folder id (empty string = Ungrouped).
    private func showFolderMenu(from anchor: ClickRow?) {
        guard let anchor else { return }
        let menu = NSMenu()
        let ungrouped = NSMenuItem(title: "Ungrouped", action: #selector(selectFolder(_:)), keyEquivalent: "")
        ungrouped.target = self
        ungrouped.representedObject = ""
        ungrouped.state = folderId == nil ? .on : .off
        menu.addItem(ungrouped)
        let folders = store.domainFolders
        if !folders.isEmpty { menu.addItem(.separator()) }
        for folder in folders {
            let item = NSMenuItem(title: folder.name, action: #selector(selectFolder(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = folder.id.uuidString
            item.state = folder.id == folderId ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height), in: anchor)
    }

    @objc private func selectFolder(_ sender: NSMenuItem) {
        let raw = sender.representedObject as? String
        folderId = (raw?.isEmpty == false) ? raw.flatMap { UUID(uuidString: $0) } : nil
        setNeedsRebuild()
    }

    private func message(for error: ConnectionValidationError) -> String {
        switch error {
        case .emptyName: return "Name is required"
        case .emptyHost: return "Host is required"
        case .invalidPort: return "Port must be 1–65535"
        case .emptyPath: return "Folder path is required"
        case .emptyTailscaleHost: return "Tailscale address is empty"
        case .invalidTailscaleHost: return "Tailscale address can't start with “-”"
        }
    }

    // MARK: Actions

    private func submit() {
        syncFromFields()
        let draft = makeDraft()
        let run = save
        Task { @MainActor in
            guard let outcome = try? await run(draft) else { return }
            switch outcome {
            case let .saved(connection): onSaved?(connection)
            case let .invalid(found):
                errors = found
                // The rebuild drops keyboard focus; put it back where the missing address goes.
                focusTailscale = found.contains(.emptyTailscaleHost) || found.contains(.invalidTailscaleHost)
                setNeedsRebuild()
            }
        }
    }

    private func makeDraft() -> ConnectionDraft {
        let resolved: Domain.ConnectionKind
        switch kind {
        case .ssh:
            let parsedPort = Int(port.trimmingCharacters(in: .whitespaces)) ?? -1
            let trimmedUser = user.trimmingCharacters(in: .whitespaces)
            resolved = .ssh(host: host, port: parsedPort, user: trimmedUser.isEmpty ? nil : trimmedUser)
        case .folder:
            resolved = .localFolder(path: path)
        }
        // Custom command is SSH-only; the use case re-trims and normalizes blank to nil.
        let trimmedCustom = customCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let customCmd = (kind == .ssh && !trimmedCustom.isEmpty) ? trimmedCustom : nil
        return ConnectionDraft(id: editing?.id, name: name, kind: resolved,
                               isFavorite: isFavorite, customCommand: customCmd, folderId: folderId,
                               color: color, tailscaleHost: (kind == .ssh && tailscaleOn) ? tailscaleHost : nil)
    }

    private func selectKind(_ k: ConnKind) {
        syncFromFields()
        kind = k
        errors = []
        setNeedsRebuild()
    }

    private func toggleTailscale() {
        syncFromFields()
        tailscaleOn.toggle()
        focusTailscale = tailscaleOn
        errors.removeAll { $0 == .emptyTailscaleHost || $0 == .invalidTailscaleHost }
        setNeedsRebuild()
    }

    private func toggleFavorite() {
        syncFromFields()
        isFavorite.toggle()
        setNeedsRebuild()
    }

    private func selectColor(_ choice: ConnectionColor?) {
        syncFromFields()
        color = choice
        setNeedsRebuild()
    }

    private func chooseFolder() {
        syncFromFields()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
            setNeedsRebuild()
        }
    }

    private func focusIfNeeded() {
        if focusTailscale, let window, let tailscaleField {
            focusTailscale = false
            window.makeFirstResponder(tailscaleField)
            return
        }
        guard !didFocus, let window, let nameField else { return }
        didFocus = true
        window.makeFirstResponder(nameField)
    }
}

/// An editable `NSTextView` that draws a placeholder string when empty — `NSTextView` has no
/// built-in placeholder, unlike the bezeled `NSTextField`s the rest of the form uses.
final class PlaceholderTextView: NSTextView {
    var placeholder = ""
    var placeholderColor: NSColor = .placeholderTextColor

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: placeholderColor
        ]
        let pad = textContainer?.lineFragmentPadding ?? 0
        placeholder.draw(at: NSPoint(x: textContainerInset.width + pad, y: textContainerInset.height),
                         withAttributes: attrs)
    }
}
