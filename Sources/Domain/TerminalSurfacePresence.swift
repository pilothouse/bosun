/// What a terminal surface tells its renderer about itself (#148): whether it is on screen, and
/// whether it holds the keyboard.
///
/// The terminal engine starts every surface visible and focused and leaves the rest to the host. A
/// surface nobody updates keeps its display link, renderer and cursor blink running at display rate
/// in an inactive tab, an off-page tile, a hidden app or a background app — about 1 % CPU per idle
/// tab. These rules say when each signal must go off.
public enum TerminalSurfacePresence {

    /// On screen: the surface sits in a window, neither it nor an ancestor is hidden (an inactive
    /// tab's pane, an off-page tile), and the window itself is visible — not ordered out, minimized,
    /// fully covered, or in a hidden app.
    public static func isVisible(hasWindow: Bool, hidden: Bool, windowVisible: Bool) -> Bool {
        hasWindow && !hidden && windowVisible
    }

    /// Holds the keyboard: the surface is the key window's first responder while the app is active.
    /// Any other surface shows a hollow cursor and doesn't blink it.
    public static func isFocused(isKeyWindow: Bool, appActive: Bool, isFirstResponder: Bool) -> Bool {
        isKeyWindow && appActive && isFirstResponder
    }
}

/// Decides whether a value must be pushed to an outside consumer (#148): the first time, and whenever
/// it differs from the value last pushed. A view re-checks its state on every notification it
/// observes; the gate keeps the consumer from hearing the same value twice in a row.
public struct PushGate<Value: Equatable> {
    private var pushed: Value?

    public init() {}

    /// Whether `value` must be pushed. Records it as the value last pushed.
    public mutating func shouldPush(_ value: Value) -> Bool {
        defer { pushed = value }
        return pushed != value
    }
}
