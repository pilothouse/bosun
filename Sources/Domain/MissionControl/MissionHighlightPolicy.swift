import Foundation

/// The outline a Mission Control tile gets from its activity when "Highlight activity" is on (#103).
public enum MissionTileBorder: Sendable, Equatable {
    /// Whatever the tile shows today (its connection color, or the plain card border).
    case standard
    /// Work in progress — an accent outline that pulses.
    case working
    /// Finished while you looked elsewhere — a green outline.
    case done
    /// Waiting for you, with Highlight "needs you" on (#112) — an amber outline that pulses.
    case attention
}

/// How a tile is emphasized: its outline, and whether its terminal body is dimmed.
public struct MissionTileTreatment: Sendable, Equatable {
    public let border: MissionTileBorder
    public let dimmed: Bool

    public init(border: MissionTileBorder, dimmed: Bool) {
        self.border = border
        self.dimmed = dimmed
    }
}

/// The "Highlight activity" rule (#103): make every tile's state readable at a glance without hiding
/// any tile. Working and done tiles get an outline, quiet tiles dim, and "needs you" keeps its own
/// amber treatment. Off returns the plain treatment for everything, so the toggle is invisible.
///
/// Highlight "needs you" (#112, `highlightAttention`) is its own opt-in: a waiting tile gets the amber
/// outline whether "Highlight activity" is on or off, and wins over it. Off leaves "needs you" as before.
public enum MissionHighlightPolicy {
    public static func treatment(activity: MissionTileActivity, focused: Bool, enabled: Bool,
                                 highlightAttention: Bool = false) -> MissionTileTreatment {
        if highlightAttention, activity == .attention { return MissionTileTreatment(border: .attention, dimmed: false) }
        guard enabled else { return MissionTileTreatment(border: .standard, dimmed: false) }
        switch activity {
        case .working: return MissionTileTreatment(border: .working, dimmed: false)
        case .done: return MissionTileTreatment(border: .done, dimmed: false)
        case .attention: return MissionTileTreatment(border: .standard, dimmed: false)
        // The focused tile is where you type; dimming it would hide your own work.
        case .idle: return MissionTileTreatment(border: .standard, dimmed: !focused)
        }
    }
}
