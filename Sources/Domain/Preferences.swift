import Foundation

/// UI preferences that survive a relaunch: the chosen theme, the docked-terminal height, the
/// last selection (connection + item), and the window opacity. Pure value type — the I/O of
/// reading and writing it lives behind the `PreferencesStore` port and its UserDefaults
/// adapter. Heights and alpha are `Double` (not `CGFloat`) so Domain stays free of
/// CoreGraphics; the App layer converts at the boundary.
public struct Preferences: Sendable, Equatable, Codable {
    public var themeKey: String
    public var terminalHeight: Double
    public var selectedConnId: String
    public var selectedItemId: String
    /// Window opacity, clamped to `[minAlpha, 1.0]` so a stored value can never make the
    /// window invisible and unrecoverable.
    public var windowAlpha: Double
    /// The orgs the user follows in the panel, as an ordered list of org ids. `nil` means the
    /// list was never customized — show every org GitHub returns. An empty array means the user
    /// explicitly hid them all. See `OrgFollowing` for how this drives the visible set.
    public var followedOrgs: [String]?
    /// The last selected repo, as `owner/name`. `nil` means none was remembered — auto-select the
    /// first available repo on launch. On restore, a key the viewer can no longer reach (access
    /// lost or repo gone) falls back to that same auto-selection. See `RepoSelection`.
    public var selectedRepoKey: String?
    /// The last selected org (`Org.id`) when the aggregate org view was the active scope, restored
    /// on relaunch. `""` means a single repo (or nothing) was selected instead — org and repo
    /// selection are mutually exclusive. A saved org no longer visible falls back to the repo
    /// selection. See `RepoSelection`.
    public var selectedOrgId: String
    /// The orgs panel's vertical scroll offset, restored on relaunch so the user lands where they
    /// left off. `0` is the top.
    public var orgsScrollOffset: Double
    /// The user-set height (points) of the Organizations region in the repo panel — the cap the
    /// draggable orgs/issues splitter resizes (#91). The vertical twin of `terminalHeight`:
    /// layout-only, persisted on drag end, clamped to a usable range by `SplitLayout` at the
    /// boundary. The region still shrinks to fit when there are few orgs, so this is the *cap*, not
    /// a fixed height. Defaults to `268`, the previous fixed cap, so an upgrade looks unchanged.
    public var orgsListHeight: Double
    /// The active item tab (PRs vs Issues) and the list grouping ("View"), stored as opaque keys
    /// the App layer maps to its own enums. `nil` means never customized — use the default. The
    /// open item's kind can still override the restored tab so the item stays visible.
    public var selectedTab: String?
    public var groupBy: String?
    /// How repos within an org are ordered in the panel, as an opaque `RepoOrderingMode` key the
    /// App layer maps to its enum. `nil` means never customized — order by name. See `RepoOrdering`.
    public var repoOrdering: String?
    /// How the organization list itself is ordered, as an opaque `OrgOrderingMode` key the App layer
    /// maps to its enum (`nil` means never customized — the manual drag order), and the direction
    /// (`true` ascending = A→Z / least-active-first). The direction applies only to the name/activity
    /// modes; manual ignores it. See `OrgOrdering`.
    public var orgOrdering: String?
    public var orgOrderAscending: Bool
    /// How the issue/PR list is sorted: the field as an opaque `ItemSortField` key the App layer maps
    /// to its enum (`nil` means never customized — sort by date), and the direction (`false` means
    /// descending, the newest-first default for date). See `ItemSorting`.
    public var sortField: String?
    public var sortAscending: Bool
    /// The lifecycle states the PR and issue lists are filtered to, as `GitHubItemState` raw values
    /// (`"open"`/`"closed"`/`"merged"`). `nil` means never customized — default to open-only, the
    /// cheap fast path. See `GitHubItemStates` for how these drive both the fetch and the display.
    public var prStates: [String]?
    public var issueStates: [String]?
    /// The open terminal tabs and which one was active, reopened on relaunch. `nil` means never
    /// saved — seed a single local shell (today's behaviour). The active tab is keyed by its saved
    /// `TerminalTabState.id` (not a positional index) so restore picks the right tab even when an
    /// earlier tab is dropped (a deleted connection). See `TerminalTabState`.
    public var openTabs: [TerminalTabState]?
    public var activeTabId: String?
    /// The per-tab pane split layout, one `SplitNode` tree per open tab in tab order (#68). A leaf is
    /// one pane (a `TerminalTabState`); a `.split` carries the divider axis + fraction. `nil` means a
    /// build that never split (or pre-#68) — fall back to `openTabs`, treating each tab as a single
    /// leaf. The active *pane* (and so the active tab) is still keyed by `activeTabId` against the
    /// leaves' `TerminalTabState.id`. `openTabs` stays written alongside this (one representative leaf
    /// per tab) so an older build still reopens the tabs, just un-split.
    public var openTabTrees: [SplitNode<TerminalTabState>]?
    /// Whether the PR detail pane's `ACTIONS` (CI checks) section is collapsed. Global — one
    /// app-wide preference shared across every PR, not per-PR. `false` (expanded) by default.
    public var prChecksCollapsed: Bool
    /// Whether the PR detail pane's `FILES CHANGED` section is collapsed. Global, like
    /// `prChecksCollapsed`. `false` (expanded) by default.
    public var prFilesCollapsed: Bool
    /// Whether the detail pane's `COMMENTS` thread is collapsed. Global, like `prChecksCollapsed`;
    /// the composer stays visible when collapsed. `false` (expanded) by default.
    public var prCommentsCollapsed: Bool
    /// Whether the org panel hides repos with zero open issues+PRs. `false` (show every repo) by
    /// default — the user opts in to declutter. "Empty" is open-only; see `RepoVisibility`.
    public var skipEmptyRepos: Bool
    /// How the center column splits the detail from the terminal, as an opaque `SplitAxis` key the
    /// App layer maps to its enum. `nil` means never customized — use the vertical (stacked) split.
    public var splitAxis: String?
    /// The terminal's width share in a horizontal split, in `[0, 1]`. Only the horizontal split
    /// uses it (the vertical split keeps `terminalHeight`); clamped to a usable range by
    /// `SplitLayout` at the boundary. Defaults to `SplitLayout.defaultFraction`.
    public var terminalFraction: Double
    /// Which side the terminal occupies relative to the detail pane. `false` (default) keeps it
    /// trailing — bottom in a vertical split, right in a horizontal one; `true` moves it leading
    /// (top/left). Applies to both axes.
    public var terminalLeading: Bool
    /// The app-wide zoom level as a whole percent on a 5% grid in `[50, 200]` (see `UIZoom`). The
    /// App layer scales both the UI fonts/geometry and the terminal font by `percent / 100`. `100`
    /// (1:1) by default, so an upgrade — and a saved blob from a build without this field — looks
    /// unchanged.
    public var uiZoomPercent: Int
    /// Whether a background console tab raises an activity badge (amber dot + underline) when it
    /// rings the bell or posts a desktop notification. `true` (opt-out) by default — the active tab
    /// never flags; see `TerminalBellPolicy` (#74).
    public var terminalBellBadge: Bool
    /// Whether a connection (SSH) pane whose link drops stays in place and reconnects on its own
    /// instead of ending on "Process exited" (#109). `true` (opt-out) by default — see
    /// `ConnectionExitPolicy`.
    public var autoReconnect: Bool
    /// Whether Mission Control tiles show what each Claude Code session is doing — its latest tool call
    /// in the header, recent calls and context size on hover (#137). Turning it on also gives every SSH
    /// pane its own control socket so a read-only poll can ride the pane's connection. `false` (opt-in)
    /// by default: it changes the ssh command line and runs a command on the host every few seconds.
    public var claudeActivity: Bool
    /// Whether a console tab swaps its static status dot for an animated spinner while the surface
    /// reports it's busy — an in-flight OSC 9;4 progress report, stopped by completion or a finished
    /// shell command (see `TerminalBusyPolicy`). `false` (opt-in) by default: coverage is limited to
    /// tools that emit the explicit signal, so the user turns it on deliberately (#93).
    public var terminalBusySpinner: Bool
    /// Whether the focused pane of a split terminal tab is outlined with a green border (#68). `true`
    /// (opt-out) by default — the ring only shows once a tab is split into panes, so a single-pane tab
    /// is unaffected; the user can turn it off to keep split panes borderless.
    public var terminalFocusRing: Bool
    /// Whether the *unfocused* panes of a split terminal tab are dimmed to emphasize the focused one,
    /// the way Ghostty does by default (`unfocused-split-opacity`). `true` (opt-out) by default; only
    /// applies once a tab is split, so a single-pane tab is always at full opacity.
    public var terminalDimUnfocused: Bool
    /// Whether a connection's console tab is titled "Folder/connection" instead of just the
    /// connection name (#99). `true` (opt-out) by default. Only affects connections that sit in a
    /// folder (`Connection.folderId`); an ungrouped connection always shows the bare name. See
    /// `ConnectionTabTitle`.
    public var terminalShowFolderInTab: Bool
    /// The ids (`Folder.id` uuid strings) of connection-rail folders the user has collapsed, stored
    /// as a sorted array (a `Set` in memory). `nil` means never customized — every folder expanded.
    /// A stored id whose folder no longer exists is simply ignored on render. See #82.
    public var collapsedFolders: [String]?
    /// Whether connections + folders sync across the user's devices via iCloud (#83). `false`
    /// (opt-in) by default — nothing leaves the device until the user enables the Settings toggle.
    /// Honored only when the user is signed into iCloud; otherwise the app runs local-only.
    public var syncConnectionsViaICloud: Bool
    /// Ghostty-style terminal options exposed in the Settings TERMINAL pane (#67), each rendered into
    /// the libghostty config by `TerminalPalette.ghosttyConfig`. Defaults reproduce the previously
    /// hardcoded look so an upgrade — and a blob from a build without these keys — is invisible; the
    /// user opts into any change. `terminalFontSize` is the base (100%-zoom) size; the App layer
    /// still multiplies it by the UI zoom before handing it to ghostty. Cursor style is an opaque
    /// ghostty keyword (`block`/`bar`/`underline`); padding is in points. `terminalSystemBell` maps
    /// to ghostty's `bell-features = system` (the macOS beep), distinct from the in-app activity
    /// badge (`terminalBellBadge`, #74).
    public var terminalFontFamily: String
    public var terminalFontSize: Double
    public var terminalCursorStyle: String
    public var terminalCursorBlink: Bool
    public var terminalPaddingX: Int
    public var terminalPaddingY: Int
    public var terminalOptionAsAlt: Bool
    public var terminalDesktopNotifications: Bool
    public var terminalSystemBell: Bool
    /// Whether the app periodically refreshes GitHub data (orgs + the open scope's issues/PRs) on its
    /// own, one scoped fetch per tick so it never spams the API (#97). `false` (opt-in) by default —
    /// nothing refreshes in the background until the user turns it on.
    public var githubAutoRefreshEnabled: Bool
    /// How often, in minutes, each background-refresh unit goes stale and is eligible to refetch,
    /// clamped to `[minRefreshMinutes, maxRefreshMinutes]`. Defaults to `15`. See `RefreshPlanner`.
    public var githubAutoRefreshIntervalMinutes: Int
    /// The main window's top-level arrangement, as an opaque `WorkspaceLayout` key. `nil` means never
    /// customized — the classic layout. See `WorkspaceLayout`.
    public var workspaceLayout: String?
    /// Mission Control's view (`MissionView` key: grid/focus), grid shape (`MissionLayoutPreset` key),
    /// whether tiles are grouped by linked repo, and how the tracker shows (`MissionTrackerStyle` key).
    /// `nil` means never customized — grid, auto layout, list tracker. Unknown keys decode to defaults.
    public var missionMode: String?
    public var missionLayout: String?
    public var missionGroupByRepo: Bool
    public var missionTracker: String?
    /// "Highlight activity" (#103): outline working/done tiles and dim quiet ones. Opt-in (`false`).
    public var missionHighlightActivity: Bool
    /// Highlight "needs you" (#112): a waiting session's tile gets an amber outline of its own. Opt-in.
    public var missionHighlightAttention: Bool

