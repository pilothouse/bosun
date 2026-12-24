import AppKit
import Application
import Domain

/// Shared UI state for Bosun. Views register an `observe` closure that
/// fires on any data/theme change (used to re-apply content + colors).
final class Store {
    enum Tab: String { case prs, issues }   // rawValue is the stable persistence key
    enum GroupBy: String, CaseIterable {
        case none = "Flat list"
        case parent = "By parent"
        case blocked = "By blocked-by"

        /// Stable key for persistence, independent of the display `rawValue` above (so renaming a
        /// label never invalidates a stored value). See `Preferences.groupBy`.
        var storageKey: String {
            switch self { case .none: "none"; case .parent: "parent"; case .blocked: "blocked" }
        }
        init(storageKey: String?) {
            switch storageKey {
            case "parent": self = .parent
            case "blocked": self = .blocked
            default: self = .none
            }
        }
    }

    /// GitHub sign-in state. Deliberately NOT persisted in `Preferences` — the token lives in the
    /// Keychain, and this is recomputed at launch from `GitHubTokenStore.load()`. It drives the
    /// device-flow overlay (the authenticating cases) and the Settings "Account" section.
    enum AuthState: Equatable {
        case signedOut
        case authenticatingPending                  // sheet open, device code not yet returned
        case authenticating(Domain.DeviceCodeGrant) // device code issued; user is entering it
        case signedIn
        case authError(String)                      // request/poll failed; sheet shows the reason
    }

    var themeKey = "operator" { didSet { if oldValue != themeKey { changed() } } }
    var theme: Theme { Theme.named(themeKey) }

    var railCollapsed = false { didSet { if oldValue != railCollapsed { notify() } } }
    /// Whether the right organizations panel is collapsed. Session-only (mirrors `railCollapsed`):
    /// a `notify()` so the toggle slides without persisting, matching the left-rail behavior.
    var repoPanelCollapsed = false { didSet { if oldValue != repoPanelCollapsed { notify() } } }
    /// Whether the PR detail's `ACTIONS` (CI checks) section is collapsed. Global and persisted
    /// (the `groupBy` precedent), so a change repaints the open PR and survives relaunch, shared
    /// across every PR.
    var prChecksCollapsed = false { didSet { if oldValue != prChecksCollapsed { changed() } } }
    /// Whether the PR detail's `FILES CHANGED` section is collapsed. Global and persisted, exactly
    /// like `prChecksCollapsed`; a change repaints the open PR and survives relaunch.
    var prFilesCollapsed = false { didSet { if oldValue != prFilesCollapsed { changed() } } }
    /// Whether the detail pane's `COMMENTS` thread is collapsed. Global and persisted, like
    /// `prChecksCollapsed`; the composer stays visible when collapsed.
    var prCommentsCollapsed = false { didSet { if oldValue != prCommentsCollapsed { changed() } } }
    /// Whether the org panel hides repos with zero open issues+PRs. Global, persisted; a change
    /// re-filters every org's repos instantly via `visibleOrgs`. Off (show all) by default.
    var skipEmptyRepos = false { didSet { if oldValue != skipEmptyRepos { visibleOrgsMemo = nil; changed() } } }
    /// Whether GitHub data refreshes itself in the background, one scoped fetch at a time (#97). Global,
    /// persisted; a change is observed by `GitHubRefreshScheduler`, which starts/stops the timer. Off
    /// (opt-in) by default.
    var githubAutoRefreshEnabled = false { didSet { if oldValue != githubAutoRefreshEnabled { changed() } } }
    /// How often (minutes) each background-refresh unit goes stale. Persisted; the scheduler reads it
    /// fresh each tick, so a change takes effect without a restart. Clamped by `Preferences`.
    var githubAutoRefreshIntervalMinutes = 15 { didSet { if oldValue != githubAutoRefreshIntervalMinutes { changed() } } }
    /// The active item tab and the list grouping ("View"). Persisted, so they're restored on relaunch
    /// (the restored item's kind can still flip the tab — see `GitHubDataController.reconcileSelection`).
    var tab: Tab = .prs { didSet { if oldValue != tab { changed() } } }
    var groupBy: GroupBy = .none { didSet { if oldValue != groupBy { changed() } } }
    /// How the issue/PR list is sorted (field + direction). Global and persisted (the `groupBy`
    /// precedent), so a change re-sorts the list instantly and survives relaunch. Default is
    /// date-descending — newest first. Applied in `listItems` via the pure `ItemSorting` rule.
    var sortField: ItemSortField = .default { didSet { if oldValue != sortField { changed() } } }
    var sortAscending = false { didSet { if oldValue != sortAscending { changed() } } }
    /// How each org's repos are ordered in the panel (by name, or busiest-first by open issue+PR
    /// count). Global, persisted; a change re-sorts every org's repos instantly via `visibleOrgs`.
    var repoOrdering: RepoOrderingMode = .byName { didSet { if oldValue != repoOrdering { visibleOrgsMemo = nil; changed() } } }
    /// How the org list itself is ordered (the manual drag order, by name, or by activity) and the
    /// direction. Independent of `repoOrdering`; global, persisted; a change re-orders the sidebar and
    /// the Manage sheet instantly via `visibleOrgs`. Default is manual — the user's drag order.
    var orgOrdering: OrgOrderingMode = .default { didSet { if oldValue != orgOrdering { visibleOrgsMemo = nil; changed() } } }
    var orgOrderAscending = true { didSet { if oldValue != orgOrderAscending { visibleOrgsMemo = nil; changed() } } }
    /// The lifecycle states the PR and issue lists are filtered to (and fetched for). Default
    /// open-only — the cheap fast path. Persisted; a change re-filters the list instantly and
    /// triggers a re-fetch in the matching scope (see `GitHubDataController.reloadCurrentItems`).
    var prStates: Set<GitHubItemState> = [.open] { didSet { if oldValue != prStates { changed() } } }
    var issueStates: Set<GitHubItemState> = [.open] { didSet { if oldValue != issueStates { changed() } } }
    var viewMenuOpen = false { didSet { if oldValue != viewMenuOpen { notify() } } }
    var statusMenuOpen = false { didSet { if oldValue != statusMenuOpen { notify() } } }
    /// Window-coordinate rects of an open dropdown's menu and its toggle buttons — the regions where
    /// a click must NOT dismiss the menu. Published by `RepoPanelView` each rebuild and read by the
    /// window's `sendEvent` to dismiss the dropdown on a click anywhere else. Not persisted.
    var menuDismissRects: [CGRect] = []
    var newConnectionOpen = false { didSet { if oldValue != newConnectionOpen { notify() } } }
    var manageOrgsOpen = false { didSet { if oldValue != manageOrgsOpen { notify() } } }
    var authState: AuthState = .signedOut { didSet { if oldValue != authState { notify() } } }

