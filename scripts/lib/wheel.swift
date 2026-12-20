import CoreGraphics
import Foundation

// wheel <x> <y> <dy> [count] — move the cursor to (x,y) (screen points, top-left origin) and post
// `count` scroll-wheel events of `dy` pixels each: negative scrolls the content up (towards the end of
// a list), positive back towards its start. Pixel units with no gesture phase, like a plain mouse
// wheel, so there is no momentum and no rubber-band: the view lands exactly where the deltas say,
// clamped to its ends.

let argv = CommandLine.arguments
guard argv.count >= 4, let posX = Double(argv[1]), let posY = Double(argv[2]), let dy = Int32(argv[3]) else {
    FileHandle.standardError.write(Data("usage: wheel <x> <y> <dy> [count]\n".utf8))
    exit(2)
}
let count = argv.count >= 5 ? max(1, Int(argv[4]) ?? 1) : 1
let point = CGPoint(x: posX, y: posY)

CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
    .post(tap: .cghidEventTap)
usleep(150_000)
for _ in 0..<count {
    let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)
    event?.location = point
    event?.post(tap: .cghidEventTap)
    usleep(15_000)
}
