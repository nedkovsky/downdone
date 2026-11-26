import AppKit
import ApplicationServices
import Foundation

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let root = AXUIElementCreateApplication(app.processIdentifier)
let needles = Array(CommandLine.arguments.dropFirst())
guard !needles.isEmpty else {
    print("usage: ax-select-rows <substring> [substring ...]")
    exit(1)
}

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

func parent(of element: AXUIElement) -> AXUIElement? {
    guard let value = attribute(element, kAXParentAttribute) else { return nil }
    return (value as! AXUIElement)
}

func rowAncestor(of element: AXUIElement) -> AXUIElement? {
    var current: AXUIElement? = element
    for _ in 0..<10 {
        guard let node = current else { return nil }
        if string(node, kAXRoleAttribute) == "AXRow" {
            return node
        }
        current = parent(of: node)
    }
    return nil
}

func outlineAncestor(of element: AXUIElement) -> AXUIElement? {
    var current: AXUIElement? = element
    for _ in 0..<12 {
        guard let node = current else { return nil }
        if string(node, kAXRoleAttribute) == "AXOutline" {
            return node
        }
        current = parent(of: node)
    }
    return nil
}

var rows: [AXUIElement] = []

func walk(_ element: AXUIElement, depth: Int) {
    let value = string(element, kAXValueAttribute)
    let description = string(element, kAXDescriptionAttribute)
    let label = value.isEmpty ? description : value

    if needles.contains(where: { label.contains($0) }), let row = rowAncestor(of: element) {
        let isNew = !rows.contains { CFEqual($0, row) }
        if isNew {
            rows.append(row)
            print("Найдено: \(label)")
        }
        return
    }

    guard depth < 18 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
    }
}

walk(root, depth: 0)

guard !rows.isEmpty else {
    print("Строки не найдены")
    exit(1)
}

if let outline = outlineAncestor(of: rows[0]) {
    let list = rows as CFArray
    let error = AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, list)
    print("AXSelectedRows: \(error.rawValue)")
}

if rows.count == 1 {
    let error = AXUIElementSetAttributeValue(rows[0], kAXSelectedAttribute as CFString, kCFBooleanTrue)
    print("AXSelected: \(error.rawValue)")
}

for row in rows {
    let selected = attribute(row, kAXSelectedAttribute) as? Bool ?? false
    let value = string(row, kAXValueAttribute)
    print("row selected=\(selected) value=\(value)")
}
