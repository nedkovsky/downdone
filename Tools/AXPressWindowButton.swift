import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count >= 3 else {
    print("usage: ax-press-window-button <window title substring> <button title substring>")
    exit(1)
}

let windowNeedle = CommandLine.arguments[1]
let buttonNeedle = CommandLine.arguments[2]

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

func findWindow() -> AXUIElement? {
    guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    return windows.first { string($0, kAXTitleAttribute).contains(windowNeedle) }
}

func findButton(in element: AXUIElement, depth: Int) -> AXUIElement? {
    if string(element, kAXRoleAttribute) == "AXButton" {
        let title = string(element, kAXTitleAttribute)
        let description = string(element, kAXDescriptionAttribute)
        if title.contains(buttonNeedle) || description.contains(buttonNeedle) {
            return element
        }
    }

    guard depth < 20 else { return nil }
    for child in children(element) {
        if let found = findButton(in: child, depth: depth + 1) {
            return found
        }
    }
    return nil
}

guard let window = findWindow() else {
    print("Окно '\(windowNeedle)' не найдено")
    exit(1)
}

guard let button = findButton(in: window, depth: 0) else {
    print("Кнопка '\(buttonNeedle)' не найдена")
    exit(1)
}

let error = AXUIElementPerformAction(button, kAXPressAction as CFString)
print("AXPress '\(buttonNeedle)' in '\(windowNeedle)': \(error.rawValue)")
exit(error == .success ? 0 : 1)
