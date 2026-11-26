import CoreGraphics
import Foundation

let owner = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "DownDone"
let listAll = CommandLine.arguments.contains("--all")

guard let windowList = CGWindowListCopyWindowInfo(
    listAll ? [.optionAll, .excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements],
    kCGNullWindowID
) as? [[String: Any]] else {
    print("Не удалось получить список окон")
    exit(1)
}

print("Всего окон в списке: \(windowList.count)")

var found = false
for window in windowList {
    guard let windowOwner = window[kCGWindowOwnerName as String] as? String else { continue }
    let layer = window[kCGWindowLayer as String] as? Int ?? -1
    let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let number = window[kCGWindowNumber as String] as? Int ?? -1
    let onScreen = window[kCGWindowIsOnscreen as String] as? Bool ?? false
    let name = window[kCGWindowName as String] as? String ?? "<без имени>"

    if windowOwner == owner || (listAll && layer == 0 && windowOwner != "Window Server" && windowOwner != "Dock") {
        if windowOwner == owner { found = true }
        print("owner=\(windowOwner) id=\(number) layer=\(layer) onscreen=\(onScreen) alpha=\(window[kCGWindowAlpha as String] ?? "?") name=\(name) bounds=\(bounds)")
    }
}

if !found {
    print("Окна процесса \(owner) не найдены.")
    exit(1)
}