    /// The lowest opacity we let the window reach — below this the chrome is unusable.
    public static let minAlpha: Double = 0.3

    /// The usable bounds for `githubAutoRefreshIntervalMinutes` (#97): frequent enough to be useful,
    /// rare enough to stay well under the API budget.
    public static let minRefreshMinutes = 5
    public static let maxRefreshMinutes = 120

    /// Exponent of the opacity easing curve. >1 flattens the top of the range so a small drag
    /// from fully-opaque barely changes the window. See `windowAlpha(forSliderPosition:)`.
    public static let alphaCurve: Double = 2.2

    /// Maps a slider position in `[0, 1]` (0 = most transparent, 1 = opaque) to a window alpha
    /// in `[minAlpha, 1]`. The curve eases the top of the range — near position 1 the slope is
    /// ~0, so a small move down from opaque is nearly invisible (issue #39) — while the far end
    /// still reaches `minAlpha`. A pure rule, so it stays in Domain and is shared by the slider's
    /// setup, its change handler, and the readout.
    public static func windowAlpha(forSliderPosition position: Double) -> Double {
        let pos = min(1.0, max(0.0, position))
        return clampAlpha(1.0 - (1.0 - minAlpha) * pow(1.0 - pos, alphaCurve))
    }

    /// Inverse of `windowAlpha(forSliderPosition:)` — the slider position that yields a stored
    /// alpha, used to place the knob when the sheet opens and to render the readout.
    public static func sliderPosition(forWindowAlpha alpha: Double) -> Double {
        let clamped = clampAlpha(alpha)
        let ratio = (1.0 - clamped) / (1.0 - minAlpha) // in [0, 1]
        return 1.0 - pow(ratio, 1.0 / alphaCurve)
    }

