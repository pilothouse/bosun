import CoreGraphics
import Foundation

// drag <x1> <y1> <x2> <y2> [hold] — press the left button at (x1,y1) (screen points, top-left origin,
// matching AX `position`), move in small steps to (x2,y2), keep nudging there for `hold` seconds while
// still pressed, then release. The steps matter: a view sees each `leftMouseDragged`, so a drag that
// jumped straight to the target would skip the thresholds and bands it crosses on the way.

let argv = CommandLine.arguments
guard argv.count >= 5, let x1 = Double(argv[1]), let y1 = Double(argv[2]),
      let x2 = Double(argv[3]), let y2 = Double(argv[4]) else {
    FileHandle.standardError.write(Data("usage: drag <x1> <y1> <x2> <y2> [hold]\n".utf8))
    exit(2)
}
let hold = argv.count >= 6 ? (Double(argv[5]) ?? 0.3) : 0.3

func post(_ type: CGEventType, _ point: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
        .post(tap: .cghidEventTap)
}

let from = CGPoint(x: x1, y: y1), to = CGPoint(x: x2, y: y2)
post(.mouseMoved, from); usleep(200_000)
post(.leftMouseDown, from); usleep(150_000)
let steps = 30
for step in 1...steps {
    let t = Double(step) / Double(steps)
    post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
    usleep(20_000)
}
for step in 0..<max(1, Int(hold * 10)) {
    post(.leftMouseDragged, CGPoint(x: to.x + Double(step % 2), y: to.y)); usleep(100_000)
}
post(.leftMouseUp, to)
