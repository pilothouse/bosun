import AppKit
import Domain

/// Whether timed background refreshes may fetch right now (`BackgroundRefreshPolicy`): from whether
/// Bosun is the active app, whether its main window is seen (`WindowPresenceMonitor`), and whether
/// there is a network (`NetworkWatch`). Its observers hear every time an input changes and the gate is
/// open, so a tick it held back catches up at once — on becoming active, on the window coming into
/// view, on the network returning (#160). Closing needs no call: each tick reads `isOpen` when it
/// fires. The gate keeps no "was open" state of its own: the network reports only its return, so a
/// close nobody saw would leave such state stale and swallow the next opening. Observers run only a
/// tick they hold (`HeldRefresh`), so hearing an opening that changed nothing costs nothing.
///
/// One instance for the app, built before the controllers that tick; the window's presence is attached
/// once the root view exists (`watch(_:)`). Until then the window counts as visible.
@MainActor
final class RefreshGate {
    private let network = NetworkWatch()
    private var presence: WindowPresenceMonitor?
    private var observers: [() -> Void] = []
    private var tokens: [NSObjectProtocol] = []

    init() {
        network.onRestored = { [weak self] in self?.recheck() }
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recheck() }
            })
        }
    }

    var isOpen: Bool {
        BackgroundRefreshPolicy.mayFetch(appActive: NSApp.isActive,
                                         presence: presence?.presence ?? .assumedVisible,
                                         networkUp: network.isUp)
    }

    /// Follow the main window's presence.
    func watch(_ presence: WindowPresenceMonitor) {
        self.presence = presence
        presence.observe { [weak self] _ in self?.recheck() }
        recheck()
    }

    /// Run `observer` every time an input changes and the gate is open.
    func onOpen(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    private func recheck() {
        guard isOpen else { return }
        observers.forEach { $0() }
    }
}
