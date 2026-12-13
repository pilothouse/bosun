import Foundation

/// What the control bar shows of the waiting sessions: the first `shown` chips, then a "+N" (the rest)
/// when `showsMore`.
public struct MissionChipFit: Sendable, Equatable {
    public let shown: Int
    public let showsMore: Bool

    public init(shown: Int, showsMore: Bool) {
        self.shown = shown
        self.showsMore = showsMore
    }
}

/// Rules for the sessions that need the user (they rang the bell), as the control bar, its
/// "Needs you" menu and ⌃⌘J show them (#135). They live in the bar, never in a strip of their own, so
/// a session starting or stopping waiting never moves or resizes a tile.
public enum MissionAttentionPolicy {

    /// How many chips of `widths` (in order, `gap` apart) fit in `available` points. When they don't all
    /// fit, the ones that do are followed by a "+N" chip `moreWidth` wide (one `gap` after the last chip),
    /// and room is left for it. Order is kept: a chip that doesn't fit folds every chip after it too.
    public static func chipsThatFit(widths: [Double], available: Double, gap: Double,
                                    moreWidth: Double) -> MissionChipFit {
        guard !widths.isEmpty else { return MissionChipFit(shown: 0, showsMore: false) }
        let all = widths.reduce(0, +) + gap * Double(widths.count - 1)
        if all <= available { return MissionChipFit(shown: widths.count, showsMore: false) }
        let shown = prefixThatFits(widths, available: available - moreWidth, gap: gap)
        return MissionChipFit(shown: shown, showsMore: moreWidth <= available)
    }

    /// The longest prefix of `widths` whose chips, each followed by `gap`, fit in `available`.
    private static func prefixThatFits(_ widths: [Double], available: Double, gap: Double) -> Int {
        var used = 0.0
        for (index, width) in widths.enumerated() {
            used += width + gap
            if used > available { return index }
        }
        return widths.count
    }

    /// The waiting session ⌃⌘J goes to: the first one after `current` in tile order, wrapping around.
    /// Without focus (or when the focused session is gone) it's the first waiting session. When the
    /// focused session is the only one waiting, it stays there. Nil when nobody is waiting.
    public static func nextWaiting(after current: String?, in tiles: [MissionTile]) -> String? {
        guard tiles.contains(where: { $0.activity == .attention }) else { return nil }
        guard let current, let start = tiles.firstIndex(where: { $0.id == current }) else {
            return tiles.first { $0.activity == .attention }?.id
        }
        for offset in 1...tiles.count {
            let tile = tiles[(start + offset) % tiles.count]
            if tile.activity == .attention { return tile.id }
        }
        return nil
    }
}
