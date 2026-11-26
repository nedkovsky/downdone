import Foundation

enum StorageResourceType: String, Codable, Hashable, Sendable {
    case file
    case folder
    case video
    case playlist
    case torrent
    case unknown
}

/// Универсальная модель файла/папки для файлового браузера.
/// Не зависит от формата RemoteFile или rclone lsjson.
struct StorageItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let parentPath: String
    let type: StorageResourceType
    let size: Int64?
    let modified: Date?
    let providerID: ProviderID
    let connectionID: UUID
    let accountID: String
    let remoteName: String
    let mimeType: String?
    let engineID: DownloadEngineKind

    var isDirectory: Bool { type == .folder }

    init(
        id: String,
        name: String,
        path: String,
        parentPath: String,
        type: StorageResourceType,
        size: Int64?,
        modified: Date?,
        providerID: ProviderID,
        connectionID: UUID,
        accountID: String,
        remoteName: String,
        mimeType: String? = nil,
        engineID: DownloadEngineKind = .rclone
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.parentPath = parentPath
        self.type = type
        self.size = size
        self.modified = modified
        self.providerID = providerID
        self.connectionID = connectionID
        self.accountID = accountID
        self.remoteName = remoteName
        self.mimeType = mimeType
        self.engineID = engineID
    }
}
