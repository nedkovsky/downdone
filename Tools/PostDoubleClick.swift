import AppKit
import ApplicationServices
import Foundation

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let root = AXUIElementCreateApplication(app.processIdentifier)
let wanted = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Папка Загрузки"

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    attribute(element, name)
}

func point(_ element: AXUIElement) -> CGPoint? {
    guard let value = axValue(element, kAXPositionAttribute) else { return nil }
    // swiftlint:disable:next force_cast
    let axValue = value as! AXValue
    var point = CGPoint.zero
    guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
    return point
}

func size(_ element: AXUIElement) -> CGSize? {
    guard let value = axValue(element, kAXSizeAttribute) else { return nil }
    // swiftlint:disable:next force_cast
    let axValue = value as! AXValue
    var size = CGSize.zero
    guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
    return size
}

var target: AXUIElement?

func walk(_ element: AXUIElement, depth: Int) {
    if target != nil { return }
    let value = string(element, kAXValueAttribute)
    let description = string(element, kAXDescriptionAttribute)
    if value.contains(wanted) || description.contains(wanted) {
        target = element
        return
    }
    guard depth < 20 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
        if target != nil { return }
    }
}

walk(root, depth: 0)

guard let target, let position = point(target), let targetSize = size(target) else {
    print("Элемент '\(wanted)' не найден")
    exit(1)
}

let center = CGPoint(x: position.x + targetSize.width / 2, y: position.y + targetSize.height / 2)
print("Центр элемента: \(center)")

let source = CGEventSource(stateID: .privateState)
let pid = app.processIdentifier

func post(_ type: CGEventType, clickState: Int64) {
    guard let event = CGEvent(
        mouseEventSource: source,
        mouseType: type,
        mouseCursorPosition: center,
        mouseButton: .left
    ) else { return }
    event.setIntegerValueField(.mouseEventClickState, value: clickState)
    CGEventPostToPid(pid, event)
}

post(.leftMouseDown, clickState: 1)
usleep(60_000)
post(.leftMouseUp, clickState: 1)
usleep(80_000)
post(.leftMouseDown, clickState: 2)
usleep(60_000)
post(.leftMouseUp, clickState: 2)
print("Двойной щелчок отправлен процессу \(pid) без перемещения системного курсора")
