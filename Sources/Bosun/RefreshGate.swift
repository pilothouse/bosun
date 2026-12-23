import AppKit
import Domain

/// Whether timed background refreshes may fetch right now (`BackgroundRefreshPolicy`): from whether
/// Bosun is the active app, whether its main window is seen (`WindowPresenceMonitor`), and whether
/// there is a network (`NetworkWatch`). Its observers hear when it opens again, so a tick it held back
/// catches up at once — on becoming active, on the window coming into view, on the network returning
/// (#160). Closing needs no call: each tick reads `isOpen` when it fires.
///
/// One instance for the app, built before the controllers that tick; the window's presence is attached
/// once the root view exists (`watch(_:)`). Until then the window counts as visible.
@MainActor
final class RefreshGate {
    private let network = NetworkWatch()
    private var presence: WindowPresenceMonitor?
    private var observers: [() -> Void] = []
    private var tokens: [NSObjectProtocol] = []
    private var wasOpen = true

    init() {
        network.onRestored = { [weak self] in self?.recheck() }
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recheck() }
            })
        }
        wasOpen = isOpen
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

    /// Run `observer` every time the gate opens again.
    func onOpen(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    private func recheck() {
        let open = isOpen
        defer { wasOpen = open }
        guard open, !wasOpen else { return }
        observers.forEach { $0() }
    }
}
