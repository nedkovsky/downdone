import AppKit
import ApplicationServices
import Foundation

func runningApp() -> NSRunningApplication? {
    if CommandLine.arguments.count > 1, let pid = pid_t(CommandLine.arguments[1]) {
        return NSRunningApplication(processIdentifier: pid)
    }
    return NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first
}

guard let app = runningApp() else {
    print("Приложение не запущено")
    exit(1)
}

let root = AXUIElementCreateApplication(app.processIdentifier)

func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return ""
    }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}

func pointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let axValue = value else { return nil }
    // swiftlint:disable:next force_cast
    let ax = axValue as! AXValue
    var point = CGPoint.zero
    guard AXValueGetValue(ax, .cgPoint, &point) else { return nil }
    return point
}

func sizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let axValue = value else { return nil }
    // swiftlint:disable:next force_cast
    let ax = axValue as! AXValue
    var size = CGSize.zero
    guard AXValueGetValue(ax, .cgSize, &size) else { return nil }
    return size
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
          let list = value as? [AXUIElement] else { return [] }
    return list
}

func dump(_ element: AXUIElement, depth: Int) {
    let role = stringAttribute(element, kAXRoleAttribute)
    let title = stringAttribute(element, kAXTitleAttribute)
    let description = stringAttribute(element, kAXDescriptionAttribute)
    let value = stringAttribute(element, kAXValueAttribute)
    let position = pointAttribute(element, kAXPositionAttribute)
    let size = sizeAttribute(element, kAXSizeAttribute)

    let hasInfo = !title.isEmpty || !description.isEmpty || !value.isEmpty
    if hasInfo || role == "AXRow" || role == "AXOutline" {
        let pos = position.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "?"
        let sz = size.map { "[\(Int($0.width))x\(Int($0.height))]" } ?? "?"
        print(String(repeating: "  ", count: depth) + "\(role) pos=\(pos) size=\(sz) title='\(title)' desc='\(description)' value='\(value)'")
    }

    guard depth < 12 else { return }
    for child in children(element) {
        dump(child, depth: depth + 1)
    }
}

print("pid=\(app.processIdentifier) name=\(app.localizedName ?? "?")")
dump(root, depth: 0)