    var selectedConnId = "" { didSet { if oldValue != selectedConnId { changed() } } }
    var selectedItemId = "" { didSet { if oldValue != selectedItemId { changed() } } }
    var expandedOrgs: Set<String> = [] { didSet { if oldValue != expandedOrgs { notify() } } }
    /// Item ids (issue/PR numbers as strings) whose subtree is collapsed in the grouped list. A
    /// session-only UI toggle — not persisted, and reset when the repo changes (a stale number
    /// would otherwise hide an unrelated item in the next repo). See `RepoPanelView` grouped render.
    var collapsedItems: Set<String> = [] { didSet { if oldValue != collapsedItems { notify() } } }
    /// The orgs the user follows in the panel, as an ordered list of `Org.id`s. `nil` means the
    /// list was never customized — show every org GitHub returns (see `visibleOrgs`). Persisted.
    var followedOrgs: [String]? { didSet { if oldValue != followedOrgs { visibleOrgsMemo = nil; changed() } } }

    /// Live GitHub data, fetched by `GitHubDataController` after sign-in and projected onto the
    /// presentation structs the views render. Empty until the first fetch lands (or after sign-out).
    var orgs: [Org] = [] { didSet { if oldValue != orgs { visibleOrgsMemo = nil; notify() } } }
    var prs: [Item] = [] { didSet { if oldValue != prs { notify() } } }
    var issues: [Item] = [] { didSet { if oldValue != issues { notify() } } }
    /// The currently-selected repo as `owner/name`, shown in the titlebar/header; nil before a
    /// repo is picked. Drives which `prs`/`issues` the panel lists. Persisted, so the selection is
    /// restored on relaunch (see `GitHubDataController.applyOrgGroups` and `RepoSelection`).
    var selectedRepoKey: String? { didSet { if oldValue != selectedRepoKey { changed() } } }
    /// The currently-selected org as `Org.id`, painted with an accent row in the panel; "" when a
    /// repo (or nothing) is the active selection instead. Org and repo selection are mutually
    /// exclusive (see `RepoSelection.Selection`). Persisted, so the aggregate org scope is restored
    /// on relaunch.
    var selectedOrgId = "" { didSet { if oldValue != selectedOrgId { changed() } } }
    /// The orgs panel's vertical scroll offset, mirrored here so it rides the persisted snapshot and
    /// is restored on relaunch. Updated by `RepoPanelView` as the user scrolls; a plain property (no
    /// `notify`/`persist` on write) so scrolling never triggers a repaint or a write storm — it's
    /// captured by the next `persist()` (any change, or app termination).
    var orgsScrollOffset: Double = 0
    /// The fully-hydrated item (body tasks, comments, PR checks) for the open detail pane. Lead
    /// list items render immediately; this upgrades them once the detail fetch completes.
    var selectedItemDetail: Item? { didSet { if oldValue != selectedItemDetail { notify() } } }
    /// A user-facing message when a fetch fails (e.g. signed out, rate-limited); nil when healthy.
    var dataError: String? { didSet { if oldValue != dataError { notify() } } }
    /// The app's dispatch pool stopped running work (`DispatchHealthMonitor`): the window shows
    /// `StallNoticeView`. Not persisted.
    var dispatchStalled = false { didSet { if oldValue != dispatchStalled { notify() } } }
    /// Why the device-flow sheet was opened, when sign-in was *forced* by an expired/revoked token
    /// (vs. a user-initiated sign-in, which leaves this nil and shows no subtitle). Set by the auth
    /// controller's recovery; the sheet renders it under the title. Not persisted.
    var signInReason: String? { didSet { if oldValue != signInReason { notify() } } }
    /// The authenticated viewer, set by `GitHubDataController.load()` and cleared on sign-out. Not
    /// persisted (recomputed from the token at launch, like `authState`). Drives the composer avatar.
    var currentUser: Domain.GitHubUser? { didSet { if oldValue != currentUser { notify() } } }
    /// The Owners sidebar's items as `OwnersController` last loaded them (every owner, unfiltered, with
    /// when and whether the last refresh failed). Session-only: never persisted, never touches `prs` /
    /// `issues` or the classic selection; cleared on sign-out. A refresh that found nothing new
    /// (`showsSameList`) is stored without a `notify()`, so it relays nothing out (#160); the sidebar's
    /// minute clock moves its "Updated" age on.
    var ownersSnapshot: OwnersSnapshot = .empty {
        didSet { if !oldValue.showsSameList(as: ownersSnapshot) { notify() } }
    }
    /// Blocker edits on their way to GitHub, laid over the last load until it answers (then dropped:
    /// the loader's list holds the result, or nothing changed). The panel's message line after an edit.
    /// Both session-only, set by `OwnersController`.
    var ownersPendingEdits: [BlockerEdit] = [] { didSet { if oldValue != ownersPendingEdits { notify() } } }
    var ownersEditNote: OwnersEditNote? { didSet { if oldValue != ownersEditNote { notify() } } }

