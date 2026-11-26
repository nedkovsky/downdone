import AppKit
import Foundation

enum PasteboardTool {
    static func save(to url: URL) throws {
        let pasteboard = NSPasteboard.general
        var items: [[String: Data]] = []

        for item in pasteboard.pasteboardItems ?? [] {
            var payload: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    payload[type.rawValue] = data
                }
            }
            if !payload.isEmpty {
                items.append(payload)
            }
        }

        let data = try JSONEncoder().encode(items)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func setString(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    static func restore(from url: URL) throws {
        let data = try Data(contentsOf: url)
        let payload = try JSONDecoder().decode([[String: Data]].self, from: data)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let items: [NSPasteboardItem] = payload.map { entry in
            let item = NSPasteboardItem()
            for (type, value) in entry {
                item.setData(value, forType: NSPasteboard.PasteboardType(type))
            }
            return item
        }
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    fputs("usage: pasteboard save <file> | set <text> | restore <file>\n", stderr)
    exit(1)
}

do {
    switch arguments[1] {
    case "save":
        guard arguments.count >= 3 else { exit(1) }
        try PasteboardTool.save(to: URL(fileURLWithPath: arguments[2]))
    case "set":
        guard arguments.count >= 3 else { exit(1) }
        PasteboardTool.setString(arguments[2])
    case "restore":
        guard arguments.count >= 3 else { exit(1) }
        try PasteboardTool.restore(from: URL(fileURLWithPath: arguments[2]))
    default:
        exit(1)
    }
} catch {
    fputs("pasteboard error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
