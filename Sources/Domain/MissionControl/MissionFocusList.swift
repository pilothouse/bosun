import Foundation

/// One card in Focus view's session list (#110): the session, and whether it is the one in focus.
public struct MissionFocusRow: Sendable, Equatable {
    public let tile: MissionTile
    public let selected: Bool

    public init(tile: MissionTile, selected: Bool) {
        self.tile = tile
        self.selected = selected
    }
}

/// Focus view's session list (#110). It keeps every visible session in display order — including the
/// hero, marked selected — so the list always shows where you are instead of dropping that session.
public enum MissionFocusList {
    public static func rows(visible: [MissionTile], hero: String?) -> [MissionFocusRow] {
        visible.map { MissionFocusRow(tile: $0, selected: $0.id == hero) }
    }
}
