import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count >= 3 else {
    print("usage: ax-select-account <current title> <target title>")
    exit(1)
}

let currentTitle = CommandLine.arguments[1]
let targetTitle = CommandLine.arguments[2]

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

func findElement(role: String, title: String, depth: Int = 0, in element: AXUIElement) -> AXUIElement? {
    if string(element, kAXRoleAttribute) == role,
       string(element, kAXTitleAttribute) == title || string(element, kAXDescriptionAttribute) == title {
        return element
    }

    guard depth < 24 else { return nil }
    for child in children(element) {
        if let found = findElement(role: role, title: title, depth: depth + 1, in: child) {
            return found
        }
    }
    return nil
}

guard let menuButton = findElement(role: "AXMenuButton", title: currentTitle, in: root) else {
    print("Меню '\(currentTitle)' не найдено")
    exit(1)
}

let openError = AXUIElementPerformAction(menuButton, kAXPressAction as CFString)
print("Открытие меню: \(openError.rawValue)")
usleep(500_000)

guard let item = findElement(role: "AXMenuItem", title: targetTitle, in: root) else {
    print("Пункт '\(targetTitle)' не найден")
    exit(1)
}

let selectError = AXUIElementPerformAction(item, kAXPressAction as CFString)
print("Выбор пункта: \(selectError.rawValue)")
exit(selectError == .success ? 0 : 1)
