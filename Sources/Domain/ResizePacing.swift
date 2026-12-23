import Foundation

/// How often a pane re-lays its content while its width is being dragged — a window live resize, or a
/// split divider (#159). Ten times a second at most; slower when one layout is expensive (a long pull
/// request thread), so re-layout never takes more than a quarter of the main thread and the drag stays
/// smooth. The pane re-lays once more when the drag ends, so its final layout never depends on this.
public enum ResizePacing {
    /// The fastest pace: ten re-layouts a second.
    public static let minimumInterval: TimeInterval = 0.1

    /// The shortest gap between two re-layouts during a drag, given how long the last layout took:
    /// three times that cost, so layout runs at most a quarter of the time, and never under
    /// `minimumInterval`.
    public static func interval(lastLayoutDuration: TimeInterval) -> TimeInterval {
        max(minimumInterval, lastLayoutDuration * 3)
    }
}
