import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count >= 6,
      let x = Double(CommandLine.arguments[2]),
      let y = Double(CommandLine.arguments[3]),
      let width = Double(CommandLine.arguments[4]),
      let height = Double(CommandLine.arguments[5]) else {
    print("usage: place-named-window <title substring> <x> <y> <width> <height>")
    exit(1)
}

let titleNeedle = CommandLine.arguments[1]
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

let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
guard let window = windows.first(where: { string($0, kAXTitleAttribute).contains(titleNeedle) }) else {
    print("Окно '\(titleNeedle)' не найдено")
    exit(1)
}

var point = CGPoint(x: x, y: y)
var size = CGSize(width: width, height: height)
if let value = AXValueCreate(.cgPoint, &point) {
    print("position: \(AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value).rawValue)")
}
if let value = AXValueCreate(.cgSize, &size) {
    print("size: \(AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value).rawValue)")
}
