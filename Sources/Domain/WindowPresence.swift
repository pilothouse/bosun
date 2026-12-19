import Foundation

/// Whether anyone can see Bosun's main window right now (#154, #155), from what AppKit reports. Work
/// that only the eye benefits from — repainting live session titles, running animations — waits on it,
/// so a window behind other windows, minimized, in a hidden app or on a sleeping display costs nothing.
public struct WindowPresence: Sendable, Equatable {
    /// The window is on screen and not fully covered, minimized, or in a hidden app.
    public let windowVisible: Bool
    /// The displays are awake.
    public let screensAwake: Bool
    /// Bosun is the frontmost app.
    public let appActive: Bool

    public init(windowVisible: Bool, screensAwake: Bool, appActive: Bool) {
        self.windowVisible = windowVisible
        self.screensAwake = screensAwake
        self.appActive = appActive
    }

    /// What holds before the window has reported anything: visible, so nothing waits by mistake.
    public static let assumedVisible = WindowPresence(windowVisible: true, screensAwake: true, appActive: true)

    /// Someone could be looking at the window: what changes in it should be repainted.
    public var isSeen: Bool { windowVisible && screensAwake }

    /// Animations run: the window is seen and Bosun is frontmost. Behind another app's window the marks
    /// hold still — a spinner and an outline still say "working" and "needs you" without moving.
    public var animates: Bool { isSeen && appActive }
}
