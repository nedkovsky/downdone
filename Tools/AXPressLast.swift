import AppKit
import ApplicationServices
import Foundation

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let wanted = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Открыть"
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

var matches: [AXUIElement] = []

func walk(_ element: AXUIElement, depth: Int) {
    let role = string(element, kAXRoleAttribute)
    let title = string(element, kAXTitleAttribute)
    let description = string(element, kAXDescriptionAttribute)
    if role == "AXButton", title.contains(wanted) || description.contains(wanted) {
        matches.append(element)
    }
    guard depth < 20 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
    }
}

walk(root, depth: 0)

guard let target = matches.last else {
    print("Кнопка '\(wanted)' не найдена")
    exit(1)
}

let error = AXUIElementPerformAction(target, kAXPressAction as CFString)
print("AXPress last '\(wanted)': \(error.rawValue), matches=\(matches.count)")
exit(error == .success ? 0 : 1)
