import Foundation
import Domain

// What the Owners sidebar draws, as plain values. `MissionOwnersModel` maps the Domain board onto
// these; the views only render them. Equatable, so the sidebar rebuilds only what changed. What a
// session's tile says right now (its title, whether it works) changes on every terminal title tick, so
// it stays out of these and goes in `OwnersLiveSession`, applied in place.

/// The whole sidebar: header count, filter chips, the list (or a message in its place), the footer.
struct OwnersSidebarModel: Equatable {
    enum Body: Equatable {
        /// Signed out, loading, failed with nothing to show, nothing open, nothing matches the chip.
        case message(String)
        case rows([OwnersListRow])
    }

    let ownerCount: Int
    let chips: [OwnersChipSpec]
    let body: Body
    let footer: [OwnersFooterLine]
    /// The cards in display order, for ↑ / ↓.
    let cardKeys: [String]
    let selectedKey: String?

    static let empty = OwnersSidebarModel(ownerCount: 0, chips: [], body: .message(""), footer: [], cardKeys: [],
                                          selectedKey: nil)
}

struct OwnersChipSpec: Equatable {
    let filter: OwnersFilter
    let count: Int
    let active: Bool
}

struct OwnersFooterLine: Equatable {
    let text: String
    let isError: Bool
}

/// One line of the list, top to bottom. Cards, ghosts and the selected card's detail carry their fold
/// depth (0 = top level of the repo group).
enum OwnersListRow: Equatable {
    case owner(OwnerRowSpec)
    case group(OwnersGroupSpec)
    case card(OwnersCardSpec)
    case ghost(OwnersGhostSpec)
    case detail(OwnersDetailSpec)
}

/// An owner's row: chevron, initials swatch, name, counts line, whose move it is.
struct OwnerRowSpec: Equatable {
    /// The owner login, lowercased: what folding is keyed by.
    let owner: String
    let name: String
    let isPersonal: Bool
    let initials: String
    /// Index into the swatch palette, stable per login.
    let tone: Int
    let counts: [OwnersCountPart]
    let ball: OwnersBall
    let expanded: Bool
    /// Every owner but the first sits under a divider.
    let isFirst: Bool
}

/// A repo group's label: `owner/` + repo and its open count.
struct OwnersGroupSpec: Equatable {
    let owner: String
    let repo: String
    let openCount: Int
}

/// How a pill is colored; one case per demo class (`.p-ready`, `.p-you`, …).
enum OwnersPillStyle: Equatable {
    case ready, yourMove, blocked, waiting, stale, epic, draft, frees, theirMove, closed
}

struct OwnersPillSpec: Equatable {
    let text: String
    let style: OwnersPillStyle
}

/// An item card: badge, key, pills; title and its linked-session mark.
struct OwnersCardSpec: Equatable {
    let key: String
    let depth: Int
    let badge: OwnersItemBadge
    let shortKey: String
    let pills: [OwnersPillSpec]
    let title: String
    /// Blocked items read quieter.
    let isBlocked: Bool
    /// Linked Mission Control sessions ("◆ N"); amber when one needs you.
    let sessions: Int
    let sessionNeedsYou: Bool
    let selected: Bool
    /// Related to the selected item: a dashed card.
    let related: Bool
}

/// "#480 sits under atlas-web#12": the item folds under a host in another repo's group.
struct OwnersGhostSpec: Equatable {
    let key: String
    let text: String
}

/// A session row in the detail: which session, and why it is listed ("works on it", "#480 · blocks
/// this"). Its title and status mark come from `OwnersLiveSession`.
struct OwnersSessionRowSpec: Equatable {
    let id: UUID
    let label: String
}

/// A session as its tile shows it right now; updated in place, never a reason to rebuild.
struct OwnersLiveSession: Equatable {
    let title: String
    let activity: MissionTileActivity
}

/// A related item in the detail (blocker, blocked item, sub-issue, epic, linked item).
struct OwnersRelationRowSpec: Equatable {
    let key: String
    let badge: OwnersItemBadge
    let shortKey: String
    let title: String
    let pill: OwnersPillSpec?
    /// On the board, a click selects it; otherwise it opens on GitHub.
    let onBoard: Bool
}

struct OwnersSubIssuesSpec: Equatable {
    let done: Int
    let total: Int
    let openOnBoard: Int
    let moreOnGitHub: Int
    let rows: [OwnersRelationRowSpec]
}

/// One choice in the "Add blocker" popup: the item's key and how it reads ("#480  Worker OOMs …").
struct OwnersBlockerOption: Equatable {
    let key: String
    let text: String
}

/// The "Add blocker" control (the demo's `.add-blocker`): the candidates in board order, and the one
/// chosen in the popup.
struct OwnersBlockerFormSpec: Equatable {
    let options: [OwnersBlockerOption]
    let chosen: String?
}

/// The panel's message line after a blocker edit ("#468 is now blocked by #480.", a loop, GitHub's no).
struct OwnersFormNote: Equatable {
    let text: String
    let isError: Bool
}

/// The selected card's detail (the demo's `.expand`).
struct OwnersDetailSpec: Equatable {
    let key: String
    let depth: Int
    let explanation: String
    /// How many leading UTF-16 units of `explanation` are drawn strong ("Yours:", "Held by #480.").
    let strongPrefix: Int
    let ownSessions: Int
    let sessions: [OwnersSessionRowSpec]
    /// "pin focused session" / "unpin focused session"; nil when no session has focus.
    let pinTitle: String?
    /// Nil for an epic (it is tracked through its sub-issues, not blockers).
    let blockedBy: [OwnersRelationRowSpec]?
    let blocks: [OwnersRelationRowSpec]?
    /// GitHub's open counts for the two sections, and how many of each weren't loaded ("N more on GitHub").
    let blockerCount: Int
    let unlistedBlockers: Int
    let blocksCount: Int
    let unlistedBlocked: Int
    let subIssues: OwnersSubIssuesSpec?
    let partOf: OwnersRelationRowSpec?
    let linked: [OwnersRelationRowSpec]
    /// Blocker edits are offered (a write path exists): a × on each blocker, and the add control.
    let canEditBlockers: Bool
    /// An edit on this item is on its way to GitHub; its controls wait for it.
    let editing: Bool
    /// Nil when nothing can be added (a pull request or an epic, or no candidates) or edits aren't offered.
    let blockerForm: OwnersBlockerFormSpec?
    let note: OwnersFormNote?
}
