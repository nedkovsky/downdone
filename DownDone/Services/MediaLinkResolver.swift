import Foundation

/// Поставщик метаданных для тестов и приложения.
protocol MediaMetadataProviding: Sendable {
    func metadata(for url: URL, platform: MediaPlatform) async throws -> MediaMetadata
    /// Непрозрачный контекст авторизации для короткоживущего кеша.
    func metadataCacheContext(for platform: MediaPlatform) -> String
}

extension MediaMetadataProviding {
    func metadataCacheContext(for platform: MediaPlatform) -> String {
        "default"
    }
}

extension YTDLPService: MediaMetadataProviding {
    func metadataCacheContext(for platform: MediaPlatform) -> String {
        MediaAuthContext.context(for: platform)
    }
}

/// Resolver медиаплатформ. Регистрируется перед универсальным HTTPResolver:
/// распознанная видеоссылка никогда не должна уходить в HTTP-движок
/// (иначе вместо видео можно скачать HTML-страницу).
struct MediaLinkResolver: LinkResolver {
    let providerID: ProviderID = .media

    private let service: any MediaMetadataProviding
    private let cache: MediaMetadataCache

    init(
        service: any MediaMetadataProviding = YTDLPService(),
        cache: MediaMetadataCache = .shared
    ) {
        self.service = service
        self.cache = cache
    }

    func canResolve(_ url: URL) -> Bool {
        MediaURLPolicy.isPotentiallyAllowed(url)
    }

    func normalize(_ url: URL) throws -> URL {
        guard MediaURLPolicy.isPotentiallyAllowed(url) else {
            throw MediaError.unsupportedPlatform
        }
        // Все поддерживаемые платформы работают по HTTPS. HTTP-вход
        // повышаем до HTTPS до сетевого запроса.
        if url.scheme?.lowercased() == "http" {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.scheme = "https"
            if components?.port == 80 {
                components?.port = nil
            }
            if let upgraded = components?.url { return upgraded }
        }
        return url
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        guard let platform = MediaPlatform.detect(from: url) else {
            throw MediaError.unsupportedPlatform
        }
        let normalized = try normalize(url)
        // Контекст фиксируем до запроса: если cookies изменятся во время
        // извлечения, запись не будет переиспользована под новым контекстом.
        let authContext = service.metadataCacheContext(for: platform)
        let metadata = try await service.metadata(for: normalized, platform: platform)
        cache.store(
            metadata,
            url: metadata.webpageURL,
            platform: platform,
            authContext: authContext
        )

        // Оценка размера для карточки: лучшее видео + аудио. Это только
        // отображение; движок повторно выбирает потоки по свежим данным.
        let defaultOptions = MediaDownloadOptions()
        let selection = try? MediaFormatSelector.select(metadata: metadata, options: defaultOptions)

        var safeMetadata: [String: String] = [
            "media": "true",
            "platform": metadata.platform.rawValue,
            "platformName": metadata.platform.title
        ]
        if let author = metadata.author {
            safeMetadata["author"] = author
        }
        if let duration = metadata.duration {
            safeMetadata["duration"] = String(Int(duration.rounded()))
        }
        if let height = metadata.maxEffectiveHeight {
            safeMetadata["maxHeight"] = String(height)
        }

        return ResolvedLink(
            providerID: providerID,
            originalURL: url,
            normalizedURL: metadata.webpageURL,
            resourceType: .video,
            name: metadata.title,
            size: selection?.estimatedSize,
            metadata: safeMetadata,
            availableActions: [.download],
            payload: ["kind": "media", "platform": metadata.platform.rawValue],
            mediaMetadata: metadata
        )
    }
}
