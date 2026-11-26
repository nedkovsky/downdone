import AppKit
import ApplicationServices
import Foundation

// Presses an AXButton nested inside an accessibility group with the specified description.
// Usage: ax-press-in-group <group description>

guard CommandLine.arguments.count > 1 else {
    print("usage: ax-press-in-group <group description>")
    exit(1)
}

let groupDescription = CommandLine.arguments[1]

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let root = AXUIElementCreateApplication(app.processIdentifier)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    (attribute(element, name) as? String) ?? ""
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

var target: AXUIElement?

func walk(_ element: AXUIElement, depth: Int, insideGroup: Bool) {
    if target != nil { return }
    let desc = string(element, kAXDescriptionAttribute)
    let role = string(element, kAXRoleAttribute)

    var inTargetGroup = insideGroup
    if desc == groupDescription, role == "AXGroup" {
        inTargetGroup = true
    }
    if inTargetGroup, role == "AXButton", desc == "Подключить" {
        target = element
        return
    }

    guard depth < 24 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1, insideGroup: inTargetGroup)
        if target != nil { return }
    }
}

walk(root, depth: 0, insideGroup: false)

guard let target else {
    print("Кнопка в группе '\(groupDescription)' не найдена")
    exit(1)
}

let error = AXUIElementPerformAction(target, kAXPressAction as CFString)
print("AXPress в группе '\(groupDescription)': \(error.rawValue)")
exit(error == .success ? 0 : 1)
