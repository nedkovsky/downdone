import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count >= 3 else {
    print("usage: ax-press-menu <menu bar item> <menu item>")
    exit(1)
}

let menuBarTitle = CommandLine.arguments[1]
let menuItemTitle = CommandLine.arguments[2]

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let root = AXUIElementCreateApplication(app.processIdentifier)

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

func find(role: String, title: String, in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    if string(element, kAXRoleAttribute) == role,
       string(element, kAXTitleAttribute) == title {
        return element
    }
    guard depth < 20 else { return nil }
    for child in children(element) {
        if let found = find(role: role, title: title, in: child, depth: depth + 1) {
            return found
        }
    }
    return nil
}

guard let menuBarItem = find(role: "AXMenuBarItem", title: menuBarTitle, in: root) else {
    print("Меню '\(menuBarTitle)' не найдено")
    exit(1)
}

let openError = AXUIElementPerformAction(menuBarItem, kAXPressAction as CFString)
print("Меню: \(openError.rawValue)")
usleep(400_000)

guard let menuItem = find(role: "AXMenuItem", title: menuItemTitle, in: root) else {
    print("Пункт '\(menuItemTitle)' не найден")
    exit(1)
}

let pressError = AXUIElementPerformAction(menuItem, kAXPressAction as CFString)
print("Пункт: \(pressError.rawValue)")
exit(pressError == .success ? 0 : 1)
