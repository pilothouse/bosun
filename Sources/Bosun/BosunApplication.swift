import AppKit

/// Bosun's `NSApplication`, only to see every quit as it starts. ⌘Q, the Quit Apple event, the last
/// window closing and Sparkle's relaunch all go through `terminate(_:)`, and on ⌘Q AppKit saves window
/// state *before* it asks the delegate whether to quit: with a starved dispatch pool that save never
/// finishes, so the delegate is never asked. `onTerminate` runs first, before any of that.
final class BosunApplication: NSApplication {
    var onTerminate: (() -> Void)?

    override func terminate(_ sender: Any?) {
        onTerminate?()
        super.terminate(sender)
    }
}
