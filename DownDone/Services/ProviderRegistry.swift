import Foundation

/// Реестр провайдеров и их адаптеров. AppModel не содержит switch по сервисам.
@MainActor
final class ProviderRegistry {
    typealias BrowserAdapterFactory = @MainActor () -> any StorageBrowserAdapter

    static let shared = ProviderRegistry()

    private var providersByID: [ProviderID: StorageProvider] = [:]
    private var builtInIDs: Set<ProviderID> = []
    private var resolvers: [ProviderID: any LinkResolver] = [:]
    private var resolverOrder: [ProviderID] = []
    private var browserFactories: [ProviderID: BrowserAdapterFactory] = [:]

    init(registerBuiltIns: Bool = true) {
        if registerBuiltIns {
            register(
                provider: Self.yandexDiskProvider,
                resolver: YandexLinkResolver()
            )
            // Этап 7B: специализированные публичные resolver'ы регистрируются
            // ДО универсального HTTPResolver, чтобы облачные ссылки не
            // проваливались в общую HTTP-ветку (иначе вместо файла можно
            // скачать HTML-страницу ошибки провайдера).
            register(provider: Self.googleDriveProvider, resolver: GoogleDrivePublicResolver())
            register(provider: Self.dropboxProvider, resolver: DropboxPublicResolver())
            register(provider: Self.oneDriveProvider, resolver: OneDrivePublicResolver())
            register(provider: Self.iCloudDriveProvider, resolver: nil)
            // Этап 9A: медиаплатформы распознаются до универсального HTTP,
            // чтобы видеоссылка не скачивалась как HTML-страница.
            register(provider: Self.mediaProvider, resolver: MediaLinkResolver())
            // Этап 11C: одноразовые P2P-ссылки DownDone распознаются ДО HTTPResolver,
            // чтобы ссылка не скачивалась как HTML-страница и не делала лишних HTTP-запросов.
            register(provider: Self.p2pShareProvider, resolver: P2PShareLinkResolver())
            register(
                provider: Self.httpProvider,
                resolver: HTTPResolver()
            )
            // BitTorrent не проходит через HTTPResolver/WebKit/yt-dlp:
            // magnet и .torrent обрабатываются отдельным Torrent-путём.
            register(provider: Self.torrentProvider, resolver: nil)
            builtInIDs = Set(providersByID.keys)
        }
    }

    static var yandexDiskProvider: StorageProvider {
        StorageProvider(
            id: .yandexDisk,
            displayName: L10n.t("Yandex Disk"),
            systemImage: "cloud.fill",
            kind: .cloudStorage,
            capabilities: .yandexDisk
        )
    }

    static var iCloudDriveProvider: StorageProvider {
        StorageProvider(
            id: .iCloudDrive,
            displayName: "iCloud Drive",
            systemImage: "icloud",
            kind: .cloudStorage,
            capabilities: [.accountConnection, .browseFiles, .singleFileDownload, .folderDownload, .upload, .metadata]
        )
    }

    static var googleDriveProvider: StorageProvider {
        StorageProvider(
            id: .googleDrive,
            displayName: "Google Drive",
            systemImage: "cloud",
            kind: .cloudStorage,
            capabilities: .googleDrive
        )
    }

    static var dropboxProvider: StorageProvider {
        StorageProvider(
            id: .dropbox,
            displayName: "Dropbox",
            systemImage: "shippingbox",
            kind: .cloudStorage,
            capabilities: .dropbox
        )
    }

    static var oneDriveProvider: StorageProvider {
        StorageProvider(
            id: .oneDrive,
            displayName: "OneDrive",
            systemImage: "cloud.sun",
            kind: .cloudStorage,
            capabilities: .oneDrive
        )
    }

    static var mediaProvider: StorageProvider {
        StorageProvider(
            id: .media,
            displayName: L10n.t("Video & Audio"),
            systemImage: "play.rectangle",
            kind: .video,
            capabilities: .media
        )
    }

    static var httpProvider: StorageProvider {
        StorageProvider(
            id: .http,
            displayName: "HTTP/HTTPS",
            systemImage: "globe",
            kind: .http,
            capabilities: .http
        )
    }

    static var torrentProvider: StorageProvider {
        StorageProvider(
            id: .torrent,
            displayName: "BitTorrent",
            systemImage: "point.3.connected.trianglepath.dotted",
            kind: .torrent,
            capabilities: .torrent
        )
    }

    static var p2pShareProvider: StorageProvider {
        StorageProvider(
            id: .p2pShare,
            displayName: L10n.t("Direct P2P Transfer"),
            systemImage: "arrow.left.arrow.right.circle",
            kind: .p2pShare,
            capabilities: .p2pShare
        )
    }

    var allProviders: [StorageProvider] {
        providersByID.values.map(localizedProvider).sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func register(provider: StorageProvider, resolver: (any LinkResolver)?) {
        providersByID[provider.id] = provider
        if builtInIDs.contains(provider.id),
           Self.builtInProvider(for: provider.id)?.displayName != provider.displayName {
            builtInIDs.remove(provider.id)
        }
        if let resolver {
            if resolvers[provider.id] == nil {
                resolverOrder.append(provider.id)
            }
            resolvers[provider.id] = resolver
        }
    }

    func registerBrowserAdapter(
        for providerID: ProviderID,
        factory: @escaping BrowserAdapterFactory
    ) {
        browserFactories[providerID] = factory
    }

    func provider(for id: ProviderID) -> StorageProvider? {
        providersByID[id].map(localizedProvider)
    }

    private func localizedProvider(_ stored: StorageProvider) -> StorageProvider {
        guard builtInIDs.contains(stored.id),
              let fresh = Self.builtInProvider(for: stored.id) else {
            return stored
        }
        return fresh
    }

    private static func builtInProvider(for id: ProviderID) -> StorageProvider? {
        switch id {
        case .yandexDisk: yandexDiskProvider
        case .googleDrive: googleDriveProvider
        case .dropbox: dropboxProvider
        case .oneDrive: oneDriveProvider
        case .media: mediaProvider
        case .http: httpProvider
        case .torrent: torrentProvider
        case .p2pShare: p2pShareProvider
        default: nil
        }
    }

    func resolver(for url: URL) -> (any LinkResolver)? {
        for providerID in resolverOrder {
            if let resolver = resolvers[providerID], resolver.canResolve(url) {
                return resolver
            }
        }
        return nil
    }

    func provider(for url: URL) -> StorageProvider? {
        guard let resolver = resolver(for: url) else { return nil }
        return provider(for: resolver.providerID)
    }

    func resolve(_ url: URL) async throws -> ResolvedLink? {
        guard let resolver = resolver(for: url) else { return nil }
        return try await resolver.resolve(url)
    }

    func browserAdapter(for providerID: ProviderID) -> (any StorageBrowserAdapter)? {
        guard let factory = browserFactories[providerID] else { return nil }
        return factory()
    }
}
