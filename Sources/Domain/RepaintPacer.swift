import Foundation

/// Paces the repaints a stream of changes asks for (#154): the first change repaints at once, then at
/// most one repaint per `interval`, which picks up everything that changed meanwhile. While nobody can
/// see the result, changes only mark it stale; the caller repaints once when it comes back into view.
///
/// The caller owns the clock, the timer and the repaint: `changed` says whether to repaint now, to arm
/// a one-shot timer, or nothing; `timerFired` whether that timer still has work; `repainted` records
/// every repaint, whatever asked for it — so a repaint for another reason also settles the changes.
public struct RepaintPacer: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        /// Repaint now.
        case now
        /// Arm a timer for this many seconds, then ask `timerFired`.
        case after(TimeInterval)
        /// Nothing to do yet: a timer is already armed, or nobody can see the result.
        case wait
    }

    public let interval: TimeInterval
    /// A change no repaint has picked up yet.
    public private(set) var isStale = false
    private var lastRepaint: TimeInterval?
    private var timerArmed = false

    public init(interval: TimeInterval) {
        self.interval = interval
    }

    /// Something changed at `now`; `seen` is whether anyone can see the result.
    public mutating func changed(at now: TimeInterval, seen: Bool) -> Decision {
        isStale = true
        guard seen, !timerArmed else { return .wait }
        guard let last = lastRepaint, now - last < interval else { return .now }
        timerArmed = true
        return .after(last + interval - now)
    }

    /// The armed timer fired: whether to repaint (not when a repaint since then picked the changes up,
    /// nor while nobody can see the result — that waits for the next look).
    public mutating func timerFired(seen: Bool) -> Bool {
        timerArmed = false
        return isStale && seen
    }

    /// A repaint ran at `now`: it showed every change so far.
    public mutating func repainted(at now: TimeInterval) {
        lastRepaint = now
        isStale = false
    }
}
