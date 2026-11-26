import AppKit
import ApplicationServices
import Foundation

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let wanted = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Download report"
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

var target: AXUIElement?

func walk(_ element: AXUIElement, depth: Int) {
    if target != nil { return }
    let role = string(element, kAXRoleAttribute)
    let title = string(element, kAXTitleAttribute)
    if role == "AXLink" && title.contains(wanted) {
        target = element
        return
    }
    guard depth < 24 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
        if target != nil { return }
    }
}

walk(root, depth: 0)

guard let target else {
    print("Ссылка '\(wanted)' не найдена")
    exit(1)
}

let error = AXUIElementPerformAction(target, kAXPressAction as CFString)
print("AXPress link '\(wanted)': \(error.rawValue)")
exit(error == .success ? 0 : 1)
