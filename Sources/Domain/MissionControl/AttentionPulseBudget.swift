import Foundation

/// How long a waiting tile's "needs you" outline pulses (#155): ten seconds of animating per wait, then
/// it holds a steady amber outline. A pulse that ran for hours redrew the tile every frame and said
/// nothing the steady outline doesn't. Time while it couldn't animate (the window hidden, the app in
/// the background) isn't spent, so a wait that began while you were away still pulses when you look.
///
/// One budget per wait: start a fresh one when the tile starts waiting again.
public struct AttentionPulseBudget: Sendable, Equatable {
    public static let seconds: TimeInterval = 10

    private var left = AttentionPulseBudget.seconds
    /// When the pulse last started or resumed; nil while it is stopped.
    private var runningSince: TimeInterval?

    public init() {}

    /// The pulse starts (or keeps running) at `now`: the seconds it may still run, or nil once the
    /// budget is spent — the outline then stays steady.
    public mutating func start(at now: TimeInterval) -> TimeInterval? {
        if let since = runningSince { left -= now - since }
        guard left > 0 else {
            runningSince = nil
            return nil
        }
        runningSince = now
        return left
    }

    /// The pulse stops at `now` (the window went out of view, the app to the background): the time it
    /// ran is spent, the rest waits for the next `start`.
    public mutating func pause(at now: TimeInterval) {
        guard let since = runningSince else { return }
        left -= now - since
        runningSince = nil
    }
}