    /// The Owners items as the sidebar shows them: the last load with the pending blocker edits laid
    /// over it. `BlockerEditPolicy.applying` changes nothing when the load already has the edit.
    var ownersItems: [OwnerItem] {
        ownersPendingEdits.reduce(ownersSnapshot.items) { BlockerEditPolicy.applying($1, to: $0) }
    }
    /// Transient first-load flags: a region shows a spinner while its fetch is in flight *and* its
    /// collection is still empty, so a refresh over existing data never flashes one. Not persisted.
    var isLoadingOrgs = false { didSet { if oldValue != isLoadingOrgs { notify() } } }
    var isLoadingItems = false { didSet { if oldValue != isLoadingItems { notify() } } }
    var isLoadingDetail = false { didSet { if oldValue != isLoadingDetail { notify() } } }
    /// A user-initiated global refresh is in flight. Unlike the flags above (which only gate the
    /// cold-start spinner and stay false on a warm refresh over existing data), this stays true for
    /// the whole refresh so the orgs-panel button can show a spinner and ignore repeat clicks.
    var isRefreshing = false { didSet { if oldValue != isRefreshing { notify() } } }
    /// Whether the last PR/issue fetch bounded its closed/merged history (older items not loaded),
    /// so the panel can surface the cap. Transient, not persisted — recomputed on every fetch.
    var prsTruncated = false { didSet { if oldValue != prsTruncated { notify() } } }
    var issuesTruncated = false { didSet { if oldValue != issuesTruncated { notify() } } }

    /// The app-wide zoom level (⌘+ / ⌘− / ⌘0), persisted. Setting it mirrors the scale into the
    /// `Controls` global (`setUIScale`) so every font helper and laid-out constant reads the new
    /// value, then `changed()` rebuilds the whole view tree (each `layout()` re-reads the scale) and
    /// re-syncs the terminal font via `BosunView.applyTheme` → `TerminalContainerView.syncTerminal`.
    /// `setUIScale` runs even while restoring (it is *not* gated on `isLoading`), so a relaunch seats
    /// the saved zoom before `applyPersisted`'s final `refresh()` lays everything out at that scale.
    var uiZoom = Domain.UIZoom() {
        didSet {
            guard oldValue != uiZoom else { return }
            setUIScale(uiZoom.scale)
            changed()
        }
    }

    /// Window opacity. It drives the window directly (via `onWindowAlpha`) rather than a content
    /// rebuild, so it is deliberately not part of `notify` — otherwise dragging the opacity
    /// slider would tear down and rebuild the Settings popover under the cursor.
    var windowAlpha: CGFloat = 1.0 {
        didSet {
            guard !isLoading, oldValue != windowAlpha else { return }
            onWindowAlpha?(windowAlpha)
            persist()
        }
    }
    /// Set by the App layer to apply opacity to the live `NSWindow`.
    var onWindowAlpha: ((CGFloat) -> Void)?
    /// Set by the App layer to apply the active console tab's title to the live `NSWindow.title` (#73).
    /// Pushed directly like `onWindowAlpha`, not via `notify`, since the title is derived from the
    /// terminal dock (not store state) and recomputed by `BosunView` when the active tab changes.
    var onWindowTitle: ((String) -> Void)?

    /// Persisted connections (source of truth), loaded from the store at launch and mutated by
    /// the New-connection flow. The id of the connection the sheet is editing (nil = adding).
    var domainConnections: [Domain.Connection] = [] { didSet { if oldValue != domainConnections { notify() } } }
    /// Persisted user folders (source of truth), loaded from the store at launch beside
    /// `domainConnections`. Their array order is their rail order; `Connection.folderId` ties a
    /// connection to one of these (#82).
    var domainFolders: [Domain.Folder] = [] { didSet { if oldValue != domainFolders { notify() } } }
    var editingConnId: String?
    /// Folder ids (uuid strings) whose rail section is collapsed. Persisted (the `prChecksCollapsed`
    /// precedent) so the collapse survives relaunch; a toggle repaints the rail and saves. A stored
    /// id whose folder no longer exists is simply ignored on render (#82).
    var collapsedFolderIds: Set<String> = [] { didSet { if oldValue != collapsedFolderIds { changed() } } }

    /// How the center column splits the detail from the terminal. A discrete toggle (not a drag),
    /// so unlike `terminalHeight` it goes through `changed()` — it persists *and* notifies, which
    /// relayouts the center column to the new orientation.
    var splitAxis: Domain.SplitAxis = .vertical { didSet { if oldValue != splitAxis { changed() } } }

    /// Which side the terminal occupies: `false` (default) trailing — bottom/right; `true` leading
    /// — top/left. A discrete toggle like `splitAxis`, so it persists and relayouts via `changed()`.
    var terminalLeading: Bool = false { didSet { if oldValue != terminalLeading { changed() } } }

