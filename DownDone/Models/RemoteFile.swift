import Foundation

/// Один элемент содержимого удалённой папки, полученный через `rclone lsjson`.
struct RemoteFile: Identifiable, Decodable, Hashable, Sendable {
    let name: String
    /// Путь из `rclone lsjson` относительно просматриваемой папки.
    /// При `--max-depth 1` обычно совпадает с `name`.
    let path: String
    let size: Int64
    let mimeType: String?
    let modTime: Date?
    let isDir: Bool

    var id: String { path }

    init(
        name: String,
        path: String,
        size: Int64,
        mimeType: String?,
        modTime: Date?,
        isDir: Bool
    ) {
        self.name = name
        self.path = path
        self.size = size
        self.mimeType = mimeType
        self.modTime = modTime
        self.isDir = isDir
    }

    private enum CodingKeys: String, CodingKey {
        case name = "Name"
        case path = "Path"
        case size = "Size"
        case mimeType = "MimeType"
        case modTime = "ModTime"
        case isDir = "IsDir"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.name = name
        self.path = try container.decodeIfPresent(String.self, forKey: .path) ?? name
        self.size = try container.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        self.isDir = try container.decodeIfPresent(Bool.self, forKey: .isDir) ?? false

        if let rawDate = try container.decodeIfPresent(String.self, forKey: .modTime) {
            self.modTime = Self.parseDate(rawDate)
        } else {
            self.modTime = nil
        }
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
