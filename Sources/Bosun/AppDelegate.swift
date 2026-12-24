import AppKit
import Application
import Domain
import os

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var root: BosunView!
    private var authController: GitHubAuthController!
    private var dataController: GitHubDataController!
    /// Drives opt-in background refresh (#57 → #97). Retained for the app's lifetime; started/stopped
    /// by its own `sync()` off a `store.observe` hook as the toggle and auth state change.
    private var refreshScheduler: GitHubRefreshScheduler!
    /// Links Mission Control tiles to their issue/PR by git branch. Nil outside `.normal` mode.
    private var branchLinker: SessionBranchLinker?
    /// Polls each pane's Claude Code session for Mission Control tiles (#137). Nil in perf mode.
    private var agentActivity: AgentActivityMonitor?
    /// Loads the Mission Control Owners sidebar while it shows. Nil in perf mode.
    private var ownersController: OwnersController?
    /// Holds timed refreshes (the scheduler, the Owners tick) while nobody's looking (#160).
    private var refreshGate: RefreshGate?
    private var store: Store?
    /// Watches the dispatch pool from its own thread; a stall shows the notice and saves a report.
    private var dispatchHealth: DispatchHealthMonitor?
    /// Where stall reports go (`StallReporter.directory`), resolved at launch.
    private var stallReportFolder: URL?
    private var quitWatchdogArmed = false
    let ghostty = GhosttyApp.shared
    /// In-app auto-update via Sparkle (#57). Created at launch so the menu and Settings can ask whether
    /// updates are offered (they aren't on the Mac App Store). The only owner of the Sparkle dependency.
    private var updater: UpdaterController!
    /// The standard preferences window (#88), built on first open and reused thereafter — so it keeps
    /// its toolbar selection and frame for the session. Replaces the old in-window settings overlay.
    private lazy var settingsWindowController = SettingsWindowController(store: root.store, auth: authController,
                                                                         updater: updater)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Make hover tooltips (e.g. the truncated issue/PR titles in the right list) appear quickly
        // instead of after AppKit's ~1.5s default. `NSInitialToolTipDelay` is an undocumented but
        // long-stable default read in milliseconds; registering it (volatile, not persisted) before
        // any window exists applies it app-wide.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 300])

        ghostty.start()
        // Build the updater before the menu so installMenu() can decide whether to show "Check for
        // Updates…" (hidden on a Mac App Store build, where Sparkle is disabled). UI-test mode keeps
        // it off so Sparkle's launch-time alert never blocks a scripted run (like the Keychain bypass).
        updater = UpdaterController(enabled: CompositionRoot.appMode != .uiTest)
        installMenu()
        applyDockIcon()

        let preferences = CompositionRoot.makePreferencesStore()
        let store = Store(preferences: preferences)
        self.store = store
        let stallReportFolder = StallReporter.directory(appMode: CompositionRoot.appMode,
                                                        environment: ProcessInfo.processInfo.environment)
        self.stallReportFolder = stallReportFolder
        let dispatchHealth = DispatchHealthMonitor(reportFolder: stallReportFolder) { [weak store] stalled in
            store?.dispatchStalled = stalled
        }
        dispatchHealth.start()
        self.dispatchHealth = dispatchHealth
        (NSApp as? BosunApplication)?.onTerminate = { [weak self] in self?.quitStarted() }
        UITestFixtures.parkWorkersIfRequested(environment: ProcessInfo.processInfo.environment)
        let services = CompositionRoot.makeConnectionServices()
        let githubServices = CompositionRoot.makeGitHubAuthServices()
        let auth = GitHubAuthController(services: githubServices, store: store)
        self.authController = auth
        // Live GitHub data: load on sign-in, clear on sign-out. The hooks fire from `auth.restore()`
        // below when a Keychain token already exists, so a returning user sees data immediately.
        let data = GitHubDataController(api: githubServices.api, cache: githubServices.cache,
                                        store: store, addComment: githubServices.addComment,
                                        mergePullRequest: githubServices.mergePullRequest,
                                        closePullRequest: githubServices.closePullRequest,
                                        closeIssue: githubServices.closeIssue,
                                        editItem: githubServices.editItem,
                                        manageReviewers: githubServices.manageReviewers)
        self.dataController = data
        let branchLinker = githubServices.branchLink.map { SessionBranchLinker(resolve: $0, store: store) }
        self.branchLinker = branchLinker
        let agentActivity = CompositionRoot.makePollAgentActivity().map { AgentActivityMonitor(poll: $0, store: store) }
        self.agentActivity = agentActivity
        let refreshGate = RefreshGate()
        self.refreshGate = refreshGate
        let owners = githubServices.owners.map {
            OwnersController(load: $0, blockers: githubServices.blockers, store: store, gate: refreshGate)
        }
        self.ownersController = owners
        auth.onSignedIn = { [weak data] in data?.load() }
        auth.onSignedOut = { [weak data, weak branchLinker, weak owners] in
            data?.clear()
            branchLinker?.signedOut()
            owners?.signedOut()
        }
        // A revoked/expired token (repeated 401s) signs out and reopens the device-flow sheet.
        data.onUnauthorized = { [weak auth] in auth?.handleSessionExpired() }
        // Background auto-refresh (#97): the scheduler starts/stops itself as the toggle and auth state
        // change. `store.observe` fires on `notify()` — which covers both the auth-state change (sign
        // in/out) and the pref toggle/interval `changed()` — and `sync()` is idempotent, so these
        // frequent notifications cost a no-op comparison unless the run/stop decision actually flips.
        let scheduler = GitHubRefreshScheduler(store: store, data: data, api: githubServices.api, gate: refreshGate)
        self.refreshScheduler = scheduler
        store.observe { [weak scheduler] in scheduler?.sync() }
        let root = BosunView(store: store, ghostty: ghostty, connections: services,
                                 auth: auth, data: data, branchLinker: branchLinker, owners: owners,
                                 agentActivity: agentActivity)
        self.root = root
        refreshGate.watch(root.windowPresence)
        refreshGate.onOpen { [weak scheduler, weak owners] in
            scheduler?.gateOpened()
            owners?.gateOpened()
        }
        // Same idempotent pattern as the scheduler: re-checks every pane once when linking turns on
        // (signed in and in Mission Control). Registered after BosunView so the dock is attached.
        store.observe { [weak branchLinker] in branchLinker?.sync() }
        // Claude Code activity (#137): polls while the setting is on and Mission Control shows.
        store.observe { [weak agentActivity] in agentActivity?.sync() }
        agentActivity?.sync()
        // The Owners sidebar loads when it appears and ticks while it shows (same idempotent sync).
        store.observe { [weak owners] in owners?.sync() }

        let win = DismissingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1340, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        // Close an open View/Status dropdown on a click anywhere outside it (the menu and its toggle
        // buttons publish their no-dismiss regions in `store.menuDismissRects`). The plain overlay
        // menus can't dismiss themselves, and app-level NSEvent monitors don't see clicks here.
        win.onMouseDown = { [weak store, weak self] pointInWindow in
            // Close the detail pane's label/assignee picker on a click outside it (issue #71).
            self?.root?.windowMouseDown(at: pointInWindow)
            guard let store, store.viewMenuOpen || store.statusMenuOpen else { return }
            if !store.menuDismissRects.contains(where: { $0.contains(pointInWindow) }) {
                store.viewMenuOpen = false
                store.statusMenuOpen = false
            }
        }
        // ⌘= (the unshifted +/= key) zooms in too, matching the menu's ⌘+ without a duplicate item.
        win.onZoomIn = { [weak self] in self?.zoomIn() }
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.title = "Bosun"
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 1100, height: 720)
        win.contentView = root
        // Persist & restore the window's position and size across launches. AppKit's frame autosave
        // writes the frame to defaults on every move/resize, restores it here synchronously *before*
        // the window is shown (so there's no centered-then-jump flicker), and constrains a stale
        // off-screen frame back onto a connected display. First launch (no saved frame) falls back to
        // centered at the default size. Window geometry is OS-window state, so it lives in AppKit's
        // autosave rather than the app's `Preferences` blob — which is restored asynchronously after
        // the window is already on screen (see `restoreState`) and would otherwise cause that jump.
        if !win.setFrameUsingName("BosunMainWindow") {
            win.center()
        }
        win.setFrameAutosaveName("BosunMainWindow")
        win.makeKeyAndOrderFront(nil)
        // Traffic lights sit over our custom titlebar; keep them in place.
        win.standardWindowButton(.closeButton)?.superview?.needsLayout = true

        self.window = win
        // Opacity is applied straight to the live window; restoring prefs (below) fires this once.
        store.onWindowAlpha = { [weak win] alpha in win?.alphaValue = alpha }
        // The window title tracks the active console tab (#73); BosunView pushes the new title here
        // whenever the active tab or its label changes — set only when it differs, since an agent's
        // spinner pushes the same title many times a second and each set re-renders the title (#159).
        store.onWindowTitle = { [weak win] title in
            if let win, win.title != title { win.title = title }
        }
        // Restore prefs first, then recompute signed-in state from the Keychain. The order matters:
        // `auth.restore()` can fire `data.load()`, which reconciles the *restored* `selectedRepoKey`
        // against the live orgs — so the key must be applied before the data load can run.
        restoreState(into: store, connections: services, preferences: preferences, then: auth)
        runAPISmokeIfRequested(githubServices.api)

        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { root.focusTerminal() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting always finishes. With a starved dispatch pool AppKit waits forever, on ⌘Q for its
    /// window-state save and after a Quit Apple event for its delegate round-trip, so the app could only
    /// be force-killed. `BosunApplication.terminate` calls this as every quit starts: it saves the
    /// preferences (`applicationWillTerminate` may never run) and arms a watchdog that ends the process if
    /// it is still running `QuitWatchdog.delay` later, after saving a stack report. A normal quit ends the
    /// process, watchdog included, in a fraction of a second.
    func quitStarted() {
        guard !quitWatchdogArmed, let folder = stallReportFolder else { return }
        quitWatchdogArmed = true
        store?.persist()
        Self.armQuitWatchdog(after: QuitWatchdog.delay(poolStalled: dispatchHealth?.isStalled ?? false),
                             reportFolder: folder)
    }

    private static func armQuitWatchdog(after delay: TimeInterval, reportFolder: URL) {
        let thread = Thread {
            Thread.sleep(forTimeInterval: delay)
            Log.app.fault("quit: still running \(delay, privacy: .public) s after quit was approved; ending the process")
            StallReporter.capture(.quit, into: reportFolder)
            _exit(0)
        }
        thread.name = "bosun.quit-watchdog"
        thread.start()
    }

    /// libghostty's app-wide focus follows Bosun's activation (#148); each surface tracks its own focus.
    func applicationDidBecomeActive(_ notification: Notification) { ghostty.setFocus(true) }
    func applicationDidResignActive(_ notification: Notification) { ghostty.setFocus(false) }

    /// Flush the latest UI state (notably the orgs panel's live scroll offset, which is mirrored into
    /// the store as the user scrolls but only written by a `persist()`) so a scroll-then-quit with no
    /// other change still restores where the user left off.
    func applicationWillTerminate(_ notification: Notification) {
        store?.persist()
    }

    /// Dev-only end-to-end probe of the live `GitHubAPI` client, off unless `BOSUN_API_SMOKE=1`.
    /// It fetches the viewer and their organizations and logs what decoded — proof the GraphQL +
    /// REST path works against real github.com, without wiring any of it into the UI (that's
    /// issue #4). The token comes from the Keychain (the signed-in user); set `BOSUN_GITHUB_TOKEN`
    /// to a PAT to probe without signing in. A run with no usable token logs `.unauthorized`.
    @MainActor
    private func runAPISmokeIfRequested(_ api: GitHubAPI) {
        guard ProcessInfo.processInfo.environment["BOSUN_API_SMOKE"] == "1" else { return }
        let envToken = ProcessInfo.processInfo.environment["BOSUN_GITHUB_TOKEN"]
        let client = (envToken?.isEmpty == false) ? CompositionRoot.makeGitHubAPI(token: envToken!) : api
        Task {
            do {
                let user = try await client.currentUser()
                Log.smoke.debug("viewer: \(user.login, privacy: .public) (\(user.name ?? "—", privacy: .public))")
                let personal = try await client.viewerRepositories()
                Log.smoke.debug("personal repos: \(personal.count)")
                let orgs = try await client.organizations()
                Log.smoke.debug("organizations: \(orgs.count)")
                for org in orgs.prefix(5) {
                    let top = org.repositories.first.map {
                        "\($0.name) [issues \($0.openIssues), PRs \($0.openPullRequests)]"
                    } ?? "—"
                    Log.smoke.debug("  \(org.login, privacy: .public): \(org.repositories.count) repos, e.g. \(top, privacy: .public)")
                }
            } catch let error as GitHubAPIError {
                Log.smoke.error("GitHubAPIError: \(String(describing: error), privacy: .public)")
            } catch {
                Log.smoke.error("error: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Restores saved UI preferences (theme, terminal height, selection, window opacity) and then
    /// loads persisted connections into the rail. Preferences are applied first so the restored
    /// connection selection is honored when it still exists in the loaded list; otherwise the
    /// selection falls back to the first connection. The rail starts empty until a connection is added.
    ///
    /// `auth.restore()` runs last, after the prefs are applied: it may trigger `data.load()`, which
    /// restores the saved `selectedRepoKey` by reconciling it against the live orgs — so the key has
    /// to be in place before that load can run (otherwise the auto-select would overwrite it).
    private func restoreState(into store: Store,
                              connections services: ConnectionServices,
                              preferences: PreferencesStore,
                              then auth: GitHubAuthController) {
        let connectionStore = services.store
        Task { @MainActor in
            store.applyPersisted(await preferences.load())
            await Self.loadConnections(into: store, from: connectionStore)
            // Logged unconditionally, and outside the `if let` below: when sync is unavailable there
            // is no decorator to report anything, and "why is the checkbox greyed out?" is exactly the
            // question a diagnostics report then has to answer on its own.
            Log.sync.notice("\(ICloudCapability.diagnosticSummary, privacy: .public)")
            if let icloud = services.icloud {
                // iCloud sync (#83): a remote merge (another device wrote) re-reads the merged store
                // into the rail via `notify`; the Settings toggle flips sync on/off; the persisted
                // enabled state is applied once here so a returning user resumes syncing at launch.
                await icloud.start(onRemoteChange: { [weak store] in
                    guard let store else { return }
                    Task { @MainActor in await Self.loadConnections(into: store, from: connectionStore) }
                }, onStatus: { [weak store] status in
                    Task { @MainActor in
                        Self.logSync(status)
                        store?.updateSyncStatus(status)
                    }
                })
                store.onSyncEnabledChanged = { enabled in Task { await icloud.setEnabled(enabled) } }
                await icloud.setEnabled(store.syncConnectionsICloud)
            }
            // Reopen the saved terminal tabs now that the connections they reference are loaded.
            await self.root?.restoreTerminalTabs()
            // Perf-profiling seam (`.perfSeed`, from `BOSUN_PERF_SEED`, used by scripts/perf-sim.sh):
            // hold the seeded on-disk GitHub cache resident with no live fetch, so peak memory under
            // heavy synthetic data can be sampled. The mode is resolved once in `CompositionRoot` (see
            // `AppMode`), so this reads that instead of re-parsing the environment. `.uiTest` and
            // `.normal` fall through to `auth.restore()`: in `.uiTest` the in-memory token flips the
            // session to signed-in and `onSignedIn` loads the seeded fake data — no Keychain, no dialog.
            if CompositionRoot.appMode == .perfSeed {
                store.authState = .signedIn
                self.dataController?.loadFromCacheForPerf()
            } else {
                auth.restore()   // recompute signed-in state from the Keychain (or the in-memory token)
            }
        }
    }

    /// One sync outcome, one log line. `.error` for a failure (lost functionality the user cares
    /// about) and `.notice` otherwise — both are persisted by the unified log, so both reach **Help →
    /// Copy Diagnostics**. `.debug` would not: it is dropped before the store, which is why the
    /// routine successes are logged at `.notice` rather than the level their volume suggests.
    private static func logSync(_ status: SyncStatus) {
        switch status {
        case .off:              Log.sync.notice("sync disabled")
        case .syncing:          Log.sync.notice("sync enabled, reconciling")
        case .synced:           Log.sync.notice("pushed to iCloud")
        case .failed(let why):  Log.sync.error("\(why, privacy: .public)")
        }
    }

    /// Load (or reload) persisted connections + folders into the rail, keeping the selected connection
    /// valid (a removed one falls back to the first). Shared by launch restore and the iCloud
    /// remote-change handler (#83); a `static` so the `@Sendable` handler captures no `self`.
    @MainActor
    private static func loadConnections(into store: Store, from connectionStore: ConnectionStore) async {
        if let list = try? await connectionStore.all() {
            store.domainConnections = list
            if !list.contains(where: { $0.id.uuidString == store.selectedConnId }) {
                store.selectedConnId = list.first?.id.uuidString ?? ""
            }
        }
        store.domainFolders = (try? await connectionStore.folders()) ?? []
    }

    @objc private func newConnection() {
        root.store.editingConnId = nil
        root.store.newConnectionOpen = true
    }

    @objc private func openSettings() {
        settingsWindowController.showWindow(nil)
    }

    // MARK: Zoom (Bosun menu)

    /// True when the live terminal surface holds focus, so ⌘± should zoom just the console.
    private var isConsoleFocused: Bool { window?.firstResponder is GhosttySurfaceView }

    /// Contextual zoom (⌘+ / ⌘− / ⌘0): when the console is focused, zoom only that terminal (via
    /// libghostty's native font zoom); otherwise zoom the whole GUI — fonts, layout geometry, and the
    /// terminal font in lockstep — via `Store.uiZoom`. The main menu dispatches these before the
    /// focused view sees the keystroke, and the focus check happens at action time, so a ⌘+ typed
    /// into the terminal grows just the terminal while one typed elsewhere grows the whole app.
    @objc private func zoomIn() { isConsoleFocused ? root.zoomTerminalIn() : zoomAppIn() }
    @objc private func zoomOut() { isConsoleFocused ? root.zoomTerminalOut() : zoomAppOut() }
    @objc private func zoomActualSize() { isConsoleFocused ? root.zoomTerminalReset() : zoomAppActualSize() }

    /// Whole-app zoom: scales the entire GUI + terminal in lockstep via `Store.uiZoom`. Used by the
    /// contextual handlers above for the non-console path (the menu has no direct items for these).
    private func zoomAppIn() { root.store.uiZoom = root.store.uiZoom.zoomedIn() }
    private func zoomAppOut() { root.store.uiZoom = root.store.uiZoom.zoomedOut() }
    private func zoomAppActualSize() { root.store.uiZoom = root.store.uiZoom.reset() }

    /// Standard macOS about panel. Version + build come from the bundle's Info.plist (stamped by
    /// scripts/package-app.sh from the release tag); a bare `swift build` executable has no Info.plist,
    /// so `AppVersion` resolves those nil values to a "dev" marker rather than a misleading "0.0.0 (0)".
    /// The icon is passed explicitly: the panel reads a bundle icon file (absent in a bare executable)
    /// and does NOT fall back to `NSApp.applicationIconImage`, so without this it shows a generic icon.
    @objc private func openAbout() {
        let info = Self.appVersionInfo()
        // The panel renders "Version <applicationVersion> (<version>)", defaulting each field to the
        // Info.plist's CFBundleShortVersionString / CFBundleVersion. Override BOTH explicitly: feeding
        // the combined string into one field would double-print the build, and an empty `.version`
        // suppresses the parenthetical so a placeholder build ("0", dropped by AppVersion) shows none.
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "Bosun",
            .applicationVersion: info.shortVersion,
            .version: info.build ?? "",
            .credits: aboutCredits(),
        ]
        if let icon = NSApp.applicationIconImage { options[.applicationIcon] = icon }
        NSApp.orderFrontStandardAboutPanel(options: options)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Credits for the about panel: a link to the repo and attribution for the vendored terminal.
    /// `.link` attributes are clickable — the panel opens them in the default browser, so no handler
    /// is needed (cf. `NSWorkspace.shared.open` used elsewhere for manual link taps).
    private func aboutCredits() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.paragraphSpacing = 6
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        func linked(_ text: String, _ url: String) -> NSAttributedString {
            let s = NSMutableAttributedString(string: text, attributes: base)
            s.addAttribute(.link, value: url, range: NSRange(location: 0, length: s.length))
            return s
        }
        let credits = NSMutableAttributedString()
        credits.append(linked("github.com/pilothouse/bosun", "https://github.com/pilothouse/bosun"))
        credits.append(NSAttributedString(string: "\n\nTerminal powered by ", attributes: base))
        credits.append(linked("ghostty / libghostty", "https://github.com/ghostty-org/ghostty"))
        return credits
    }

    @objc private func focusSearch() {
        root.focusConnectionSearch()
    }

    /// Sets the dock/app icon at runtime — for a bare SwiftPM executable only. It ships no `.app`
    /// bundle or Info.plist to carry an `.icns`, so the icon — `Resources/AppIcon.png`, the
    /// bosun's-call mark extracted from the design system (also kept as source in
    /// `Assets/AppIcon/bosun-pipe.svg`) — is bundled as a package resource and applied to `NSApp` here.
    ///
    /// A packaged `.app` skips this: `scripts/package-app.sh` builds `AppIcon.icns` with the same
    /// grid inset, and the Dock and About panel read it from the bundle. Rendering a second copy at
    /// launch cost ~64 MB and ~70 ms there (#121).
    private func applyDockIcon() {
        guard Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") == nil else { return }
        guard let url = Self.bundledResourceURL("AppIcon", withExtension: "png"),
              let mark = NSImage(contentsOf: url) else {
            Log.app.notice("AppIcon.png missing from bundle resources")
            return
        }
        NSApp.applicationIconImage = Self.gridInsetIcon(mark, pixels: 512)
    }

    /// The design mark is full-bleed (the squircle fills the whole canvas), but macOS sizes dock
    /// icons against a grid where the rounded-square body covers ~80% of the tile, leaving a
    /// transparent margin. Drawn full-bleed it reads slightly larger than its neighbors, so it is
    /// inset onto a transparent canvas to match the system footprint (824 of 1024 = Apple's macOS
    /// app-icon grid). `package-app.sh` applies the same inset to the `.icns`.
    ///
    /// Rendered once into an explicit `pixels`-square bitmap: 512 px covers the largest Dock tile
    /// (256 pt magnified on a 2× display). `lockFocus` on a 1024 pt image allocated a 2048 px
    /// backing on a 2× display, and AppKit kept more copies of it (#121).
    private static func gridInsetIcon(_ mark: NSImage, pixels: Int) -> NSImage {
        let side = CGFloat(pixels)
        let inset = (side - side * 824.0 / 1024.0) / 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return mark }
        rep.size = NSSize(width: side, height: side)   // 1 pt per pixel
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        mark.draw(in: NSRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2),
                  from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        let icon = NSImage(size: rep.size)
        icon.addRepresentation(rep)
        return icon
    }

    /// Locate a file inside the SwiftPM resource bundle (`Bosun_Bosun.bundle`) without going through
    /// the generated `Bundle.module` accessor — which `fatalError`s on first access if it can't find
    /// the bundle. That accessor only looks at `Bundle.main.bundleURL/Bosun_Bosun.bundle` (the bare
    /// executable's directory, or — fatally — a `.app`'s *root*, where the bundle is never placed) and
    /// the absolute build-machine path baked in at compile time. In a packaged `.app` the bundle lives
    /// in `Contents/Resources/` (the standard, code-signable spot), so on any machine that isn't the
    /// build machine `Bundle.module` misses both paths and aborts the process at launch — the app
    /// "bounces once and vanishes" with no window. This lookup checks the real locations and returns
    /// nil instead of crashing, so a missing resource degrades (no custom dock icon) rather than kills.
    private static func bundledResourceURL(_ name: String, withExtension ext: String) -> URL? {
        let bundleName = "Bosun_Bosun.bundle"
        // `.app`: Contents/Resources/ (resourceURL). Bare `swift run` exe: the binary's own directory
        // (bundleURL == resourceURL there). Both are where SwiftPM actually stages the bundle.
        let roots = [Bundle.main.resourceURL, Bundle.main.bundleURL]
        for root in roots.compactMap({ $0 }) {
            let bundleURL = root.appendingPathComponent(bundleName)
            if let bundle = Bundle(url: bundleURL),
               let url = bundle.url(forResource: name, withExtension: ext) {
                return url
            }
        }
        // Defensive last resort: the resource sitting loose in the main bundle.
        return Bundle.main.url(forResource: name, withExtension: ext)
    }

    private func installMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(title: "About Bosun", action: #selector(openAbout), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        // "Check for Updates…" (Sparkle, #57). Omitted entirely on a Mac App Store build, where the
        // updater is disabled. The item validates against Sparkle (greys out mid-check) via the
        // UpdaterController's NSMenuItemValidation.
        if updater.isAvailable {
            appMenu.addItem(.separator())
            let updatesItem = NSMenuItem(title: "Check for Updates…",
                                         action: #selector(UpdaterController.checkForUpdates(_:)),
                                         keyEquivalent: "")
            updatesItem.target = updater
            appMenu.addItem(updatesItem)
        }
        appMenu.addItem(.separator())
        // Zoom is grouped under a single "Zoom ▸" submenu in the Bosun menu. Each item zooms
        // contextually — the focused console, else the whole app (see `zoomIn`). Key equivalents fire
        // from a closed submenu, so the shortcuts work without opening it.
        let zoomItem = NSMenuItem(title: "Zoom", action: nil, keyEquivalent: "")
        let zoomMenu = NSMenu(title: "Zoom")
        addZoomItem(to: zoomMenu, "Zoom In", #selector(zoomIn), "+")
        addZoomItem(to: zoomMenu, "Zoom Out", #selector(zoomOut), "-")
        addZoomItem(to: zoomMenu, "Actual Size", #selector(zoomActualSize), "0")
        zoomItem.submenu = zoomMenu
        appMenu.addItem(zoomItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Bosun", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        let newItem = NSMenuItem(title: "New Connection", action: #selector(newConnection), keyEquivalent: "n")
        newItem.target = self
        fileMenu.addItem(newItem)
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let searchItem = NSMenuItem(title: "Search Connections", action: #selector(focusSearch), keyEquivalent: "k")
        searchItem.target = self
        editMenu.addItem(searchItem)
        editItem.submenu = editMenu

        // Terminal ▸ split the focused console tab into panes (#68). Key equivalents fire from the
        // closed menu before the focused surface sees the keystroke (the same path as the zoom items),
        // and each action is gated on console focus so ⌘D in a text field doesn't split the terminal.
        let terminalItem = NSMenuItem()
        mainMenu.addItem(terminalItem)
        let terminalMenu = NSMenu(title: "Terminal")
        addPaneItem(to: terminalMenu, "Split Right", #selector(splitRight), "d", .command)
        addPaneItem(to: terminalMenu, "Split Down", #selector(splitDown), "d", [.command, .shift])
        terminalMenu.addItem(.separator())
        addPaneItem(to: terminalMenu, "Select Next Pane", #selector(selectNextPane), "]", .command)
        addPaneItem(to: terminalMenu, "Select Previous Pane", #selector(selectPreviousPane), "[", .command)
        terminalItem.submenu = terminalMenu

        installLayoutMenu(into: mainMenu)

        // Help ▸ diagnostics affordances (#59). Built in Diagnostics.swift to keep this file lean.
        installHelpMenu(into: mainMenu)

        NSApp.mainMenu = mainMenu
    }

    /// Add one ⌘-modified zoom menu item targeting self. The unshifted ⌘= compatibility shortcut is
    /// handled in `DismissingWindow.performKeyEquivalent`, not here, so the menu shows a single clean
    /// shortcut per row.
    private func addZoomItem(to menu: NSMenu, _ title: String, _ action: Selector, _ key: String) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = .command
        item.target = self
        menu.addItem(item)
    }

    /// Add one pane-split menu item (#68) targeting self, with an explicit modifier mask so ⇧⌘D reads
    /// distinctly from ⌘D.
    private func addPaneItem(to menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                            _ mods: NSEvent.ModifierFlags) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.target = self
        menu.addItem(item)
    }

    // MARK: Pane splits (Terminal menu, #68)

    /// Split / focus-move the focused console pane, but only when the console actually holds focus —
    /// so the shortcut is inert when the user is typing in a text field (mirrors the contextual zoom).
    @objc private func splitRight() { guard isConsoleFocused else { return }; root.splitTerminalRight() }
    @objc private func splitDown() { guard isConsoleFocused else { return }; root.splitTerminalDown() }
    @objc private func selectNextPane() { guard isConsoleFocused else { return }; root.focusNextPane() }
    @objc private func selectPreviousPane() { guard isConsoleFocused else { return }; root.focusPreviousPane() }
}

// MARK: Layout menu (Mission Control)

extension AppDelegate: NSMenuItemValidation {

    /// Layout ▸ switch between the classic columns and Mission Control, and drive Mission Control's
    /// modes / focus / tracker. Every shortcut is ⌃⌘-prefixed: menu key equivalents fire before the
    /// focused terminal sees the keystroke, and ⌃⌘ combos aren't something a shell or TUI expects.
    fileprivate func installLayoutMenu(into mainMenu: NSMenu) {
        let layoutItem = NSMenuItem()
        mainMenu.addItem(layoutItem)
        let menu = NSMenu(title: "Layout")
        addLayoutItem(to: menu, "Mission Control", #selector(toggleMissionControl), "m")
        menu.addItem(.separator())
        for (index, view) in MissionView.allCases.enumerated() {
            let item = addLayoutItem(to: menu, view.rawValue.capitalized, #selector(selectMissionView(_:)), "\(index + 1)")
            item.tag = index + 1
        }
        menu.addItem(.separator())
        addLayoutItem(to: menu, "More Tiles", #selector(moreTiles), "=")
        addLayoutItem(to: menu, "Fewer Tiles", #selector(fewerTiles), "-")
        menu.addItem(.separator())
        func key(_ code: Int) -> String { String(Character(UnicodeScalar(code)!)) }
        addLayoutItem(to: menu, "Next Tile", #selector(focusNextTile), key(NSRightArrowFunctionKey))
        addLayoutItem(to: menu, "Previous Tile", #selector(focusPreviousTile), key(NSLeftArrowFunctionKey))
        addLayoutItem(to: menu, "Next Page", #selector(nextPage), key(NSDownArrowFunctionKey))
        addLayoutItem(to: menu, "Previous Page", #selector(previousPage), key(NSUpArrowFunctionKey))
        addLayoutItem(to: menu, "Next Waiting Session", #selector(jumpToNextWaiting), "j")
        menu.addItem(.separator())
        addLayoutItem(to: menu, "Toggle Owners", #selector(toggleMissionTracker), "t")
        layoutItem.submenu = menu
    }

    @discardableResult
    private func addLayoutItem(to menu: NSMenu, _ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = [.control, .command]
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func toggleMissionControl() { root.toggleWorkspaceLayout() }
    @objc private func selectMissionView(_ sender: NSMenuItem) { root.setMissionView(sender.tag) }
    @objc private func moreTiles() { root.stepMissionLayout(1) }
    @objc private func fewerTiles() { root.stepMissionLayout(-1) }
    @objc private func nextPage() { root.flipMissionPage(1) }
    @objc private func previousPage() { root.flipMissionPage(-1) }
    @objc private func focusNextTile() { root.cycleMissionFocus(1) }
    @objc private func focusPreviousTile() { root.cycleMissionFocus(-1) }
    @objc private func jumpToNextWaiting() { root.jumpToNextWaiting() }
    @objc private func toggleMissionTracker() { root.toggleMissionTracker() }

    /// Check the Mission Control item while it's the active layout; the mode / focus / tracker items
    /// only apply inside Mission Control.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleMissionControl):
            item.state = root.isMissionControl ? .on : .off
            return true
        case #selector(selectMissionView(_:)):
            item.state = root.isMissionControl && MissionView.forShortcut(item.tag) == root.store.missionView ? .on : .off
            return root.isMissionControl
        case #selector(moreTiles), #selector(fewerTiles), #selector(nextPage), #selector(previousPage):
            return root.isMissionControl && root.store.missionView == .grid
        case #selector(focusNextTile), #selector(focusPreviousTile), #selector(toggleMissionTracker),
             #selector(jumpToNextWaiting):
            return root.isMissionControl
        default:
            return true
        }
    }
}
