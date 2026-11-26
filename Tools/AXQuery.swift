import AppKit
import ApplicationServices
import Foundation

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

print("active=\(app.isActive) hidden=\(app.isHidden) pid=\(app.processIdentifier)")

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

func actions(_ element: AXUIElement) -> [String] {
    var value: CFArray?
    guard AXUIElementCopyActionNames(element, &value) == .success,
          let names = value as? [String] else { return [] }
    return names
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

var chain: [(AXUIElement, String)] = []

func walk(_ element: AXUIElement, depth: Int) {
    let role = string(element, kAXRoleAttribute)
    let value = string(element, kAXValueAttribute)
    let desc = string(element, kAXDescriptionAttribute)

    if value.contains("Загрузки") || desc.contains("Загрузки") {
        chain.append((element, "\(role) value='\(value)' desc='\(desc)' actions=\(actions(element))"))
    }

    guard depth < 20 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
    }
}

walk(root, depth: 0)
print("Найдено совпадений: \(chain.count)")
for (index, entry) in chain.enumerated() {
    print("[\(index)] \(entry.1)")
}

if let (element, _) = chain.first(where: { $0.1.contains("AXRow") }) {
    var selectedValue: CFTypeRef?
    let selectedError = AXUIElementCopyAttributeValue(element, kAXSelectedAttribute as CFString, &selectedValue)
    print("row selected err=\(selectedError.rawValue) value=\(String(describing: selectedValue))")

    let pressError = AXUIElementPerformAction(element, kAXPressAction as CFString)
    print("AXPress on row: \(pressError.rawValue)")

    var parentValue: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentValue) == .success,
       let parent = parentValue {
        // swiftlint:disable:next force_cast
        let parentElement = parent as! AXUIElement
        print("parent role=\(string(parentElement, kAXRoleAttribute)) actions=\(actions(parentElement))")
    }
}
