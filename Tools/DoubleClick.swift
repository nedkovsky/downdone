import ApplicationServices
import AppKit

guard CommandLine.arguments.count >= 3,
      let x = Double(CommandLine.arguments[1]),
      let y = Double(CommandLine.arguments[2]) else {
    print("usage: double-click x y")
    exit(1)
}

let point = CGPoint(x: x, y: y)
let source = CGEventSource(stateID: .hidSystemState)

func post(_ type: CGEventType, clickState: Int64) {
    guard let event = CGEvent(
        mouseEventSource: source,
        mouseType: type,
        mouseCursorPosition: point,
        mouseButton: .left
    ) else { return }
    event.setIntegerValueField(.mouseEventClickState, value: clickState)
    event.post(tap: .cghidEventTap)
}

CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
    .post(tap: .cghidEventTap)
usleep(100_000)
post(.leftMouseDown, clickState: 1)
usleep(60_000)
post(.leftMouseUp, clickState: 1)
usleep(80_000)
post(.leftMouseDown, clickState: 2)
usleep(60_000)
post(.leftMouseUp, clickState: 2)

print("double-click at (\(x), \(y))")
