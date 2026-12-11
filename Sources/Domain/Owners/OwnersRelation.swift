import Foundation

/// How another item relates to the selected one, from the selected item's point of view.
public enum OwnersRelation: String, Sendable, Equatable {
    /// The other item is blocked by the selected one.
    case blockedByThis
    /// The other item blocks the selected one.
    case blocksThis
    /// The other item is a sub-issue of the selected epic.
    case subIssue
    /// The other item is the selected item's parent epic.
    case itsEpic
    /// A pull request closes the other, in either direction.
    case linked

    public var label: String {
        switch self {
        case .blockedByThis: return "blocked by this"
        case .blocksThis: return "blocks this"
        case .subIssue: return "sub-issue"
        case .itsEpic: return "its epic"
        case .linked: return "linked"
        }
    }

    /// How `otherKey` relates to `selected`, or nil when unrelated (or the same item). First hit
    /// wins in the order of the cases. Reads the selected item's refs and, when the other item is on
    /// the board, its refs too, so a related item outside "Mine" (a session's blocker) still counts.
    public static func of(_ otherKey: String, toSelected selected: OwnerItem,
                          board: OwnersBoard) -> OwnersRelation? {
        guard otherKey != selected.key else { return nil }
        let other = board.item(otherKey)
        let key = selected.key
        if contains(other?.blockedBy, key) || contains(selected.blocking, otherKey) { return .blockedByThis }
        if contains(selected.blockedBy, otherKey) || contains(other?.blocking, key) { return .blocksThis }
        if other?.parent?.key == key { return .subIssue }
        if selected.parent?.key == otherKey { return .itsEpic }
        if contains(selected.closes, otherKey) || contains(other?.closes, key) { return .linked }
        return nil
    }

    private static func contains(_ refs: [OwnerItemRef]?, _ key: String) -> Bool {
        refs?.contains { $0.key == key } ?? false
    }
}

/// How a Mission Control tile shows while an Owners item is selected.
public enum OwnersTileEmphasis: String, Sendable, Equatable {
    /// Nothing selected, or the selection has no sessions of its own or related ones.
    case plain
    /// The tile's session works on the selected item.
    case highlighted
    /// The tile's session works on an item related to the selection.
    case related
    /// Emphasis is on and this tile is neither.
    case dimmed
}

/// The tile emphasis for one selection, looked up per session (an unlinked session is dimmed
/// whenever emphasis is on).
public struct OwnersTileEmphasisMap: Sendable, Equatable {
    public let ownSessions: Set<String>
    public let relatedSessions: Set<String>

    public init(ownSessions: Set<String>, relatedSessions: Set<String>) {
        self.ownSessions = ownSessions
        self.relatedSessions = relatedSessions
    }

    public var isActive: Bool { !ownSessions.isEmpty || !relatedSessions.isEmpty }

    public func emphasis(forSession sessionID: String) -> OwnersTileEmphasis {
        guard isActive else { return .plain }
        if ownSessions.contains(sessionID) { return .highlighted }
        if relatedSessions.contains(sessionID) { return .related }
        return .dimmed
    }
}

extension OwnersRelation {
    /// Emphasis only switches on when the selected item has a session of its own or a related one;
    /// otherwise every tile stays plain rather than all of them dimming.
    public static func tileEmphasis(selected: OwnerItem?, sessions: [OwnersSessionLink],
                                    board: OwnersBoard) -> OwnersTileEmphasisMap {
        guard let selected else { return OwnersTileEmphasisMap(ownSessions: [], relatedSessions: []) }
        var own = Set<String>()
        var related = Set<String>()
        for session in sessions {
            if session.itemKey == selected.key {
                own.insert(session.sessionID)
            } else if of(session.itemKey, toSelected: selected, board: board) != nil {
                related.insert(session.sessionID)
            }
        }
        return OwnersTileEmphasisMap(ownSessions: own, relatedSessions: related)
    }
}
