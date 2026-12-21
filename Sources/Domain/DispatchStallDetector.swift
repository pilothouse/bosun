import Foundation

/// Whether the app's shared pool of dispatch workers still runs work. When enough workers block for
/// good, the pool stops starting new ones and every queued block waits: AppKit then drops the Quit
/// Apple event (Dock, Activity Monitor) and hangs on ⌘Q while saving window state. A monitor posts a
/// ping block every `checkInterval` and asks `check(at:)` whether the last one is overdue.
///
/// Times are seconds on a clock that stops while the Mac sleeps (`ProcessInfo.systemUptime`), so a
/// ping posted before sleep isn't counted as late after wake.
public struct DispatchStallDetector: Sendable, Equatable {
    /// What changed at a check or a served ping.
    public enum Event: Sendable, Equatable {
        /// A ping has waited `stallAfter`: reported once per stall.
        case began
        /// A waiting ping finally ran: the pool recovered.
        case ended
    }

    /// How often the monitor posts a ping and checks.
    public static let checkInterval: TimeInterval = 10
    /// How long a ping may wait before the pool counts as stalled: two check intervals, so a ping that
    /// App Nap merely delays in a background app doesn't count.
    public static let stallAfter: TimeInterval = 20

    private var pendingSince: TimeInterval?
    public private(set) var isStalled = false

    public init() {}

    /// A new ping is posted only when none is waiting, so a stalled pool doesn't pile up pings.
    public var needsPing: Bool { pendingSince == nil }

    public mutating func pingSent(at time: TimeInterval) {
        if pendingSince == nil { pendingSince = time }
    }

    /// The waiting ping ran. `.ended` when it ends a stall.
    public mutating func pingServed() -> Event? {
        pendingSince = nil
        guard isStalled else { return nil }
        isStalled = false
        return .ended
    }

    /// `.began` the first time the waiting ping is `stallAfter` late; nil otherwise.
    public mutating func check(at time: TimeInterval) -> Event? {
        guard !isStalled, let since = pendingSince, time - since >= Self.stallAfter else { return nil }
        isStalled = true
        return .began
    }
}

/// How long Bosun gives AppKit to finish quitting before it ends the process itself. A normal quit takes
/// a fraction of a second; a stalled dispatch pool would hang it forever.
public enum QuitWatchdog {
    public static let normalDelay: TimeInterval = 5
    /// When the pool is already known to be stalled, AppKit can't finish, so waiting longer only
    /// shows the user a spinning cursor.
    public static let stalledDelay: TimeInterval = 1

    public static func delay(poolStalled: Bool) -> TimeInterval {
        poolStalled ? stalledDelay : normalDelay
    }
}

/// Names the stack report Bosun saves when it stalls, so reports sort by time and say what stalled.
public enum StallReport {
    public enum Kind: String, Sendable {
        /// Quitting didn't finish in time.
        case quit
        /// The dispatch pool stopped running work.
        case dispatch
    }

    /// `Bosun-stall-<kind>-YYYY-MM-DD-HHmmss.txt` in `timeZone`.
    public static func fileName(kind: Kind, date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d-%02d-%02d-%02d%02d%02d",
                           parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                           parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        return "Bosun-stall-\(kind.rawValue)-\(stamp).txt"
    }
}
