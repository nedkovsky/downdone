import Foundation

struct PublicResource: Decodable, Sendable {
    let name: String
    let path: String
    let type: String
    let size: Int64?
    let mimeType: String?
    let modified: Date?
    let publicKey: String?
    let publicURL: String?
    let md5: String?
    let sha256: String?
    let embedded: PublicResourceEmbedded?

    var isDirectory: Bool { type == "dir" }

    var entry: PublicLinkEntry {
        PublicLinkEntry(
            name: name,
            apiPath: path,
            isDirectory: isDirectory,
            size: size,
            mimeType: mimeType,
            modified: modified,
            md5: md5,
            sha256: sha256
        )
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case path
        case type
        case size
        case mimeType = "mime_type"
        case modified
        case publicKey = "public_key"
        case publicURL = "public_url"
        case md5
        case sha256
        case embedded = "_embedded"
    }

    init(
        name: String,
        path: String,
        type: String,
        size: Int64?,
        mimeType: String?,
        modified: Date?,
        publicKey: String?,
        publicURL: String?,
        embedded: PublicResourceEmbedded?,
        md5: String? = nil,
        sha256: String? = nil
    ) {
        self.name = name
        self.path = path
        self.type = type
        self.size = size
        self.mimeType = mimeType
        self.modified = modified
        self.publicKey = publicKey
        self.publicURL = publicURL
        self.embedded = embedded
        self.md5 = md5
        self.sha256 = sha256
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? "/"
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "file"
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey)
        publicURL = try container.decodeIfPresent(String.self, forKey: .publicURL)
        md5 = try container.decodeIfPresent(String.self, forKey: .md5).flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? nil : trimmed
        }
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256).flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? nil : trimmed
        }
        embedded = try container.decodeIfPresent(PublicResourceEmbedded.self, forKey: .embedded)
        modified = try container.decodeIfPresent(String.self, forKey: .modified)
            .flatMap(PublicDateParser.parse)
    }
}

struct PublicResourceEmbedded: Decodable, Sendable {
    let items: [PublicResource]?
    let total: Int?
    let limit: Int?
    let offset: Int?
    let path: String?

    init(items: [PublicResource]?, total: Int?, limit: Int?, offset: Int?, path: String?) {
        self.items = items
        self.total = total
        self.limit = limit
        self.offset = offset
        self.path = path
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decodeIfPresent([PublicResource].self, forKey: .items)
        total = try container.decodeIfPresent(Int.self, forKey: .total)
        limit = try container.decodeIfPresent(Int.self, forKey: .limit)
        offset = try container.decodeIfPresent(Int.self, forKey: .offset)
        path = try container.decodeIfPresent(String.self, forKey: .path)
    }

    private enum CodingKeys: String, CodingKey {
        case items, total, limit, offset, path
    }
}

struct PublicLinkEntry: Identifiable, Hashable, Sendable {
    let name: String
    let apiPath: String
    let isDirectory: Bool
    let size: Int64?
    let mimeType: String?
    let modified: Date?
    let md5: String?
    let sha256: String?

    init(
        name: String,
        apiPath: String,
        isDirectory: Bool,
        size: Int64?,
        mimeType: String?,
        modified: Date?,
        md5: String? = nil,
        sha256: String? = nil
    ) {
        self.name = name
        self.apiPath = apiPath
        self.isDirectory = isDirectory
        self.size = size
        self.mimeType = mimeType
        self.modified = modified
        self.md5 = md5
        self.sha256 = sha256
    }

    var id: String { apiPath }

    var displaySize: String {
        if isDirectory { return L10n.t("Folder") }
        guard let size else { return L10n.t("Size unknown") }
        return FileSizeFormatter.string(for: size)
    }
}

enum PublicDateParser {
    static func parse(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
