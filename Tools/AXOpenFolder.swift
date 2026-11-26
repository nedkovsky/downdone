import AppKit
import ApplicationServices
import Foundation

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let root = AXUIElementCreateApplication(app.processIdentifier)
let match = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Папка "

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

func actionNames(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success,
          let list = names as? [String] else { return [] }
    return list
}

var target: AXUIElement?
var targetLabel = ""

func walk(_ element: AXUIElement, depth: Int) {
    if target != nil { return }
    let value = string(element, kAXValueAttribute)
    let description = string(element, kAXDescriptionAttribute)
    let label = value.isEmpty ? description : value

    if label.contains(match) {
        target = element
        targetLabel = label
        return
    }

    guard depth < 20 else { return }
    for child in children(element) {
        walk(child, depth: depth + 1)
        if target != nil { return }
    }
}

walk(root, depth: 0)

guard let target else {
    print("Элемент с '\(match)' не найден")
    exit(1)
}

let actions = actionNames(target)
print("Элемент: \(targetLabel)")
print("Действия: \(actions.map { $0.replacingOccurrences(of: "\n", with: "\\n") })")

let candidates = actions.filter { $0 != "AXShowMenu" && $0 != "AXShowDefaultUI" && $0 != "AXShowAlternateUI" }
guard let action = candidates.first else {
    print("Нет доступного действия для открытия")
    exit(1)
}

let error = AXUIElementPerformAction(target, action as CFString)
print("Выполнено действие '\(action.replacingOccurrences(of: "\n", with: "\\n"))': \(error.rawValue)")
exit(error == .success ? 0 : 1)
