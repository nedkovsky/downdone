import Foundation

enum LinkResourceType: String, Codable, Hashable, Sendable {
    case file
    case folder
    case video
    case playlist
    case torrent
    case webPage
    case unknown
}

struct LinkAvailableActions: OptionSet, Hashable, Sendable {
    let rawValue: Int

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    static let browse = LinkAvailableActions(rawValue: 1 << 0)
    static let download = LinkAvailableActions(rawValue: 1 << 1)
}

/// Результат анализа ссылки провайдером.
/// Не содержит OAuth-токенов и временных URL скачивания.
struct ResolvedLink: Hashable, Sendable {
    let providerID: ProviderID
    let originalURL: URL
    let normalizedURL: URL
    let resourceType: LinkResourceType
    let name: String
    let size: Int64?
    let metadata: [String: String]
    let availableActions: LinkAvailableActions
    let payload: [String: String]
    /// Полные метаданные медиа для интерфейса. Не сохраняются в историю;
    /// содержат только безопасные поля (без CDN-URL и cookies).
    let mediaMetadata: MediaMetadata?

    init(
        providerID: ProviderID,
        originalURL: URL,
        normalizedURL: URL,
        resourceType: LinkResourceType,
        name: String,
        size: Int64?,
        metadata: [String: String] = [:],
        availableActions: LinkAvailableActions,
        payload: [String: String] = [:],
        mediaMetadata: MediaMetadata? = nil
    ) {
        self.providerID = providerID
        self.originalURL = originalURL
        self.normalizedURL = normalizedURL
        self.resourceType = resourceType
        self.name = name
        self.size = size
        self.metadata = metadata
        self.availableActions = availableActions
        self.payload = payload
        self.mediaMetadata = mediaMetadata
    }
}