    public init(
        themeKey: String = "operator",
        terminalHeight: Double = 240,
        selectedConnId: String = "api-gateway",
        selectedItemId: String = "482",
        windowAlpha: Double = 1.0,
        followedOrgs: [String]? = nil,
        selectedRepoKey: String? = nil,
        selectedOrgId: String = "",
        orgsScrollOffset: Double = 0,
        orgsListHeight: Double = 268,
        selectedTab: String? = nil,
        groupBy: String? = nil,
        repoOrdering: String? = nil,
        orgOrdering: String? = nil,
        orgOrderAscending: Bool = true,
        sortField: String? = nil,
        sortAscending: Bool = false,
        prStates: [String]? = nil,
        issueStates: [String]? = nil,
        openTabs: [TerminalTabState]? = nil,
        activeTabId: String? = nil,
        openTabTrees: [SplitNode<TerminalTabState>]? = nil,
        prChecksCollapsed: Bool = false,
        prFilesCollapsed: Bool = false,
        prCommentsCollapsed: Bool = false,
        skipEmptyRepos: Bool = false,
        splitAxis: String? = nil,
        terminalFraction: Double = SplitLayout.defaultFraction,
        terminalLeading: Bool = false,
        uiZoomPercent: Int = 100,
        terminalBellBadge: Bool = true,
        autoReconnect: Bool = true,
        claudeActivity: Bool = false,
        terminalBusySpinner: Bool = false,
        terminalFocusRing: Bool = true,
        terminalDimUnfocused: Bool = true,
        terminalShowFolderInTab: Bool = true,
        collapsedFolders: [String]? = nil,
        syncConnectionsViaICloud: Bool = false,
        terminalFontFamily: String = "JetBrains Mono",
        terminalFontSize: Double = 13,
        terminalCursorStyle: String = "block",
        terminalCursorBlink: Bool = true,
        terminalPaddingX: Int = 2,
        terminalPaddingY: Int = 2,
        terminalOptionAsAlt: Bool = false,
        terminalDesktopNotifications: Bool = true,
        terminalSystemBell: Bool = false,
        githubAutoRefreshEnabled: Bool = false,
        githubAutoRefreshIntervalMinutes: Int = 15,
        workspaceLayout: String? = nil,
        missionMode: String? = nil,
        missionLayout: String? = nil,
        missionGroupByRepo: Bool = false,
        missionTracker: String? = nil,
        missionHighlightActivity: Bool = false,
        missionHighlightAttention: Bool = false
    ) {
        self.themeKey = themeKey
        self.terminalHeight = terminalHeight
        self.selectedConnId = selectedConnId
        self.selectedItemId = selectedItemId
        self.windowAlpha = Preferences.clampAlpha(windowAlpha)
        self.followedOrgs = followedOrgs
        self.selectedRepoKey = selectedRepoKey
        self.selectedOrgId = selectedOrgId
        self.orgsScrollOffset = orgsScrollOffset
        self.orgsListHeight = orgsListHeight
        self.selectedTab = selectedTab
        self.groupBy = groupBy
        self.repoOrdering = repoOrdering
        self.orgOrdering = orgOrdering
        self.orgOrderAscending = orgOrderAscending
        self.sortField = sortField
        self.sortAscending = sortAscending
        self.prStates = prStates
        self.issueStates = issueStates
        self.openTabs = openTabs
        self.activeTabId = activeTabId
        self.openTabTrees = openTabTrees
        self.prChecksCollapsed = prChecksCollapsed
        self.prFilesCollapsed = prFilesCollapsed
        self.prCommentsCollapsed = prCommentsCollapsed
        self.skipEmptyRepos = skipEmptyRepos
        self.splitAxis = splitAxis
        self.terminalFraction = terminalFraction
        self.terminalLeading = terminalLeading
        self.uiZoomPercent = uiZoomPercent
        self.terminalBellBadge = terminalBellBadge
        self.autoReconnect = autoReconnect
        self.claudeActivity = claudeActivity
        self.terminalBusySpinner = terminalBusySpinner
        self.terminalFocusRing = terminalFocusRing
        self.terminalDimUnfocused = terminalDimUnfocused
        self.terminalShowFolderInTab = terminalShowFolderInTab
        self.collapsedFolders = collapsedFolders
        self.syncConnectionsViaICloud = syncConnectionsViaICloud
        self.terminalFontFamily = terminalFontFamily
        self.terminalFontSize = terminalFontSize
        self.terminalCursorStyle = terminalCursorStyle
        self.terminalCursorBlink = terminalCursorBlink
        self.terminalPaddingX = terminalPaddingX
        self.terminalPaddingY = terminalPaddingY
        self.terminalOptionAsAlt = terminalOptionAsAlt
        self.terminalDesktopNotifications = terminalDesktopNotifications
        self.terminalSystemBell = terminalSystemBell
        self.githubAutoRefreshEnabled = githubAutoRefreshEnabled
        self.githubAutoRefreshIntervalMinutes = min(Preferences.maxRefreshMinutes,
                                                    max(Preferences.minRefreshMinutes,
                                                        githubAutoRefreshIntervalMinutes))
        self.workspaceLayout = workspaceLayout
        self.missionMode = missionMode
        self.missionLayout = missionLayout
        self.missionGroupByRepo = missionGroupByRepo
        self.missionTracker = missionTracker
        self.missionHighlightActivity = missionHighlightActivity
        self.missionHighlightAttention = missionHighlightAttention
    }

