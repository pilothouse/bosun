import AppKit
import Domain

/// Watches Bosun's main window, the app and the displays, and tells its observers whether anyone can
/// see the window (`WindowPresence`) — once per actual change (#154, #155). Mission Control skips its
/// live-title relayouts and pauses its animations on it; any other work that is only worth doing while
/// the window is seen (polling, clocks) can observe it too.
///
/// One instance per window, owned by the window's root view (`BosunView`). Each notification re-reads
/// the window's state; nothing reaches the observers unless the result changed, so a flurry of
/// occlusion notifications costs one comparison each.
@MainActor
final class WindowPresenceMonitor {
    private(set) var presence = WindowPresence.assumedVisible
    private var observers: [(WindowPresence) -> Void] = []
    private weak var window: NSWindow?
    private var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    /// AppKit has no query for display sleep, only its notifications: assume awake until told.
    private var screensAwake = true

    /// Run `observer` on every change of `presence` (not with the current value).
    func observe(_ observer: @escaping (WindowPresence) -> Void) {
        observers.append(observer)
    }

    /// Watch `window` (nil stops watching; the window then counts as not visible).
    func attach(to window: NSWindow?) {
        guard window !== self.window || tokens.isEmpty else { return }
        stopObserving()
        self.window = window
        if let window { startObserving(window) }
        sync()
    }

    private func startObserving(_ window: NSWindow) {
        let app = NotificationCenter.default
        listen(app, NSWindow.didChangeOcclusionStateNotification, object: window) { _ in }
        listen(app, NSApplication.didBecomeActiveNotification, object: NSApp) { _ in }
        listen(app, NSApplication.didResignActiveNotification, object: NSApp) { _ in }
        let workspace = NSWorkspace.shared.notificationCenter
        listen(workspace, NSWorkspace.screensDidSleepNotification, object: nil) { $0.screensAwake = false }
        listen(workspace, NSWorkspace.screensDidWakeNotification, object: nil) { $0.screensAwake = true }
    }

    /// Observe `name`, apply `update` to the monitor, then re-check the presence.
    private func listen(_ center: NotificationCenter, _ name: Notification.Name, object: AnyObject?,
                        update: @escaping (WindowPresenceMonitor) -> Void) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                update(self)
                self.sync()
            }
        }
        tokens.append((center, token))
    }

    private func stopObserving() {
        tokens.forEach { $0.center.removeObserver($0.token) }
        tokens = []
    }

    private func sync() {
        let visible = window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
        let next = WindowPresence(windowVisible: visible, screensAwake: screensAwake, appActive: NSApp.isActive)
        guard next != presence else { return }
        presence = next
        observers.forEach { $0(next) }
    }
}