    /// The main window's arrangement: classic columns or the Mission Control tile grid. Persisted;
    /// `BosunView` swaps its regions and lends the terminal surfaces on change. See `WorkspaceLayout`.
    var workspaceLayout: Domain.WorkspaceLayout = .default { didSet { if oldValue != workspaceLayout { changed() } } }
    /// Mission Control's view (grid/focus), grid shape, grouping and tracker style. Persisted like
    /// `splitAxis`. See `MissionView` / `MissionLayoutPreset` / `MissionTrackerStyle`.
    var missionView: Domain.MissionView = .default { didSet { if oldValue != missionView { changed() } } }
    var missionLayout: Domain.MissionLayoutPreset = .default { didSet { if oldValue != missionLayout { changed() } } }
    var missionGroupByRepo = false { didSet { if oldValue != missionGroupByRepo { changed() } } }
    /// "Highlight activity" (#103): outline working/done tiles and dim quiet ones.
    var missionHighlightActivity = false { didSet { if oldValue != missionHighlightActivity { changed() } } }
    /// Highlight "needs you" (#112): a waiting session's tile gets an amber outline. Opt-in, persisted.
    var missionHighlightAttention = false { didSet { if oldValue != missionHighlightAttention { changed() } } }
    var missionTracker: Domain.MissionTrackerStyle = .default { didSet { if oldValue != missionTracker { changed() } } }

    /// Whether a background console tab raises an activity badge when it rings/notifies (#74).
    /// Global, persisted; the dock reads it in `bellRang` via `TerminalBellPolicy`. On by default.
    var terminalBellBadge = true { didSet { if oldValue != terminalBellBadge { changed() } } }

    /// Whether a connection pane whose link drops reconnects in place instead of ending (#109). Global,
    /// persisted; the dock reads it through `ConnectionExitPolicy`. On by default.
    var autoReconnect = true { didSet { if oldValue != autoReconnect { changed() } } }
    /// Mission Control tiles show each Claude Code session's activity (#137); see `Preferences.claudeActivity`.
    var claudeActivity = false { didSet { if oldValue != claudeActivity { changed() } } }

    /// Whether a busy console tab swaps its status dot for a spinner (#93). Global, persisted; the
    /// dock gates the swap on it in `tabView` after `TerminalBusyPolicy` flips the session's `isBusy`.
    /// Off by default — opt-in, since only tools that emit an explicit progress signal drive it.
    var terminalBusySpinner = false { didSet { if oldValue != terminalBusySpinner { changed() } } }

    /// Whether the focused pane of a split terminal tab is outlined with a green border (#68). Global,
    /// persisted; the dock reads it in `layoutFocusRing`. On by default — the ring only appears once a
    /// tab is split, and a single-pane tab never shows it.
    var terminalFocusRing = true { didSet { if oldValue != terminalFocusRing { changed() } } }

    /// Whether the unfocused panes of a split tab are dimmed to emphasize the focused one, like
    /// Ghostty's `unfocused-split-opacity` (#68). Global, persisted; the dock applies it in
    /// `layoutPanes`. On by default; only takes effect once a tab is split.
    var terminalDimUnfocused = true { didSet { if oldValue != terminalDimUnfocused { changed() } } }

    /// Whether a connection's console tab is titled "Folder/connection" instead of the bare name
    /// (#99). Global, persisted; the dock recomposes open tabs via `relabelConnectionTabs` on
    /// `notify`. On by default — an ungrouped connection always shows the bare name. See `tabTitle`.
    var terminalShowFolderInTab = true { didSet { if oldValue != terminalShowFolderInTab { changed() } } }

    /// The Ghostty-style terminal options (font, cursor, padding, option-as-alt, notifications) the
    /// Settings TERMINAL pane edits (#67). Mirrors the `uiZoom` precedent: its `didSet` pushes the
    /// value into the `Controls` `terminalConfig` global *even while restoring* (so the seed config a
    /// surface is built from is already correct), then — once not loading — `changed()` repaints,
    /// which runs `BosunView.applyTheme → TerminalContainerView.syncTerminal` to re-apply the new
    /// config to every open surface. The setting panes mutate sub-fields (`store.terminalConfig.x`),
    /// which re-fires this whole-struct `didSet`.
    var terminalConfig = TerminalConfig() {
        didSet {
            guard oldValue != terminalConfig else { return }
            setTerminalConfig(terminalConfig)
            guard !isLoading else { return }
            changed()
        }
    }

    /// Whether connections + folders sync via iCloud (#83). Opt-in (off by default). Persisted via
    /// `changed()` like `terminalBellBadge`; `onSyncEnabledChanged` lets the App layer flip the
    /// underlying iCloud store, which runs an initial sync when turned on. Guarded by `isLoading`
    /// (the `windowAlpha` precedent) so restoring the saved value at launch doesn't re-fire the hook —
    /// `AppDelegate` applies the persisted state to the store explicitly.
    var syncConnectionsICloud = false {
        didSet {
            guard !isLoading, oldValue != syncConnectionsICloud else { return }
            onSyncEnabledChanged?(syncConnectionsICloud)
            changed()
        }
    }
    /// Set by the App layer to enable/disable the iCloud connection store when the toggle flips.
    var onSyncEnabledChanged: ((Bool) -> Void)?

    /// What sync last did, for the hint under the Settings checkbox. Ephemeral: it describes this
    /// session, so it is never persisted and never restored.
    private(set) var syncStatus: SyncStatus = .off

    /// Deliberately `notify()` and not `changed()`. `changed()` calls `persist()`, which snapshots
    /// every preference and writes the whole blob to UserDefaults — once per push is a lot of writing
    /// to record something that isn't saved at all. Repainting is all this needs, and
    /// `SettingsWindowController` re-runs the visible pane's `refresh()` on every notify.
    func updateSyncStatus(_ status: SyncStatus) {
        guard status != syncStatus else { return }
        syncStatus = status
        notify()
    }

