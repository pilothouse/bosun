import Foundation

/// Whether anyone can see Bosun's main window right now (#154, #155), from what AppKit reports. Work
/// that only the eye benefits from — repainting live session titles, running animations — waits on it,
/// so a window behind other windows, minimized, in a hidden app or on a sleeping display costs nothing.
/// A window that is in view keeps animating while another app is frontmost: Mission Control on a
/// second display is watched while you type elsewhere.
public struct WindowPresence: Sendable, Equatable {
    /// The window is on screen and not fully covered, minimized, or in a hidden app.
    public let windowVisible: Bool
    /// The displays are awake.
    public let screensAwake: Bool

    public init(windowVisible: Bool, screensAwake: Bool) {
        self.windowVisible = windowVisible
        self.screensAwake = screensAwake
    }

    /// What holds before the window has reported anything: visible, so nothing waits by mistake.
    public static let assumedVisible = WindowPresence(windowVisible: true, screensAwake: true)

    /// Someone could be looking at the window: what changes in it is repainted and its marks animate.
    public var isSeen: Bool { windowVisible && screensAwake }
}
