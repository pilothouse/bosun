import CoreGraphics
import Foundation

// clicks <n> <x> <y> [right|ctrl] — n quick clicks at a screen point (top-left origin, matching AX
// `position`). n = 0 only moves the cursor there (to park it off a hover effect). `right` clicks the
// right button instead of the left one; `ctrl` holds Control on a left click (a one-button mouse's
// right-click).
//
// Each press carries its click count in `mouseEventClickState`, which is what AppKit turns into
// `NSEvent.clickCount` — a plain repeated click would arrive as two single clicks.

let argv = CommandLine.arguments
guard argv.count >= 4, let count = Int(argv[1]), count >= 0,
      let posX = Double(argv[2]), let posY = Double(argv[3]) else {
    FileHandle.standardError.write(Data("usage: clicks <n> <x> <y> [right|ctrl]\n".utf8))
    exit(2)
}
let point = CGPoint(x: posX, y: posY)
let right = argv.count >= 5 && argv[4] == "right"
let control = argv.count >= 5 && argv[4] == "ctrl"

// Move first, so the target takes its hover / first-responder state before the press.
CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
    .post(tap: .cghidEventTap)
usleep(200_000)

let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
    right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
for click in stride(from: 1, through: count, by: 1) {
    for type in [down, up] {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(click))
        if control { event?.flags = .maskControl }
        event?.post(tap: .cghidEventTap)
        usleep(type == down ? 40_000 : 60_000)
    }
}