    /// Terminal height drives layout only (no content rebuild), so it is not part of `notify`.
    /// It changes on every drag frame, so it is persisted on gesture end (see
    /// `TerminalContainerView`), not here.
    var terminalHeight: CGFloat = 240

    /// The terminal's width share in a horizontal split, in `[0, 1]`. The horizontal twin of
    /// `terminalHeight`: layout-only, changes every drag frame, so it is persisted on gesture end
    /// (see `TerminalContainerView`), not here. `SplitLayout` clamps it to a usable range.
    var terminalFraction: CGFloat = CGFloat(Domain.SplitLayout.defaultFraction)

    /// The Organizations region's height (points) in the repo panel — the cap the draggable
    /// orgs/issues splitter resizes (#91). Like `terminalHeight`: layout-only (not part of
    /// `notify`), changes every drag frame, so it is persisted on gesture end (see
    /// `RepoPanelView`), not here. `SplitLayout` clamps it to a usable range.
    var orgsListHeight: CGFloat = 268

    /// The open terminal tabs and which one is active, owned by the dock (`TerminalContainerView`):
    /// it snapshots them here on every tab change and restores them at launch. Persisted, but not
    /// part of `notify` — the dock manages its own views, so a write here must not rebuild the UI.
    var terminalTabs: [Domain.TerminalTabState] = []
    /// The per-tab pane split layout (#68): one `SplitNode` tree per open tab, in tab order, with the
    /// live surface ids mapped to `TerminalTabState`. The source of truth for restoring splits; the
    /// dock also keeps `terminalTabs` populated with one representative (focused) leaf per tab so an
    /// older build still reopens the tabs un-split. Not part of `notify` (the dock owns its views).
    var terminalTabTrees: [Domain.SplitNode<Domain.TerminalTabState>] = []
    /// The active tab keyed by its saved `TerminalTabState.id` (not a positional index), so restore
    /// survives an earlier tab being dropped. With panes this is the *focused pane's* leaf id, which
    /// also identifies its tab (the tree whose leaves contain it). `nil` until the dock first snapshots.
    var activeTerminalTabId: String?

    /// Persistence seam for UI preferences (loaded at launch, saved on change).
    private let preferences: PreferencesStore
    /// True while `applyPersisted` is restoring state, so the property observers don't re-save
    /// the values we just loaded or rebuild the UI field-by-field.
    private var isLoading = false

    init(preferences: PreferencesStore) {
        self.preferences = preferences
    }

    /// The signed-in viewer projected for the composer avatar; nil until the first fetch lands or
    /// after sign-out (the composer falls back to a neutral placeholder dot).
    var viewer: CurrentUser? { currentUser.map(CurrentUser.init(domain:)) }

    /// Presentation projections the rail/header read from.
    var connections: [Connection] { domainConnections.map(Connection.init(domain:)) }

    /// The rail's sections — Favorites (pinned), one per user folder (in order, empty folders
    /// included as drop targets), then Ungrouped — via the pure `ConnectionGrouping` rule, mapped to
    /// presentation models. Replaces the old type-based (SSH / local-folder) projections (#82).
    var connectionSections: [ConnSection] {
        ConnectionGrouping.sections(connections: domainConnections, folders: domainFolders).map { section in
            let kind: ConnSection.Kind
            switch section.kind {
            case .favorites: kind = .favorites
            case let .folder(folder): kind = .folder(id: folder.id.uuidString, name: folder.name)
            case .ungrouped: kind = .ungrouped
            }
            return ConnSection(kind: kind, connections: section.connections.map(Connection.init(domain:)))
        }
    }

    var selectedConn: Connection {
        connections.first { $0.id == selectedConnId } ?? connections.first ?? .placeholder
    }

    /// The console-tab title for a connection: "Folder/connection" when `terminalShowFolderInTab`
    /// is on and the connection sits in a folder, else the bare name (#99). The single point the
    /// tab strip and the window titlebar both use, so they can't drift. Delegates the rule to the
    /// pure `Domain.ConnectionTabTitle`.
    func tabTitle(for conn: Domain.Connection) -> String {
        let folder = domainFolders.first { $0.id == conn.folderId }
        return Domain.ConnectionTabTitle.compose(connectionName: conn.name,
                                                 folderName: folder?.name,
                                                 showFolder: terminalShowFolderInTab)
    }

    /// The titlebar's fallback label for the selected connection, used briefly before a live console
    /// title exists (#73). Composes the same "Folder/connection" as the tab so the chrome matches.
    var selectedConnTabTitle: String {
        guard let conn = domainConnections.first(where: { $0.id.uuidString == selectedConnId })
        else { return selectedConn.name }
        return tabTitle(for: conn)
    }

    /// The hydrated detail when it matches the selection, else the lead list item — so the pane
    /// shows the row's content instantly and fills in comments/checks when the detail fetch lands.
    var selectedItem: Item? {
        if let detail = selectedItemDetail, detail.id == selectedItemId { return detail }
        return (prs + issues).first { $0.id == selectedItemId }
    }

    /// The fetched lists narrowed to the user's selected states (the instant display filter). The
    /// fetch scope tracks the same selection, so this only differs transiently — while a re-fetch
    /// for a just-changed selection is still in flight against the previously-cached rows.
    var visiblePRs: [Item] { prs.filter { prStates.contains($0.state) } }
    var visibleIssues: [Item] { issues.filter { issueStates.contains($0.state) } }
    /// The active tab's visible items, in the user's chosen sort order. Sorting here is the single
    /// seam: the flat list iterates this directly and the grouped tree feeds it as the row order
    /// (`GitHubItemTree` keeps roots/siblings in list order), so one sort reorders both views.
    var listItems: [Item] { sortedList(for: listKey) }

