import AppKit
import ApplicationServices
import Foundation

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

var fields: [AXUIElement] = []

func walk(_ element: AXUIElement, depth: Int) {
    let role = string(element, kAXRoleAttribute)
    let subrole = string(element, kAXSubroleAttribute)
    if role == "AXTextField" || role == "AXSecureTextField" || subrole == "AXSecureTextField" {
        fields.append(element)
    }

    guard depth < 22 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
    }
}

walk(root, depth: 0)

print("Найдено текстовых полей: \(fields.count)")
for (index, field) in fields.enumerated() {
    let role = string(field, kAXRoleAttribute)
    let subrole = string(field, kAXSubroleAttribute)
    let description = string(field, kAXDescriptionAttribute)
    let value = string(field, kAXValueAttribute)
    var settable = DarwinBoolean(false)
    AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable)
    let focused = attribute(field, kAXFocusedAttribute) as? Bool ?? false
    print("[\(index)] role=\(role) subrole=\(subrole) desc='\(description)' valueLength=\(value.count) settable=\(settable.boolValue) focused=\(focused)")
}

if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "set" {
    guard let index = Int(CommandLine.arguments[2]), fields.indices.contains(index) else {
        print("Неверный индекс поля")
        exit(1)
    }
    let newValue = CommandLine.arguments[3]
    let field = fields[index]
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let error = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, newValue as CFString)
    print("set field \(index): \(error.rawValue)")

    var actionNames: CFArray?
    var confirmError: AXError = .actionUnsupported
    if AXUIElementCopyActionNames(field, &actionNames) == .success,
       let names = actionNames as? [String],
       names.contains(kAXConfirmAction as String) {
        confirmError = AXUIElementPerformAction(field, kAXConfirmAction as CFString)
    }
    print("confirm: \(confirmError.rawValue)")

    let readBack = string(field, kAXValueAttribute)
    print("readBackLength=\(readBack.count)")
    exit(error == .success ? 0 : 1)
}