    /// The starting state used on first launch and as the fallback for any missing/corrupt field.
    public static let `default` = Preferences()

    /// Tolerant decoding: a key absent from the stored payload (an older or newer build) decodes
    /// to its default instead of throwing, and the alpha invariant is re-applied.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Preferences.default
        self.init(
            themeKey: try container.decodeIfPresent(String.self, forKey: .themeKey) ?? fallback.themeKey,
            terminalHeight: try container.decodeIfPresent(Double.self, forKey: .terminalHeight) ?? fallback.terminalHeight,
            selectedConnId: try container.decodeIfPresent(String.self, forKey: .selectedConnId) ?? fallback.selectedConnId,
            selectedItemId: try container.decodeIfPresent(String.self, forKey: .selectedItemId) ?? fallback.selectedItemId,
            windowAlpha: try container.decodeIfPresent(Double.self, forKey: .windowAlpha) ?? fallback.windowAlpha,
            followedOrgs: try container.decodeIfPresent([String].self, forKey: .followedOrgs) ?? fallback.followedOrgs,
            selectedRepoKey: try container.decodeIfPresent(String.self, forKey: .selectedRepoKey) ?? fallback.selectedRepoKey,
            selectedOrgId: try container.decodeIfPresent(String.self, forKey: .selectedOrgId) ?? fallback.selectedOrgId,
            orgsScrollOffset: try container.decodeIfPresent(Double.self, forKey: .orgsScrollOffset) ?? fallback.orgsScrollOffset,
            orgsListHeight: try container.decodeIfPresent(Double.self, forKey: .orgsListHeight) ?? fallback.orgsListHeight,
            selectedTab: try container.decodeIfPresent(String.self, forKey: .selectedTab) ?? fallback.selectedTab,
            groupBy: try container.decodeIfPresent(String.self, forKey: .groupBy) ?? fallback.groupBy,
            repoOrdering: try container.decodeIfPresent(String.self, forKey: .repoOrdering) ?? fallback.repoOrdering,
            orgOrdering: try container.decodeIfPresent(String.self, forKey: .orgOrdering) ?? fallback.orgOrdering,
            orgOrderAscending: try container.decodeIfPresent(Bool.self, forKey: .orgOrderAscending) ?? fallback.orgOrderAscending,
            sortField: try container.decodeIfPresent(String.self, forKey: .sortField) ?? fallback.sortField,
            sortAscending: try container.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? fallback.sortAscending,
            prStates: try container.decodeIfPresent([String].self, forKey: .prStates) ?? fallback.prStates,
            issueStates: try container.decodeIfPresent([String].self, forKey: .issueStates) ?? fallback.issueStates,
            openTabs: try container.decodeIfPresent([TerminalTabState].self, forKey: .openTabs) ?? fallback.openTabs,
            activeTabId: try container.decodeIfPresent(String.self, forKey: .activeTabId) ?? fallback.activeTabId,
            openTabTrees: try container.decodeIfPresent([SplitNode<TerminalTabState>].self, forKey: .openTabTrees) ?? fallback.openTabTrees,
            prChecksCollapsed: try container.decodeIfPresent(Bool.self, forKey: .prChecksCollapsed) ?? fallback.prChecksCollapsed,
            prFilesCollapsed: try container.decodeIfPresent(Bool.self, forKey: .prFilesCollapsed) ?? fallback.prFilesCollapsed,
            prCommentsCollapsed: try container.decodeIfPresent(Bool.self, forKey: .prCommentsCollapsed) ?? fallback.prCommentsCollapsed,
            skipEmptyRepos: try container.decodeIfPresent(Bool.self, forKey: .skipEmptyRepos) ?? fallback.skipEmptyRepos,
            splitAxis: try container.decodeIfPresent(String.self, forKey: .splitAxis) ?? fallback.splitAxis,
            terminalFraction: try container.decodeIfPresent(Double.self, forKey: .terminalFraction) ?? fallback.terminalFraction,
            terminalLeading: try container.decodeIfPresent(Bool.self, forKey: .terminalLeading) ?? fallback.terminalLeading,
            uiZoomPercent: try container.decodeIfPresent(Int.self, forKey: .uiZoomPercent) ?? fallback.uiZoomPercent,
            terminalBellBadge: try container.decodeIfPresent(Bool.self, forKey: .terminalBellBadge) ?? fallback.terminalBellBadge,
            autoReconnect: try container.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? fallback.autoReconnect,
            claudeActivity: try container.decodeIfPresent(Bool.self, forKey: .claudeActivity) ?? fallback.claudeActivity,
            terminalBusySpinner: try container.decodeIfPresent(Bool.self, forKey: .terminalBusySpinner) ?? fallback.terminalBusySpinner,
            terminalFocusRing: try container.decodeIfPresent(Bool.self, forKey: .terminalFocusRing) ?? fallback.terminalFocusRing,
            terminalDimUnfocused: try container.decodeIfPresent(Bool.self, forKey: .terminalDimUnfocused) ?? fallback.terminalDimUnfocused,
            terminalShowFolderInTab: try container.decodeIfPresent(Bool.self, forKey: .terminalShowFolderInTab) ?? fallback.terminalShowFolderInTab,
            collapsedFolders: try container.decodeIfPresent([String].self, forKey: .collapsedFolders) ?? fallback.collapsedFolders,
            syncConnectionsViaICloud: try container.decodeIfPresent(Bool.self, forKey: .syncConnectionsViaICloud) ?? fallback.syncConnectionsViaICloud,
            terminalFontFamily: try container.decodeIfPresent(String.self, forKey: .terminalFontFamily) ?? fallback.terminalFontFamily,
            terminalFontSize: try container.decodeIfPresent(Double.self, forKey: .terminalFontSize) ?? fallback.terminalFontSize,
            terminalCursorStyle: try container.decodeIfPresent(String.self, forKey: .terminalCursorStyle) ?? fallback.terminalCursorStyle,
            terminalCursorBlink: try container.decodeIfPresent(Bool.self, forKey: .terminalCursorBlink) ?? fallback.terminalCursorBlink,
            terminalPaddingX: try container.decodeIfPresent(Int.self, forKey: .terminalPaddingX) ?? fallback.terminalPaddingX,
            terminalPaddingY: try container.decodeIfPresent(Int.self, forKey: .terminalPaddingY) ?? fallback.terminalPaddingY,
            terminalOptionAsAlt: try container.decodeIfPresent(Bool.self, forKey: .terminalOptionAsAlt) ?? fallback.terminalOptionAsAlt,
            terminalDesktopNotifications: try container.decodeIfPresent(Bool.self, forKey: .terminalDesktopNotifications) ?? fallback.terminalDesktopNotifications,
            terminalSystemBell: try container.decodeIfPresent(Bool.self, forKey: .terminalSystemBell) ?? fallback.terminalSystemBell,
            githubAutoRefreshEnabled: try container.decodeIfPresent(Bool.self, forKey: .githubAutoRefreshEnabled) ?? fallback.githubAutoRefreshEnabled,
            githubAutoRefreshIntervalMinutes: try container.decodeIfPresent(Int.self, forKey: .githubAutoRefreshIntervalMinutes) ?? fallback.githubAutoRefreshIntervalMinutes,
            workspaceLayout: try container.decodeIfPresent(String.self, forKey: .workspaceLayout) ?? fallback.workspaceLayout,
            missionMode: try container.decodeIfPresent(String.self, forKey: .missionMode) ?? fallback.missionMode,
            missionLayout: try container.decodeIfPresent(String.self, forKey: .missionLayout) ?? fallback.missionLayout,
            missionGroupByRepo: try container.decodeIfPresent(Bool.self, forKey: .missionGroupByRepo) ?? fallback.missionGroupByRepo,
            missionTracker: try container.decodeIfPresent(String.self, forKey: .missionTracker) ?? fallback.missionTracker,
            missionHighlightActivity: try container.decodeIfPresent(Bool.self, forKey: .missionHighlightActivity) ?? fallback.missionHighlightActivity,
            missionHighlightAttention: try container.decodeIfPresent(Bool.self, forKey: .missionHighlightAttention) ?? fallback.missionHighlightAttention
        )
    }

    private static func clampAlpha(_ value: Double) -> Double {
        min(1.0, max(minAlpha, value))
    }
}