    /// `listItems` narrowed by the panel's live search `query` (an empty query is the whole list), via
    /// the pure `GitHubItemSearch` rule. The query stays the panel's own state; only the work is kept here.
    func listItems(matching query: String) -> [Item] {
        let prepared = GitHubItemSearch.Query(query)
        let key = listKey
        let items = sortedList(for: key)
        guard !prepared.isEmpty else {
            // Nothing to search: don't keep an older list's prepared fields and matches alive.
            listHaystacksMemo = Memo()
            listSearchMemo = Memo()
            return items
        }
        let haystacks = listHaystacksMemo.value(for: key) {
            items.map { GitHubItemSearch.Haystack(title: $0.title, number: $0.number, labels: $0.labels) }
        }
        return listSearchMemo.value(for: ListSearchKey(list: key, query: query)) {
            zip(items, haystacks).filter { prepared.matches($0.1) }.map(\.0)
        }
    }

    /// Everything `listItems` is computed from (#159). One repo panel pass read the list three to five
    /// times, re-filtering and re-sorting every item each time, and a search keystroke re-prepared every
    /// item's fields; now each is computed once per change of this key. A new input to the list goes
    /// here — `sortedList` computes from the key's fields only. The arrays are the store's own, so the
    /// key compares in O(1) while they are unchanged.
    private struct ListKey: Equatable {
        let tab: Tab
        let items: [Item]
        let states: Set<GitHubItemState>
        let sortField: ItemSortField
        let sortAscending: Bool
    }
    private struct ListSearchKey: Equatable {
        let list: ListKey
        let query: String
    }
    private var listKey: ListKey {
        ListKey(tab: tab, items: tab == .prs ? prs : issues, states: tab == .prs ? prStates : issueStates,
                sortField: sortField, sortAscending: sortAscending)
    }
    private var listMemo = Memo<ListKey, [Item]>()
    private var listHaystacksMemo = Memo<ListKey, [GitHubItemSearch.Haystack]>()
    private var listSearchMemo = Memo<ListSearchKey, [Item]>()

    private func sortedList(for key: ListKey) -> [Item] {
        listMemo.value(for: key) {
            ItemSorting.sort(key.items.filter { key.states.contains($0.state) }, by: key.sortField,
                             ascending: key.sortAscending, date: \.createdAt, number: \.number, title: \.title)
        }
    }

    /// Whether the active tab's list bounded its closed/merged history, for the panel's footer note.
    var listTruncated: Bool { tab == .prs ? prsTruncated : issuesTruncated }

    /// `visibleOrgs`, computed once per change of its inputs: one repo panel rebuild reads it about
    /// four times (directly and through `scopeTitle`, `allOrgRepos`, `selectedOrgRepoKeys`), and each
    /// read re-filtered and re-sorted every org and repo (#122). Cleared by the `didSet` of `orgs`,
    /// `followedOrgs`, `repoOrdering`, `skipEmptyRepos`, `orgOrdering` and `orgOrderAscending`.
    private var visibleOrgsMemo: [Org]?

