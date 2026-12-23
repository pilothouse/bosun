import Foundation

/// One pane's stuck-busy backstop (#94) as a single re-armable main-queue timer (#157).
///
/// The backstop is re-armed on every activity signal, and a tool reporting OSC 9;4 progress sends
/// them continuously. Scheduling a fresh `asyncAfter` per signal left every cancelled block queued
/// until its own deadline — about 12,000 pending blocks for a pane reporting at 20 Hz. This keeps one
/// timer source per pane and only moves its deadline. Owned by the pane's `TerminalSession`, so the
/// timer is cancelled when the pane is freed or replaced by a reconnect.
final class BusyBackstop {
    private let timer: DispatchSourceTimer

    /// `fire` runs on the main queue when an armed deadline passes.
    init(fire: @escaping () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler(handler: fire)
        timer.schedule(deadline: .distantFuture)
        timer.activate()
    }

    /// Fire `after` seconds from now (give or take `leeway`), replacing any earlier deadline.
    func arm(after interval: TimeInterval, leeway: DispatchTimeInterval) {
        timer.schedule(deadline: .now() + interval, leeway: leeway)
    }

    /// Never fire until armed again.
    func disarm() {
        timer.schedule(deadline: .distantFuture)
    }

    deinit {
        timer.cancel()
    }
}
