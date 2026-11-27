import Foundation

/// Поставщик метаданных для тестов и приложения.
protocol MediaMetadataProviding: Sendable {
    func metadata(for url: URL, platform: MediaPlatform) async throws -> MediaMetadata
    func analysis(for url: URL, platform: MediaPlatform, start: Int) async throws -> MediaAnalysis
    /// Непрозрачный контекст авторизации для короткоживущего кеша.
    func metadataCacheContext(for platform: MediaPlatform) -> String
}

extension MediaMetadataProviding {
    func analysis(for url: URL, platform: MediaPlatform, start: Int) async throws -> MediaAnalysis {
        .video(try await metadata(for: url, platform: platform))
    }

    func metadataCacheContext(for platform: MediaPlatform) -> String {
        "default"
    }
}

extension YTDLPService: MediaMetadataProviding {
    func analysis(for url: URL, platform: MediaPlatform, start: Int) async throws -> MediaAnalysis {
        let page = MediaCollection.listingURL(for: url)
        if platform == .tiktok, PublicPhotoPost.supports(page) {
            return try await photos(for: page)
        }
        do {
            let data = try await metadataJSON(for: page, platform: platform, collectionStart: start)
            let trace = MediaPerformanceTrace.current
            let parseStart = MediaPerformanceTrace.now()
            defer { trace?.record("metadata.parse", since: parseStart) }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MediaError.metadataInvalid }
            if let collection = MediaCollection.parse(root: root, source: page, start: start) {
                if start == 1, collection.items.isEmpty, collection.nextIndex == nil { throw MediaError.noMedia }
                return .collection(collection)
            }
            return .video(try MediaMetadataParser.parse(root: root, requestedURL: page, platform: platform))
        } catch let error as MediaError where PublicPhotoPost.supports(page) {
            switch error {
            case .noMedia, .downloadFailed, .formatUnavailable:
                return try await photos(for: page)
            default: throw error
            }
        }
    }

    private func photos(for url: URL) async throws -> MediaAnalysis {
        let post = try await PublicPhotoPost.load(url)
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.query = nil
        parts?.fragment = nil
        guard let page = parts?.url else { throw MediaError.invalidURL }
        let items = post.images.indices.map { i in
            MediaCollectionItem(pageURL: page, title: post.images.count == 1 ? post.title : "\(post.title) (\(i + 1))", photoIndex: i)
        }
        return .collection(MediaCollection(title: post.title, items: items, nextIndex: nil))
    }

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

    func collectionPage(for url: URL, start: Int) async throws -> MediaCollection {
        guard start > 0, start <= Int.max - MediaCollection.pageSize,
              let platform = MediaPlatform.detect(from: url),
              case .collection(let page) = try await service.analysis(for: normalize(url), platform: platform, start: start)
        else { throw MediaError.metadataInvalid }
        return page
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        guard let platform = MediaPlatform.detect(from: url) else {
            throw MediaError.unsupportedPlatform
        }
        let normalized = try normalize(url)
        // Контекст фиксируем до запроса: если cookies изменятся во время
        // извлечения, запись не будет переиспользована под новым контекстом.
        let authContext = service.metadataCacheContext(for: platform)
        let metadata: MediaMetadata
        switch try await service.analysis(for: normalized, platform: platform, start: 1) {
        case .video(let value):
            metadata = value
        case .collection(let collection):
            return ResolvedLink(providerID: .media, originalURL: url, normalizedURL: normalized,
                                resourceType: .playlist, name: collection.title, size: nil,
                                availableActions: [.download], mediaCollection: collection)
        }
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