    /// The orgs shown in the panel, in the user's chosen order, each with its repos sorted by the
    /// chosen `repoOrdering`. Derived from the fetched `orgs` and the persisted `followedOrgs`
    /// choice via the pure `OrgFollowing` rule, so the panel and the manage sheet agree on what's
    /// visible — and so the repo sort applies wherever repos are read (the panel render and the
    /// auto-select in `GitHubDataController`), via this one accessor.
    var visibleOrgs: [Org] {
        if let memo = visibleOrgsMemo { return memo }
        let order = OrgFollowing.visible(available: orgs.map(\.id), followed: followedOrgs)
        let byId = Dictionary(orgs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mode = repoOrdering
        let skip = skipEmptyRepos
        let projected = order.compactMap { byId[$0] }.map { org -> Org in
            let ordered = RepoOrdering.order(org.repos, by: mode, name: \.name, open: \.open)
            let shown = RepoVisibility.visible(ordered, skipEmpty: skip, open: \.open)
            return Org(id: org.id, name: org.name, color: org.color, avatarURL: org.avatarURL,
                       repos: shown, login: org.login)
        }
        // Then order the orgs themselves. `.manual` keeps the `OrgFollowing` order above; the sorted
        // modes use the org's total open issues+PRs for activity (hidden empty repos contribute 0).
        let ordered = OrgOrdering.order(projected, by: orgOrdering, ascending: orgOrderAscending,
                                        name: \.name, activity: { $0.repos.reduce(0) { $0 + $1.open } })
        visibleOrgsMemo = ordered
        return ordered
    }

    /// `owner/name` of the selected repo for the titlebar breadcrumb and panel header.
    var selectedRepoTitle: String { selectedRepoKey ?? "" }

    /// The presentation `Repo` behind the current repo-scope selection (its `owner/name` matches
    /// `selectedRepoKey`), or nil in org scope / when nothing matches. Searches the raw `orgs`
    /// (which includes the synthetic personal group) so the lookup also covers repos a visibility
    /// filter would hide. The panel uses it to show the selected repo's star count by its name.
    var selectedRepo: Repo? {
        guard !isOrgScope, let key = selectedRepoKey else { return nil }
        return orgs.lazy.flatMap(\.repos).first { "\($0.owner)/\($0.name)" == key }
    }

    /// Whether the active selection is a whole org (its aggregated items shown as per-repo sections)
    /// rather than a single repo. Org and repo selection are mutually exclusive (see `RepoSelection`).
    var isOrgScope: Bool { !selectedOrgId.isEmpty }

    /// The breadcrumb/header title for the active scope: the org's name in org scope, otherwise the
    /// selected repo's `owner/name` (empty when nothing is selected).
    var scopeTitle: String {
        if isOrgScope {
            if selectedOrgId == Org.allOrgsID { return "All organizations" }
            return visibleOrgs.first { $0.id == selectedOrgId }?.name ?? selectedOrgId
        }
        return selectedRepoTitle
    }

    /// The active console tab's title (#73), mirrored here by the App layer so the titlebar breadcrumb
    /// can show it as its last segment. Plain state, not part of `notify`: the App layer relayouts the
    /// titlebar directly when it changes, avoiding a full UI rebuild on every shell-title update.
    var activeConsoleTitle = ""

    /// Every repo across all visible orgs, in panel order (org order, then repo order within each),
    /// deduplicated by `owner/name`. Both the fetch scope and the per-repo section order for the
    /// "All organizations" aggregate (`Org.allOrgsID`), which unions the whole visible tree — so it
    /// respects the manage/hide (`followedOrgs`) choice and includes the synthetic personal group.
    var allOrgRepos: [Repo] {
        var seen = Set<String>()
        var repos: [Repo] = []
        for org in visibleOrgs {
            for rp in org.repos where seen.insert("\(rp.owner)/\(rp.name)").inserted {
                repos.append(rp)
            }
        }
        return repos
    }

    /// `owner/name` of the selected org's repos in panel order — the section order for the aggregate
    /// org view. The `Org.allOrgsID` sentinel resolves to every visible org's repos (`allOrgRepos`);
    /// a real org resolves to its own repos. Empty when no org is selected.
    var selectedOrgRepoKeys: [String] {
        guard isOrgScope else { return [] }
        if selectedOrgId == Org.allOrgsID { return allOrgRepos.map { "\($0.owner)/\($0.name)" } }
        guard let org = visibleOrgs.first(where: { $0.id == selectedOrgId }) else { return [] }
        return org.repos.map { "\($0.owner)/\($0.name)" }
    }

    private var observers: [() -> Void] = []
    func observe(_ f: @escaping () -> Void) { observers.append(f) }
    /// Runs every observer. Each observed property calls this only when its value actually changed
    /// (`if oldValue != …`): a notify relayouts the whole window, so a write that leaves a value as
    /// it was — a refresh that fetched the same data — must not cost one (#123).
    private func notify() { observers.forEach { $0() } }

    /// A persisted field changed by the user: repaint and save. Suppressed during a restore.
    private func changed() {
        guard !isLoading else { return }
        notify()
        persist()
    }

    /// Snapshot the persisted fields and save them. Called from `changed()` and directly by the
    /// terminal dock at the end of a resize. A no-op while restoring.
    func persist() {
        guard !isLoading else { return }
        let snapshot = Preferences(
            themeKey: themeKey,
            terminalHeight: Double(terminalHeight),
            selectedConnId: selectedConnId,
            selectedItemId: selectedItemId,
            windowAlpha: Double(windowAlpha),
            followedOrgs: followedOrgs,
            selectedRepoKey: selectedRepoKey,
            selectedOrgId: selectedOrgId,
            orgsScrollOffset: orgsScrollOffset,
            orgsListHeight: Double(orgsListHeight),
            selectedTab: tab.rawValue,
            groupBy: groupBy.storageKey,
            repoOrdering: repoOrdering.rawValue,
            orgOrdering: orgOrdering.rawValue,
            orgOrderAscending: orgOrderAscending,
            sortField: sortField.rawValue,
            sortAscending: sortAscending,
            prStates: prStates.map(\.rawValue).sorted(),
            issueStates: issueStates.map(\.rawValue).sorted(),
            openTabs: terminalTabs.isEmpty ? nil : terminalTabs,
            activeTabId: activeTerminalTabId,
            openTabTrees: terminalTabTrees.isEmpty ? nil : terminalTabTrees,
            prChecksCollapsed: prChecksCollapsed,
            prFilesCollapsed: prFilesCollapsed,
            prCommentsCollapsed: prCommentsCollapsed,
            skipEmptyRepos: skipEmptyRepos,
            splitAxis: splitAxis.rawValue,
            terminalFraction: Double(terminalFraction),
            terminalLeading: terminalLeading,
            uiZoomPercent: uiZoom.percent,
            terminalBellBadge: terminalBellBadge,
            autoReconnect: autoReconnect,
            claudeActivity: claudeActivity,
            terminalBusySpinner: terminalBusySpinner,
            terminalFocusRing: terminalFocusRing,
            terminalDimUnfocused: terminalDimUnfocused,
            terminalShowFolderInTab: terminalShowFolderInTab,
            collapsedFolders: collapsedFolderIds.sorted(),
            syncConnectionsViaICloud: syncConnectionsICloud,
            terminalFontFamily: terminalConfig.fontFamily,
            terminalFontSize: terminalConfig.fontSize,
            terminalCursorStyle: terminalConfig.cursorStyle,
            terminalCursorBlink: terminalConfig.cursorBlink,
            terminalPaddingX: terminalConfig.paddingX,
            terminalPaddingY: terminalConfig.paddingY,
            terminalOptionAsAlt: terminalConfig.optionAsAlt,
            terminalDesktopNotifications: terminalConfig.desktopNotifications,
            terminalSystemBell: terminalConfig.systemBell,
            githubAutoRefreshEnabled: githubAutoRefreshEnabled,
            githubAutoRefreshIntervalMinutes: githubAutoRefreshIntervalMinutes,
            workspaceLayout: workspaceLayout.rawValue,
            missionMode: missionView.rawValue,
            missionLayout: missionLayout.rawValue,
            missionGroupByRepo: missionGroupByRepo,
            missionTracker: missionTracker.rawValue,
            missionHighlightActivity: missionHighlightActivity,
            missionHighlightAttention: missionHighlightAttention)
        Task { await preferences.save(snapshot) }
    }

    /// Restore saved preferences at launch, then repaint once. Connection-selection validity is
    /// reconciled by the caller against the loaded connection list.
    func applyPersisted(_ p: Preferences) {
        isLoading = true
        themeKey = p.themeKey
        terminalHeight = CGFloat(p.terminalHeight)
        selectedConnId = p.selectedConnId
        selectedItemId = p.selectedItemId
        windowAlpha = CGFloat(p.windowAlpha)
        followedOrgs = p.followedOrgs
        selectedRepoKey = p.selectedRepoKey
        selectedOrgId = p.selectedOrgId
        orgsScrollOffset = p.orgsScrollOffset
        orgsListHeight = CGFloat(p.orgsListHeight)
        tab = Tab(rawValue: p.selectedTab ?? "") ?? .prs
        groupBy = GroupBy(storageKey: p.groupBy)
        repoOrdering = RepoOrderingMode(rawValue: p.repoOrdering ?? "") ?? .default
        orgOrdering = OrgOrderingMode(rawValue: p.orgOrdering ?? "") ?? .default
        orgOrderAscending = p.orgOrderAscending
        sortField = ItemSortField(rawValue: p.sortField ?? "") ?? .default
        sortAscending = p.sortAscending
        prStates = Store.states(from: p.prStates, default: [.open])
        issueStates = Store.states(from: p.issueStates, default: [.open]).subtracting([.merged])
        terminalTabs = p.openTabs ?? []
        terminalTabTrees = p.openTabTrees ?? []
        activeTerminalTabId = p.activeTabId
        prChecksCollapsed = p.prChecksCollapsed
        prFilesCollapsed = p.prFilesCollapsed
        prCommentsCollapsed = p.prCommentsCollapsed
        skipEmptyRepos = p.skipEmptyRepos
        githubAutoRefreshEnabled = p.githubAutoRefreshEnabled
        githubAutoRefreshIntervalMinutes = p.githubAutoRefreshIntervalMinutes
        splitAxis = SplitAxis(rawValue: p.splitAxis ?? "") ?? .default
        terminalFraction = CGFloat(p.terminalFraction)
        terminalLeading = p.terminalLeading
        workspaceLayout = WorkspaceLayout(rawValue: p.workspaceLayout ?? "") ?? .default
        missionView = MissionView.stored(p.missionMode)
        missionLayout = MissionLayoutPreset.stored(p.missionLayout)
        missionGroupByRepo = p.missionGroupByRepo
        missionTracker = MissionTrackerStyle.stored(p.missionTracker)
        missionHighlightActivity = p.missionHighlightActivity
        missionHighlightAttention = p.missionHighlightAttention
        terminalBellBadge = p.terminalBellBadge
        autoReconnect = p.autoReconnect
        claudeActivity = p.claudeActivity
        terminalBusySpinner = p.terminalBusySpinner
        terminalFocusRing = p.terminalFocusRing
        terminalDimUnfocused = p.terminalDimUnfocused
        terminalShowFolderInTab = p.terminalShowFolderInTab
        collapsedFolderIds = Set(p.collapsedFolders ?? [])
        syncConnectionsICloud = p.syncConnectionsViaICloud
        // Like `uiZoom` below, the `didSet` mirrors this into the `Controls` global even while
        // restoring, so the terminal is built/relaid at the saved font/cursor/padding once the final
        // `refresh()` runs `syncTerminal`.
        terminalConfig = TerminalConfig(
            fontFamily: p.terminalFontFamily,
            fontSize: p.terminalFontSize,
            cursorStyle: p.terminalCursorStyle,
            cursorBlink: p.terminalCursorBlink,
            paddingX: p.terminalPaddingX,
            paddingY: p.terminalPaddingY,
            optionAsAlt: p.terminalOptionAsAlt,
            desktopNotifications: p.terminalDesktopNotifications,
            systemBell: p.terminalSystemBell)
        // Seats the saved zoom: the didSet mirrors it into the `Controls` global via `setUIScale`
        // even now (it's not gated on `isLoading`), so the final `refresh()` below lays the whole
        // tree out at the restored scale and `syncTerminal` pushes the matching terminal font size.
        uiZoom = UIZoom(percent: p.uiZoomPercent)
        isLoading = false
        onWindowAlpha?(windowAlpha)
        refresh()
    }

    /// Force a content refresh (e.g., after the terminal view is attached).
    func refresh() { notify() }

    /// Decode a persisted status selection (raw `GitHubItemState` values), dropping anything
    /// unrecognized and falling back to `default` when nothing valid remains — a stored selection
    /// must never leave a tab filtered to an empty set (a blank list).
    private static func states(from raw: [String]?, default fallback: Set<GitHubItemState>)
        -> Set<GitHubItemState> {
        guard let raw else { return fallback }
        let parsed = Set(raw.compactMap(GitHubItemState.init(rawValue:)))
        return parsed.isEmpty ? fallback : parsed
    }
}
