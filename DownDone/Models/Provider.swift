import Foundation

struct ProviderID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var description: String { rawValue }

    static let yandexDisk = ProviderID("yandex-disk")
    static let googleDrive = ProviderID("google-drive")
    static let dropbox = ProviderID("dropbox")
    static let oneDrive = ProviderID("onedrive")
    static let iCloudDrive = ProviderID("icloud-drive")
    static let http = ProviderID("http")
    static let media = ProviderID("media")
    static let browser = ProviderID("browser")
    static let torrent = ProviderID("torrent")
    static let p2pShare = ProviderID("p2p-share")
    static let local = ProviderID("local")
}

enum ProviderKind: String, Codable, Sendable {
    case cloudStorage
    case http
    case video
    case torrent
    case social
    case p2pShare
}

struct ProviderCapabilities: OptionSet, Hashable, Sendable {
    let rawValue: Int

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    static let accountConnection = ProviderCapabilities(rawValue: 1 << 0)
    static let browseFiles = ProviderCapabilities(rawValue: 1 << 1)
    static let publicLinks = ProviderCapabilities(rawValue: 1 << 2)
    static let singleFileDownload = ProviderCapabilities(rawValue: 1 << 3)
    static let folderDownload = ProviderCapabilities(rawValue: 1 << 4)
    static let authentication = ProviderCapabilities(rawValue: 1 << 5)
    static let metadata = ProviderCapabilities(rawValue: 1 << 6)
    static let resume = ProviderCapabilities(rawValue: 1 << 7)
    static let upload = ProviderCapabilities(rawValue: 1 << 8)

    static let yandexDisk: ProviderCapabilities = [
        .accountConnection,
        .browseFiles,
        .publicLinks,
        .singleFileDownload,
        .folderDownload,
        .upload,
        .authentication,
        .metadata,
        .resume
    ]

    /// Возможности Google Drive. Этап 7B добавил публичные ссылки (файлы
    /// и Docs/Sheets/Slides-экспорт); публичные папки без OAuth не
    /// поддерживаются и показывают понятное ограничение.
    static let googleDrive: ProviderCapabilities = [
        .accountConnection,
        .browseFiles,
        .publicLinks,
        .singleFileDownload,
        .folderDownload,
        .upload,
        .authentication,
        .metadata
    ]

    /// Возможности Dropbox (этапы 7A + 7B: публичные файлы и ZIP папок).
    static let dropbox: ProviderCapabilities = [
        .accountConnection,
        .browseFiles,
        .publicLinks,
        .singleFileDownload,
        .folderDownload,
        .upload,
        .authentication,
        .metadata
    ]

    /// Возможности OneDrive (этап 7B: публичные файлы; папки — ограничение).
    static let oneDrive: ProviderCapabilities = [
        .accountConnection,
        .browseFiles,
        .publicLinks,
        .singleFileDownload,
        .folderDownload,
        .upload,
        .authentication,
        .metadata
    ]

    static let http: ProviderCapabilities = [
        .publicLinks,
        .singleFileDownload,
        .metadata,
        .resume
    ]

    static let media: ProviderCapabilities = [
        .publicLinks,
        .singleFileDownload,
        .metadata,
        .authentication
    ]

    static let torrent: ProviderCapabilities = [
        .publicLinks,
        .singleFileDownload,
        .folderDownload,
        .metadata,
        .resume
    ]

    static let p2pShare: ProviderCapabilities = [
        .publicLinks,
        .singleFileDownload,
        .folderDownload,
        .resume
    ]

    var summary: [String] {
        var items: [String] = []
        if contains(.accountConnection) { items.append(L10n.t("accounts")) }
        if contains(.browseFiles) { items.append(L10n.t("file browsing")) }
        if contains(.publicLinks) { items.append(L10n.t("public links")) }
        if contains(.singleFileDownload) { items.append(L10n.t("files")) }
        if contains(.folderDownload) { items.append(L10n.t("folders")) }
        if contains(.metadata) { items.append(L10n.t("metadata")) }
        if contains(.resume) { items.append(L10n.t("Range/resume")) }
        return items
    }
}

struct StorageProvider: Identifiable, Hashable, Sendable {
    let id: ProviderID
    private let rawDisplayName: String
    let systemImage: String
    let kind: ProviderKind
    let capabilities: ProviderCapabilities

    init(
        id: ProviderID,
        displayName: String,
        systemImage: String,
        kind: ProviderKind,
        capabilities: ProviderCapabilities
    ) {
        self.id = id
        self.rawDisplayName = displayName
        self.systemImage = systemImage
        self.kind = kind
        self.capabilities = capabilities
    }

    var displayName: String {
        switch id {
        case .yandexDisk: L10n.t("Yandex Disk")
        case .media: L10n.t("Video & Audio")
        case .p2pShare: L10n.t("Direct P2P Transfer")
        default: rawDisplayName
        }
    }
}
