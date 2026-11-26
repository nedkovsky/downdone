import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count == 5,
      let x = Double(CommandLine.arguments[1]),
      let y = Double(CommandLine.arguments[2]),
      let width = Double(CommandLine.arguments[3]),
      let height = Double(CommandLine.arguments[4]) else {
    print("usage: place-window <x> <y> <width> <height>")
    exit(1)
}

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.denbych.DownDone").first else {
    print("Приложение не запущено")
    exit(1)
}

let appElement = AXUIElementCreateApplication(app.processIdentifier)

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

guard let windows = attribute(appElement, kAXWindowsAttribute) as? [AXUIElement],
      let window = windows.first else {
    print("Окно не найдено")
    exit(1)
}

var point = CGPoint(x: x, y: y)
var size = CGSize(width: width, height: height)

if let axPoint = AXValueCreate(.cgPoint, &point) {
    let error = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, axPoint)
    print("set position: \(error.rawValue)")
}
if let axSize = AXValueCreate(.cgSize, &size) {
    let error = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, axSize)
    print("set size: \(error.rawValue)")
}

if let positionValue = attribute(window, kAXPositionAttribute) {
    // swiftlint:disable:next force_cast
    var position = CGPoint.zero
    if AXValueGetValue(positionValue as! AXValue, .cgPoint, &position) {
        print("position=\(position)")
    }
}
if let sizeValue = attribute(window, kAXSizeAttribute) {
    // swiftlint:disable:next force_cast
    var windowSize = CGSize.zero
    if AXValueGetValue(sizeValue as! AXValue, .cgSize, &windowSize) {
        print("size=\(windowSize)")
    }
}
