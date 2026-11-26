import AppKit
import ApplicationServices
import Foundation

// Выводит все текстовые элементы приложения (Accessibility).
// Использование: axdump [фильтр-подстрока]

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let filter = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""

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

var results: [String] = []

func walk(_ element: AXUIElement, depth: Int) {
    let role = string(element, kAXRoleAttribute)
    let title = string(element, kAXTitleAttribute)
    let value = string(element, kAXValueAttribute)
    let desc = string(element, kAXDescriptionAttribute)
    let identifier = string(element, kAXIdentifierAttribute)

    let hasText = !title.isEmpty || !value.isEmpty || !desc.isEmpty
    if hasText {
        let line = "[depth \(depth)] role=\(role) title='\(title)' value='\(value.prefix(120))' desc='\(desc)' id='\(identifier)'"
        if filter.isEmpty || line.lowercased().contains(filter.lowercased()) {
            results.append(line)
        }
    }

    guard depth < 24 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
    }
}

walk(root, depth: 0)
print("Элементов с текстом: \(results.count)")
for line in results {
    print(line)
}
