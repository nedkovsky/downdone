import AppKit
import ApplicationServices
import Foundation

// Устанавливает текст в первое пустое текстовое поле главного окна DownDone
// (Accessibility; синтетический ввод не используется).
// Использование: ax-set-textfield <текст>

guard CommandLine.arguments.count > 1 else {
    print("usage: ax-set-textfield <text>")
    exit(1)
}

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let target = CommandLine.arguments[1]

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

var targetField: AXUIElement?

func walk(_ element: AXUIElement, depth: Int) {
    if targetField != nil { return }
    let role = string(element, kAXRoleAttribute)
    if role == "AXTextField" || role == "AXComboBox" {
        let value = string(element, kAXValueAttribute)
        if value.isEmpty {
            targetField = element
            return
        }
    }
    guard depth < 24 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
        if targetField != nil { return }
    }
}

walk(root, depth: 0)

guard let field = targetField else {
    print("Пустое текстовое поле не найдено")
    exit(1)
}

let error = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, target as CFTypeRef)
print("AXSet value: \(error.rawValue)")
exit(error == .success ? 0 : 1)
