import Foundation

/// What to do when a connection pane's `ssh` exits (#109).
public enum ConnectionExitOutcome: Sendable, Equatable {
    /// Keep ghostty's "Process exited. Press any key to close." screen, as before #109.
    case showExited
    /// Keep the pane in place and reconnect it with backoff.
    case reconnect
}

/// Which connection exits reconnect in place (#109). `ssh` exits with 255 for its own errors — the
/// connection dropped, timed out or was refused — and with the remote command's code otherwise, so
/// only 255 can mean "the link went away". A 255 can also mean a bad host or a rejected key, which
/// fails within a second on a working network: retrying that would loop forever, so a fast first
/// failure on a live network shows the error instead. While already retrying, or while offline, a fast
/// failure is just the host or the network still being down.
public enum ConnectionExitPolicy {
    /// The exit code `ssh` uses for its own errors.
    public static let connectionErrorCode: UInt32 = 255
    /// A session younger than this that fails with 255 on a live network never got going.
    public static let minimumUptimeMs: UInt64 = 10_000

    public static func outcome(exitCode: UInt32, runtimeMs: UInt64, autoReconnect: Bool,
                               retrying: Bool, networkUp: Bool) -> ConnectionExitOutcome {
        guard autoReconnect, exitCode == connectionErrorCode else { return .showExited }
        if retrying || !networkUp || runtimeMs >= minimumUptimeMs { return .reconnect }
        return .showExited
    }
}

/// How long a lost connection waits before each reconnect attempt (#109): quick first retries for a
/// blip, then a steady 30 s while a host stays down. There is no attempt limit — the pane keeps
/// trying until it reconnects or the user closes it.
public enum ReconnectBackoff {
    private static let steps: [TimeInterval] = [1, 2, 5, 10]
    public static let steady: TimeInterval = 30

    public static func delay(attempt: Int) -> TimeInterval {
        let index = max(0, attempt)
        return index < steps.count ? steps[index] : steady
    }
}
