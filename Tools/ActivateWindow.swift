import AppKit
import ApplicationServices
import Foundation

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

func setPoint(_ element: AXUIElement, _ name: String, _ point: CGPoint) {
    var value = point
    guard let axValue = AXValueCreate(.cgPoint, &value) else { return }
    let error = AXUIElementSetAttributeValue(element, name as CFString, axValue)
    print("set \(name) -> \(error.rawValue)")
}

func setSize(_ element: AXUIElement, _ name: String, _ size: CGSize) {
    var value = size
    guard let axValue = AXValueCreate(.cgSize, &value) else { return }
    let error = AXUIElementSetAttributeValue(element, name as CFString, axValue)
    print("set \(name) -> \(error.rawValue)")
}

setPoint(window, kAXPositionAttribute, CGPoint(x: 140, y: 120))
setSize(window, kAXSizeAttribute, CGSize(width: 1120, height: 720))

let raiseError = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
print("raise -> \(raiseError.rawValue)")

let frontError = AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
print("AXFrontmost -> \(frontError.rawValue)")

app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
usleep(800_000)
print("isActive=\(app.isActive)")
