import Foundation

/// When timed background refreshes (the GitHub panel's auto-refresh, the Owners list) may fetch (#160):
/// only while someone could look at what they fetch — Bosun is the active app, or its window is on
/// screen while another app is — with the displays awake, and while there is a network to fetch over.
/// A skipped refresh is not lost: the App layer catches it up the moment this turns true again.
/// Refreshes the user asks for (the ⟳ button, opening a repo) don't ask this.
public enum BackgroundRefreshPolicy {
    public static func mayFetch(appActive: Bool, presence: WindowPresence, networkUp: Bool) -> Bool {
        networkUp && presence.screensAwake && (appActive || presence.windowVisible)
    }
}
