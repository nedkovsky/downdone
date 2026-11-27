import Foundation

// MARK: - Платформы

/// Медиаплатформы, для которых DownDone запускает встроенный yt-dlp.
/// Список намеренно закрытый: произвольные HTTP-ссылки и неизвестные сайты
/// не передаются сетевому движку (этап 9A, аудит безопасности).
enum MediaPlatform: String, Codable, CaseIterable, Sendable {
    case youtube
    case youtubeShorts
    case instagram
    case tiktok
    case x
    case facebook
    case vimeo
    case vk
    case rutube
    case ok
    case pinterest

    var title: String {
        switch self {
        case .youtube: "YouTube"
        case .youtubeShorts: "YouTube Shorts"
        case .instagram: "Instagram"
        case .tiktok: "TikTok"
        case .x: "X / Twitter"
        case .facebook: "Facebook"
        case .vimeo: "Vimeo"
        case .vk: "VK"
        case .rutube: "Rutube"
        case .ok: L10n.t("Odnoklassniki")
        case .pinterest: "Pinterest"
        }
    }

    var systemImage: String {
        switch self {
        case .youtube, .youtubeShorts: "play.rectangle.fill"
        case .instagram: "camera.circle"
        case .tiktok: "music.note"
        case .x: "bird"
        case .facebook: "f.circle"
        case .vimeo: "v.circle"
        case .vk: "network"
        case .rutube: "play.square"
        case .ok: "person.2.circle"
        case .pinterest: "pin.circle"
        }
    }

    /// Хосты платформы. Совпадение — точное имя или поддомен.
    static func detect(from url: URL) -> MediaPlatform? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let path = url.path.lowercased()

        if host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") {
            return path.hasPrefix("/shorts/") ? .youtubeShorts : .youtube
        }
        if host == "instagram.com" || host.hasSuffix(".instagram.com") { return .instagram }
        if host == "tiktok.com" || host.hasSuffix(".tiktok.com") { return .tiktok }
        if host == "x.com" || host.hasSuffix(".x.com")
            || host == "twitter.com" || host.hasSuffix(".twitter.com") {
            return .x
        }
        if host == "fb.watch" || host == "fb.com" || host.hasSuffix(".fb.com")
            || host == "facebook.com" || host.hasSuffix(".facebook.com") {
            return .facebook
        }
        if host == "vimeo.com" || host.hasSuffix(".vimeo.com") { return .vimeo }
        if host == "vk.com" || host.hasSuffix(".vk.com")
            || host == "vk.ru" || host.hasSuffix(".vk.ru")
            || host == "vkvideo.ru" || host.hasSuffix(".vkvideo.ru") {
            return .vk
        }
        if host == "rutube.ru" || host.hasSuffix(".rutube.ru") { return .rutube }
        if host == "ok.ru" || host.hasSuffix(".ok.ru") { return .ok }
        if host == "pin.it" || host == "pinterest.com" || host.hasSuffix(".pinterest.com") {
            return .pinterest
        }
        return nil
    }

    static func platform(forExtractor key: String?) -> MediaPlatform? {
        guard let key = key?.lowercased() else { return nil }
        if key.hasPrefix("youtube") { return key.contains("short") ? .youtubeShorts : .youtube }
        if key.hasPrefix("instagram") { return .instagram }
        if key.hasPrefix("tiktok") { return .tiktok }
        if key.hasPrefix("twitter") { return .x }
        if key.hasPrefix("facebook") { return .facebook }
        if key.hasPrefix("vimeo") { return .vimeo }
        if key.hasPrefix("vk") || key.contains("vkvideo") { return .vk }
        if key.hasPrefix("rutube") { return .rutube }
        if key.hasPrefix("ok.ru") || key.hasPrefix("odnoklassniki") { return .ok }
        if key.hasPrefix("pinterest") { return .pinterest }
        return nil
    }
}

// MARK: - Форматы

/// Наличие дорожки в формате yt-dlp. `unknown` — extractor не сообщил ни
/// кодека, ни типа контейнера; это не подтверждённое отсутствие дорожки.
enum MediaTrackState: String, Hashable, Sendable {
    case present
    case absent
    case unknown
}

struct MediaTrackPresence: Hashable, Sendable {
    let video: MediaTrackState
    let audio: MediaTrackState
}

/// Один поток, описанный yt-dlp. Временные CDN-URL и заголовки сюда
/// намеренно не попадают: модель живёт в памяти и не сохраняется в историю.
struct MediaFormat: Hashable, Sendable {
    let formatID: String
    let ext: String
    let width: Int?
    let height: Int?
    let fps: Double?
    /// Нормализованный кодек: h264, hevc, av1, vp9, vp8, aac, opus, mp3, vorbis…
    let videoCodec: String?
    let audioCodec: String?
    let totalBitrate: Double?
    let audioBitrate: Double?
    let fileSize: Int64?
    let fileSizeApprox: Int64?
    let formatNote: String?
    let language: String?
    let hasDRM: Bool
    /// nil для старых фикстур: наличие выводится из непустых кодеков.
    var trackPresence: MediaTrackPresence? = nil
    var isHLS = false

    var videoState: MediaTrackState {
        trackPresence?.video ?? (videoCodec == nil ? .absent : .present)
    }

    var audioState: MediaTrackState {
        trackPresence?.audio ?? (audioCodec == nil ? .absent : .present)
    }

    var hasVideo: Bool { videoState == .present }
    var hasAudio: Bool { audioState == .present }
    var mayHaveVideo: Bool { videoState != .absent }
    var mayHaveAudio: Bool { audioState != .absent }

    /// Видео подтверждено, но разрешение или кодек неизвестны.
    var hasIncompleteVideoDetails: Bool {
        hasVideo && (videoCodec == nil || effectiveHeight == nil)
    }

    /// Эквивалент разрешения: для вертикального видео 1080×1920 это 1080p,
    /// а не 1920p. Для landscape совпадает с высотой.
    var effectiveHeight: Int? {
        switch (width, height) {
        case let (width?, height?): return max(1, min(width, height))
        case let (nil, height?): return max(1, height)
        case let (width?, nil): return max(1, width)
        default: return nil
        }
    }

    var sizeOrEstimate: Int64? {
        if let fileSize, fileSize > 0 { return fileSize }
        if let fileSizeApprox, fileSizeApprox > 0 { return fileSizeApprox }
        return nil
    }

    var hasExactSize: Bool { (fileSize ?? 0) > 0 }

    var isPortrait: Bool {
        guard let width, let height else { return false }
        return height > width
    }

    var resolutionLabel: String? {
        guard let width, let height else { return nil }
        return "\(width)×\(height)"
    }
}

/// Вариант качества, построенный из реальных потоков (без выдуманных
/// разрешений). `height == nil` — «Максимальное».
struct MediaQualityOption: Identifiable, Hashable, Sendable {
    let height: Int?
    let fps: Double?
    let estimatedSize: Int64?
    let sizeIsApproximate: Bool
    /// false — extractor не дал разрешения/кодека; ярлык «Максимальное
    /// доступное» без выдуманного p.
    var technicalDetailsKnown: Bool = true

    var id: String { height.map(String.init) ?? "best" }

    var title: String {
        var parts: [String] = [
            technicalDetailsKnown
                ? (height.map { "\($0)p" } ?? L10n.t("Maximum"))
                : L10n.t("Maximum available")
        ]
        if technicalDetailsKnown, let fps {
            parts.append("\(Int(fps.rounded())) fps")
        }
        if let estimatedSize {
            parts.append((sizeIsApproximate ? "≈ " : "") + FileSizeFormatter.string(for: estimatedSize))
        } else if !technicalDetailsKnown {
            parts.append(L10n.t("size unknown"))
        }
        return parts.joined(separator: " · ")
    }

    var shortTitle: String {
        technicalDetailsKnown
            ? (height.map { "\($0)p" } ?? L10n.t("Maximum"))
            : L10n.t("Maximum available")
    }
}

// MARK: - Метаданные

struct MediaMetadata: Sendable, Hashable {
    let platform: MediaPlatform
    let title: String
    let author: String?
    let duration: Double?
    let thumbnailURL: URL?
    let webpageURL: URL
    let extractorKey: String?
    var formats: [MediaFormat]
    var isLive = false
    var subtitleLanguages: [String] = []

    var audioLanguages: [String] {
        Set(audioFormats.compactMap(\.language).filter(MediaLanguage.isValid)).sorted()
    }

    func selectingAudioLanguage(_ language: String?) -> Self {
        guard let language else { return self }
        var result = self
        let separateAudio = audioOnlyFormats.contains { $0.language == language }
        result.formats = formats.filter { format in
            (format.hasAudio && format.language == language) || (separateAudio && format.audioState == .absent)
        }
        return result
    }

    /// Уникальные реально доступные разрешения (только видео).
    var videoFormats: [MediaFormat] {
        formats.filter { $0.hasVideo && !$0.hasDRM }
    }

    var audioFormats: [MediaFormat] {
        formats.filter { $0.hasAudio && !$0.hasDRM }
    }

    var audioOnlyFormats: [MediaFormat] {
        formats.filter { $0.hasAudio && !$0.hasVideo && !$0.hasDRM }
    }

    var maxEffectiveHeight: Int? {
        videoFormats.compactMap(\.effectiveHeight).max()
    }

    /// Видео подтверждено, но разрешение/кодек не заявлены (например,
    /// Facebook sd/hd). Такие форматы не смешиваются с обычными качествами.
    var hasIncompleteVideoDetails: Bool {
        !videoFormats.isEmpty && videoFormats.allSatisfy(\.hasIncompleteVideoDetails)
    }

    /// Качества от большего к меньшему. «Максимальное» показывается первым.
    /// Если подтверждённых разрешений нет, но видео существует — одно
    /// ограниченное «Максимальное доступное» без выдуманного p.
    func videoQualityOptions(options: MediaDownloadOptions? = nil) -> [MediaQualityOption] {
        let metadata = selectingAudioLanguage(options?.audioLanguage)
        let heights = Set(metadata.videoFormats.compactMap(\.effectiveHeight))
            .sorted(by: >)

        if heights.isEmpty {
            guard let best = metadata.videoFormats.max(by: { lhs, rhs in
                let left = (lhs.fileSize ?? lhs.fileSizeApprox ?? 0, lhs.totalBitrate ?? 0)
                let right = (rhs.fileSize ?? rhs.fileSizeApprox ?? 0, rhs.totalBitrate ?? 0)
                return left < right
            }) else {
                return []
            }
            return [
                MediaQualityOption(
                    height: nil,
                    fps: nil,
                    estimatedSize: best.sizeOrEstimate,
                    sizeIsApproximate: !best.hasExactSize,
                    technicalDetailsKnown: false
                )
            ]
        }

        var result: [MediaQualityOption] = []
        if let best = heights.first {
            result.append(metadata.makeQuality(height: nil, sourceHeight: best, options: options))
        }
        for height in heights {
            result.append(metadata.makeQuality(height: height, sourceHeight: height, options: options))
        }
        return result
    }

    private func makeQuality(
        height: Int?,
        sourceHeight: Int,
        options: MediaDownloadOptions?
    ) -> MediaQualityOption {
        let candidates = videoFormats.filter { $0.effectiveHeight == sourceHeight }
        let best = candidates.max { lhs, rhs in
            score(lhs, container: options?.container ?? .auto)
                < score(rhs, container: options?.container ?? .auto)
        }
        let fps = candidates.compactMap(\.fps).max()

        let audio: MediaFormat? = {
            if let options, options.mode == .audio {
                return bestAudioFormat(for: options)
            }
            return nil
        }()

        var size: Int64?
        var approximate = false
        if let best, let own = best.sizeOrEstimate {
            size = own
            approximate = !best.hasExactSize
        } else {
            approximate = true
        }

        // Если выбранный видеопоток уже содержит аудио, второй поток не
        // прибавляется: иначе оценка размера завышается.
        if best?.hasAudio == true {
            // Размер уже включает аудиодорожку.
        } else if let audio, let audioSize = audio.sizeOrEstimate {
            size = (size ?? 0) + audioSize
            approximate = approximate || !audio.hasExactSize
        } else if options?.mode != .audio {
            if let audioSize = bestAudioFormat(for: options ?? MediaDownloadOptions())?.sizeOrEstimate {
                size = (size ?? 0) + audioSize
            } else {
                approximate = true
            }
        }

        return MediaQualityOption(
            height: height,
            fps: fps,
            estimatedSize: size,
            sizeIsApproximate: approximate
        )
    }

    /// Лучший аудиопоток для режима «Аудио» с учётом формата.
    func bestAudioFormat(for options: MediaDownloadOptions) -> MediaFormat? {
        let pool = audioOnlyFormats.isEmpty ? audioFormats : audioOnlyFormats
        guard !pool.isEmpty else { return nil }

        let sorted = pool.sorted { lhs, rhs in
            let lhsScore = audioScore(lhs, options: options)
            let rhsScore = audioScore(rhs, options: options)
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return (lhs.audioBitrate ?? lhs.totalBitrate ?? 0) > (rhs.audioBitrate ?? rhs.totalBitrate ?? 0)
        }
        return sorted.first
    }

    private func audioScore(_ format: MediaFormat, options: MediaDownloadOptions) -> Int {
        var score = 0
        switch options.audioFormat {
        case .original, .mp3, .wav:
            break
        case .m4a:
            if format.audioCodec == "aac" || format.ext == "m4a" { score += 100 }
        case .flac:
            if format.audioCodec == "flac" { score += 100 }
        }
        if format.hasAudio { score += 1 }
        return score
    }

    func score(_ format: MediaFormat, container: MediaContainer) -> Int {
        var score = 0
        if let height = format.effectiveHeight { score += height * 100 }
        if let fps = format.fps { score += Int(fps.rounded()) }
        if let tbr = format.totalBitrate { score += Int(tbr) / 100 }
        switch container {
        case .auto:
            if ["h264", "hevc"].contains(format.videoCodec ?? "") { score += 150 }
            if ["aac"].contains(format.audioCodec ?? "") { score += 100 }
        case .mp4:
            if ["h264", "hevc", "av1", "vp9"].contains(format.videoCodec ?? "") { score += 500 }
            if format.audioCodec == "aac" { score += 300 }
        case .webm:
            if ["vp9", "vp8", "av1"].contains(format.videoCodec ?? "") { score += 500 }
            if ["opus", "vorbis"].contains(format.audioCodec ?? "") { score += 300 }
        case .mkv:
            score += 50
        }
        return score
    }
}

// MARK: - Опции скачивания

enum MediaMode: String, Codable, CaseIterable, Sendable {
    case video
    case audio

    var title: String {
        switch self {
        case .video: L10n.t("Video")
        case .audio: L10n.t("Audio")
        }
    }
}

enum MediaContainer: String, Codable, CaseIterable, Sendable {
    case auto
    case mp4
    case mkv
    case webm

    var title: String {
        switch self {
        case .auto: L10n.t("Auto")
        case .mp4: "MP4"
        case .mkv: "MKV"
        case .webm: "WebM"
        }
    }
}

enum MediaAudioFormat: String, Codable, CaseIterable, Sendable {
    case original
    case mp3
    case m4a
    case flac
    case wav

    var title: String {
        switch self {
        case .original: L10n.t("Original audio")
        case .mp3: "MP3"
        case .m4a: "M4A"
        case .flac: "FLAC"
        case .wav: "WAV"
        }
    }
}

enum MediaLanguage {
    static func isValid(_ tag: String) -> Bool {
        tag.count <= 35 && tag.lowercased() != "all"
            && tag.range(of: #"\A[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*\z"#, options: .regularExpression) != nil
    }

    static func displayName(_ tag: String) -> String {
        L10n.locale.localizedString(forIdentifier: tag) ?? tag
    }
}

enum MediaSampleRate: Int, CaseIterable, Sendable {
    case source = 0, hz44100 = 44100, hz48000 = 48000, hz96000 = 96000
}

enum MediaChannelCount: Int, CaseIterable, Sendable {
    case source = 0, mono = 1, stereo = 2
}

struct MediaDownloadOptions: Equatable, Sendable {
    var mode: MediaMode = .video
    /// nil — «Максимальное». Значение — точная доступная высота (короткая сторона).
    var videoQualityHeight: Int?
    var container: MediaContainer = .auto
    var audioFormat: MediaAudioFormat = .original
    var mp3Bitrate: Int = MediaDownloadOptions.mp3Bitrates[2]

    var audioLanguage: String?
    var subtitleLanguage: String?
    var saveCover = false
    var wavSampleRate: MediaSampleRate = .source
    var wavChannels: MediaChannelCount = .source

    var companionFiles: [(sourceName: String, destinationExtension: String)] {
        var files: [(String, String)] = []
        if let language = subtitleLanguage, MediaLanguage.isValid(language) {
            files.append(("captions.\(language).srt", "\(language).srt"))
        }
        if saveCover { files.append(("cover.jpg", "cover.jpg")) }
        return files
    }

    var exportMetadata: [String: String] {
        var fields: [String: String] = [:]
        fields["mediaAudioLanguage"] = audioLanguage
        fields["mediaSubtitleLanguage"] = subtitleLanguage
        if saveCover { fields["mediaSaveCover"] = "true" }
        if mode == .audio && audioFormat == .wav {
            if wavSampleRate != .source { fields["mediaWavSampleRate"] = String(wavSampleRate.rawValue) }
            if wavChannels != .source { fields["mediaWavChannels"] = String(wavChannels.rawValue) }
        }
        return fields
    }

    static let liveDurations = [1, 5, 15, 30, 60, 120, 240]
    var liveRecordingMinutes = 30
    var boundedLiveMinutes: Int {
        Self.liveDurations.contains(liveRecordingMinutes) ? liveRecordingMinutes : 30
    }

    static let mp3Bitrates = [320, 256, 192, 128]

    /// Контейнеры, реально доступные для выбранного качества.
    func availableContainers(for metadata: MediaMetadata) -> [MediaContainer] {
        guard mode == .video else { return [] }
        let metadata = metadata.selectingAudioLanguage(audioLanguage)
        let target = videoQualityHeight ?? metadata.maxEffectiveHeight
        let candidates = metadata.videoFormats.filter {
            target == nil || $0.effectiveHeight == target
        }
        guard !candidates.isEmpty else { return [.auto] }

        // Если кодек или аудиосовместимость не заявлены, гарантировать
        // MP4/MKV/WebM нельзя: остаётся только «Авто».
        if candidates.allSatisfy({ $0.videoCodec == nil || $0.audioState == .unknown }) {
            return [.auto]
        }

        var result: [MediaContainer] = [.auto, .mkv]
        if candidates.contains(where: { isMP4Video($0) }) { result.insert(.mp4, at: 1) }
        if candidates.contains(where: { isWebMVideo($0) }),
           webmAudioIsCompatible(metadata: metadata, candidates: candidates) {
            result.append(.webm)
        }
        return result
    }

    func isMP4Video(_ format: MediaFormat) -> Bool {
        ["h264", "hevc", "av1", "vp9"].contains(format.videoCodec ?? "")
    }

    func isWebMVideo(_ format: MediaFormat) -> Bool {
        ["vp8", "vp9", "av1"].contains(format.videoCodec ?? "")
    }

    private func webmAudioIsCompatible(
        metadata: MediaMetadata,
        candidates: [MediaFormat]
    ) -> Bool {
        let audio = metadata.audioFormats
        if audio.isEmpty { return true }
        if metadata.audioOnlyFormats.contains(where: { ["opus", "vorbis"].contains($0.audioCodec ?? "") }) {
            return true
        }
        return candidates.contains {
            $0.hasAudio && ["opus", "vorbis"].contains($0.audioCodec ?? "")
        }
    }
}

/// Результат выбора конкретных потоков. Используется движком и тестами.
struct MediaFormatSelection: Sendable, Equatable {
    let videoFormat: MediaFormat?
    let audioFormat: MediaFormat?
    /// Итоговый контейнер (mp4/mkv/webm) для видео.
    let outputContainer: MediaContainer?
    /// Итоговое расширение файла без точки.
    let expectedExtension: String
    let formatExpression: String
    let estimatedSize: Int64?
    let sizeIsApproximate: Bool
    let requiresRemux: Bool
    let requiresAudioConversion: Bool
    let warnings: [String]
    /// Формат выбран по неполным метаданным: контейнер/кодек/разрешение
    /// могут быть неизвестны. Строгая проверка известных полей сохраняется.
    var isLimitedMetadata: Bool = false
}

/// Ключ кеша: точная исходная ссылка, семейство платформы и непрозрачный
/// контекст авторизации. Никакой агрессивной нормализации URL.
struct MediaMetadataCacheKey: Hashable, Sendable {
    let url: String
    let platformFamily: String
    let authContext: String
}

extension MediaPlatform {
    /// Shorts и обычный YouTube используют один extractor и одну авторизацию.
    var cacheFamily: String {
        self == .youtubeShorts ? MediaPlatform.youtube.rawValue : rawValue
    }
}

/// Непрозрачная ревизия контекста авторизации для медиакеша. Меняется при
/// импорте/удалении cookies; сами cookies в ключ и кеш не попадают.
enum MediaAuthContext {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var revisions: [String: UInt64] = [:]
    }

    private static let storage = Storage()

    static func context(for platform: MediaPlatform) -> String {
        let family = platform.cacheFamily
        storage.lock.lock()
        let revision = storage.revisions[family] ?? 0
        storage.lock.unlock()
        return "\(family):\(revision)"
    }

    static func bump(for platform: MediaPlatform) {
        let family = platform.cacheFamily
        storage.lock.lock()
        storage.revisions[family, default: 0] += 1
        storage.lock.unlock()
        MediaMetadataCache.shared.invalidate(platform: platform)
    }

    /// Только для изолированных проверок; в приложении не вызывается.
    static func resetForTests() {
        storage.lock.lock()
        storage.revisions.removeAll()
        storage.lock.unlock()
        MediaMetadataCache.shared.invalidateAll()
    }
}

/// Короткоживущий in-memory кеш метаданных (9A.2).
///
/// Хранится только разобранная безопасная модель: без cookies, OAuth,
/// временных CDN URL, заголовков и полного JSON. Обложка в кеш не
/// попадает. TTL проверяется по монотонным часам в момент запуска
/// задания; после перезапуска приложения кеш отсутствует.
final class MediaMetadataCache: @unchecked Sendable {
    static let shared = MediaMetadataCache()

    static let defaultTTL: TimeInterval = 60
    static let defaultMaxEntries = 8
    static let defaultMaxTotalFormats = 1500
    static let maxFormatsPerEntry = 300

    private struct Entry {
        let metadata: MediaMetadata
        let storedAt: TimeInterval
        let platformFamily: String
        let formatCount: Int
    }

    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var entries: [MediaMetadataCacheKey: Entry] = [:]
        var order: [MediaMetadataCacheKey] = []
        var totalFormats = 0
    }

    let ttl: TimeInterval
    let maxEntries: Int
    let maxTotalFormats: Int
    private let now: @Sendable () -> TimeInterval
    private let storage = Storage()

    init(
        ttl: TimeInterval = MediaMetadataCache.defaultTTL,
        maxEntries: Int = MediaMetadataCache.defaultMaxEntries,
        maxTotalFormats: Int = MediaMetadataCache.defaultMaxTotalFormats,
        now: @escaping @Sendable () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        }
    ) {
        self.ttl = max(1, ttl)
        self.maxEntries = max(1, maxEntries)
        self.maxTotalFormats = max(1, maxTotalFormats)
        self.now = now
    }

    var count: Int {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        return storage.entries.count
    }

    func store(
        _ metadata: MediaMetadata,
        url: URL,
        platform: MediaPlatform,
        authContext: String
    ) {
        guard !metadata.isLive, metadata.formats.count <= Self.maxFormatsPerEntry else { return }
        let key = MediaMetadataCacheKey(
            url: url.absoluteString,
            platformFamily: platform.cacheFamily,
            authContext: authContext
        )
        let sanitized = MediaMetadata(
            platform: metadata.platform,
            title: metadata.title,
            author: metadata.author,
            duration: metadata.duration,
            // Обложка — сетевой URL; движку она не нужна.
            thumbnailURL: nil,
            webpageURL: metadata.webpageURL,
            extractorKey: metadata.extractorKey,
            formats: metadata.formats,
            subtitleLanguages: metadata.subtitleLanguages
        )
        let entry = Entry(
            metadata: sanitized,
            storedAt: now(),
            platformFamily: platform.cacheFamily,
            formatCount: metadata.formats.count
        )

        storage.lock.lock()
        removeExpiredLocked()
        if let previous = storage.entries.removeValue(forKey: key) {
            storage.totalFormats -= previous.formatCount
            storage.order.removeAll { $0 == key }
        }
        storage.entries[key] = entry
        storage.order.append(key)
        storage.totalFormats += entry.formatCount
        while storage.entries.count > maxEntries
            || storage.totalFormats > maxTotalFormats {
            guard let oldest = storage.order.first else { break }
            storage.order.removeFirst()
            if let removed = storage.entries.removeValue(forKey: oldest) {
                storage.totalFormats -= removed.formatCount
            }
        }
        storage.lock.unlock()
    }

    func lookup(
        url: URL,
        platform: MediaPlatform,
        authContext: String
    ) -> MediaMetadata? {
        let key = MediaMetadataCacheKey(
            url: url.absoluteString,
            platformFamily: platform.cacheFamily,
            authContext: authContext
        )
        storage.lock.lock()
        removeExpiredLocked()
        let entry = storage.entries[key]
        storage.lock.unlock()
        return entry?.metadata
    }

    func invalidate(
        url: URL,
        platform: MediaPlatform,
        authContext: String
    ) {
        let key = MediaMetadataCacheKey(
            url: url.absoluteString,
            platformFamily: platform.cacheFamily,
            authContext: authContext
        )
        storage.lock.lock()
        if let removed = storage.entries.removeValue(forKey: key) {
            storage.totalFormats -= removed.formatCount
            storage.order.removeAll { $0 == key }
        }
        storage.lock.unlock()
    }

    func invalidate(platform: MediaPlatform) {
        let family = platform.cacheFamily
        storage.lock.lock()
        let keys = storage.entries.compactMap { key, entry in
            entry.platformFamily == family ? key : nil
        }
        for key in keys {
            if let removed = storage.entries.removeValue(forKey: key) {
                storage.totalFormats -= removed.formatCount
                storage.order.removeAll { $0 == key }
            }
        }
        storage.lock.unlock()
    }

    func invalidateAll() {
        storage.lock.lock()
        storage.entries.removeAll()
        storage.order.removeAll()
        storage.totalFormats = 0
        storage.lock.unlock()
    }

    private func removeExpiredLocked() {
        let deadline = now() - ttl
        let expired = storage.entries.compactMap { key, entry in
            entry.storedAt < deadline ? key : nil
        }
        for key in expired {
            if let removed = storage.entries.removeValue(forKey: key) {
                storage.totalFormats -= removed.formatCount
                storage.order.removeAll { $0 == key }
            }
        }
    }
}

// MARK: - Ошибки

enum MediaError: LocalizedError, Equatable {
    case unsupportedPlatform
    case invalidURL
    case collectionNeedsSelection
    case liveUpcoming
    case noMedia
    case authenticationRequired(MediaPlatform)
    case unavailable(String)
    case metadataInvalid
    case toolUnavailable(String)
    case qualityUnavailable(Int)
    case incompatibleContainer(String)
    case formatUnavailable(String)
    case downloadFailed(String)
    case outputMissing
    case outputOutsideWorkingDirectory
    case destinationExists(String)
    case fileVerificationFailed(String)
    case cookiesInvalid(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            L10n.t("This platform is not supported for video downloads.")
        case .invalidURL:
            L10n.t("The link has an invalid format.")
        case .collectionNeedsSelection:
            L10n.t("Select files or folders to download")
        case .liveUpcoming:
            L10n.t("This live broadcast has not started yet.")
        case .noMedia:
            L10n.t("No downloadable media was found in this post.")
        case .authenticationRequired(let platform):
            L10n.f("This %@ post requires sign-in. Import cookies in the “Download by Link” window or open a public post.", platform.title)
        case .unavailable(let details):
            details.isEmpty
                ? L10n.t("Post is unavailable.")
                : L10n.f("Post is unavailable: %@", details)
        case .metadataInvalid:
            L10n.t("Failed to parse video metadata. Update the built-in yt-dlp.")
        case .toolUnavailable(let tool):
            L10n.f("Built-in component %@ is unavailable. Check “Settings → Components”.", tool)
        case .qualityUnavailable(let height):
            L10n.f("Selected quality %lldp is no longer available. Choose another quality — automatic downgrade is disabled.", height)
        case .incompatibleContainer(let details):
            L10n.f("The selected container is incompatible with available streams. %@", details)
        case .formatUnavailable(let details):
            details.isEmpty
                ? L10n.t("The selected format is no longer available. Metadata will be refreshed.")
                : L10n.f("The selected format is no longer available: %@", details)
        case .downloadFailed(let message):
            message.isEmpty ? L10n.t("yt-dlp failed with an error.") : message
        case .outputMissing:
            L10n.t("yt-dlp reported success, but the output file was not found.")
        case .outputOutsideWorkingDirectory:
            L10n.t("The output file ended up outside the job working directory.")
        case .destinationExists(let path):
            L10n.f("File already exists: %@. Rename it or allow overwriting.", path)
        case .fileVerificationFailed(let details):
            L10n.f("Output file failed verification: %@", details)
        case .cookiesInvalid(let details):
            L10n.f("Cookies file rejected: %@", details)
        }
    }

    var isFormatUnavailable: Bool {
        if case .formatUnavailable = self { return true }
        return false
    }
}

// MARK: - Выбор потоков

enum MediaFormatSelector {
    static func select(
        metadata: MediaMetadata,
        options: MediaDownloadOptions
    ) throws -> MediaFormatSelection {
        if let subtitle = options.subtitleLanguage {
            guard MediaLanguage.isValid(subtitle), metadata.subtitleLanguages.contains(subtitle) else {
                throw MediaError.formatUnavailable(subtitle)
            }
        }
        if let language = options.audioLanguage {
            guard MediaLanguage.isValid(language), metadata.audioLanguages.contains(language) else {
                throw MediaError.formatUnavailable(language)
            }
        }
        let metadata = metadata.selectingAudioLanguage(options.audioLanguage)
        switch options.mode {
        case .video:
            return try selectVideo(metadata: metadata, options: options)
        case .audio:
            return try selectAudio(metadata: metadata, options: options)
        }
    }

    // MARK: Video

    private static func selectVideo(
        metadata: MediaMetadata,
        options: MediaDownloadOptions
    ) throws -> MediaFormatSelection {
        let candidates = metadata.videoFormats
        guard !candidates.isEmpty else { throw MediaError.noMedia }

        let qualityCandidates = candidates.filter { $0.effectiveHeight != nil }
        guard !qualityCandidates.isEmpty else {
            if let requested = options.videoQualityHeight {
                throw MediaError.qualityUnavailable(requested)
            }
            guard let best = candidates.max(by: { lhs, rhs in
                limitedScore(lhs) < limitedScore(rhs)
            }) else {
                throw MediaError.noMedia
            }
            if options.audioLanguage != nil {
                return partialVideoSelection(metadata: metadata, video: best, warnings: [])
            }
            return limitedVideoSelection(video: best)
        }

        let targetHeight: Int
        if let requested = options.videoQualityHeight {
            guard qualityCandidates.contains(where: { $0.effectiveHeight == requested }) else {
                throw MediaError.qualityUnavailable(requested)
            }
            targetHeight = requested
        } else {
            guard let best = qualityCandidates.compactMap(\.effectiveHeight).max() else {
                throw MediaError.noMedia
            }
            targetHeight = best
        }

        let atQuality = qualityCandidates.filter { $0.effectiveHeight == targetHeight }
        guard !atQuality.isEmpty else { throw MediaError.qualityUnavailable(targetHeight) }

        let audioPool = metadata.audioOnlyFormats
        var warnings: [String] = []
        var requiresRemux = false
        let requiresAudioConversion = false

        // 1. Видеопоток под выбранный контейнер.
        let video: MediaFormat
        let container: MediaContainer
        switch options.container {
        case .auto:
            video = atQuality.max { a, b in
                metadata.score(a, container: .auto) < metadata.score(b, container: .auto)
            }!
            guard video.videoCodec != nil, video.audioState != .unknown else {
                // Кодек или аудиосовместимость не заявлены: не выдаём
                // MKV/MP4 за гарантированный выбор. Контейнер определит
                // yt-dlp после получения реальных потоков.
                return partialVideoSelection(
                    metadata: metadata,
                    video: video,
                    warnings: [L10n.t("Technical details are incomplete: yt-dlp will choose the container.")]
                )
            }
            // Для совмещённого потока ориентируемся на его собственную
            // аудиодорожку, а не на отдельный пул (иначе H.264+AAC
            // без необходимости упаковывался бы в MKV).
            let audioCodec = video.hasAudio
                ? video.audioCodec
                : bestAudio(from: audioPool)?.audioCodec
            if options.isMP4Video(video) && (audioCodec == nil || audioCodec == "aac") {
                container = .mp4
            } else if video.hasAudio && audioPool.isEmpty {
                container = video.ext == "mp4" ? .mp4 : .mkv
            } else {
                container = .mkv
            }
        case .mp4:
            guard let compatible = atQuality
                .filter({ options.isMP4Video($0) && $0.audioState != .unknown })
                .max(by: { metadata.score($0, container: .mp4) < metadata.score($1, container: .mp4) })
            else {
                throw MediaError.incompatibleContainer(
                    L10n.f("No verified video stream compatible with MP4 (H.264/HEVC/AV1/VP9) is available for %lldp.", targetHeight)
                )
            }
            video = compatible
            container = .mp4
        case .webm:
            guard let compatible = atQuality
                .filter({ options.isWebMVideo($0) && $0.audioState != .unknown })
                .max(by: { metadata.score($0, container: .webm) < metadata.score($1, container: .webm) })
            else {
                throw MediaError.incompatibleContainer(
                    L10n.f("No verified video stream compatible with WebM (VP8/VP9/AV1) is available for %lldp.", targetHeight)
                )
            }
            video = compatible
            container = .webm
        case .mkv:
            video = atQuality.max { a, b in
                metadata.score(a, container: .mkv) < metadata.score(b, container: .mkv)
            }!
            guard video.videoCodec != nil, video.audioState != .unknown else {
                return partialVideoSelection(
                    metadata: metadata,
                    video: video,
                    warnings: [L10n.t("Technical details are incomplete: yt-dlp will choose the container.")]
                )
            }
            container = .mkv
        }

        // 2. Аудиопоток. Отдельная дорожка нужна, если у видео её нет.
        var audio: MediaFormat?
        if !video.hasAudio {
            if container == .mp4 {
                let aac = audioPool.filter { $0.audioCodec == "aac" }.max(by: {
                    ($0.audioBitrate ?? 0) < ($1.audioBitrate ?? 0)
                })
                if let aac {
                    audio = aac
                } else if let any = bestAudio(from: audioPool) {
                    audio = any
                    warnings.append(L10n.f("Audio (%@) in MP4 may not be supported by some players.", any.audioCodec ?? L10n.t("unknown codec")))
                } else {
                    throw MediaError.incompatibleContainer(L10n.t("No audio stream available to merge."))
                }
            } else if container == .webm {
                guard let compatible = audioPool
                    .filter({ ["opus", "vorbis"].contains($0.audioCodec ?? "") })
                    .max(by: { ($0.audioBitrate ?? 0) < ($1.audioBitrate ?? 0) })
                else {
                    throw MediaError.incompatibleContainer(L10n.t("No Opus/Vorbis audio stream available for WebM."))
                }
                audio = compatible
            } else {
                guard let best = bestAudio(from: audioPool) else {
                    throw MediaError.incompatibleContainer(L10n.t("No audio stream available to merge."))
                }
                audio = best
            }
        }

        // 3. Перепаковка нужна, если контейнер отличается от исходного.
        if video.ext != container.rawValue {
            requiresRemux = true
        }
        if !video.hasAudio, let audio, audio.ext != container.rawValue {
            requiresRemux = true
        }
        if requiresRemux {
            warnings.append(L10n.f("Streams will be merged/remuxed into %@ without re-encoding video.", container.title.uppercased()))
        }
        if container == .mp4, video.videoCodec != "h264" {
            warnings.append(L10n.f("MP4 container is guaranteed, but not H.264 codec: selected %@ stream.", video.videoCodec?.uppercased() ?? L10n.t("unknown")))
        }
        if container == .mp4, video.hasAudio, video.audioCodec == "opus" {
            warnings.append(L10n.t("Opus audio in MP4 may not be supported by some players."))
        }
        if video.isPortrait {
            warnings.append(L10n.f("Vertical video: quality is determined by the short side (%lldp).", targetHeight))
        }

        let expression: String
        if video.hasAudio {
            expression = video.formatID
        } else if let audio {
            expression = "\(video.formatID)+\(audio.formatID)"
        } else {
            expression = video.formatID
        }

        let size = estimateSize(video: video, audio: audio)

        return MediaFormatSelection(
            videoFormat: video,
            audioFormat: audio,
            outputContainer: container,
            expectedExtension: container.rawValue,
            formatExpression: expression,
            estimatedSize: size.value,
            sizeIsApproximate: size.approximate,
            requiresRemux: requiresRemux,
            requiresAudioConversion: requiresAudioConversion,
            warnings: warnings
        )
    }

    private static func limitedScore(_ format: MediaFormat) -> (Int64, Double) {
        (format.fileSize ?? format.fileSizeApprox ?? 0, format.totalBitrate ?? 0)
    }

    /// Полностью неизвестные технические характеристики: используем
    /// стандартный безопасный селектор yt-dlp и не выдумываем качество.
    private static func limitedVideoSelection(
        video: MediaFormat
    ) -> MediaFormatSelection {
        MediaFormatSelection(
            videoFormat: video,
            audioFormat: nil,
            outputContainer: nil,
            // Расширение исходного формата — не гарантия контейнера,
            // но безопасная основа имени; финализатор уточнит по факту.
            expectedExtension: video.ext.lowercased(),
            formatExpression: "bv*+ba/b",
            estimatedSize: video.sizeOrEstimate,
            sizeIsApproximate: !video.hasExactSize,
            requiresRemux: false,
            requiresAudioConversion: false,
            warnings: [
                L10n.t("Quality, codec, and container are not declared by the platform. The best available video will be selected; technical details will be determined after downloading.")
            ],
            isLimitedMetadata: true
        )
    }

    /// Разрешение известно, но кодек или аудиосовместимость — нет.
    /// Сохраняем выбранный format ID, чтобы не снизить качество.
    private static func partialVideoSelection(
        metadata: MediaMetadata,
        video: MediaFormat,
        warnings: [String]
    ) -> MediaFormatSelection {
        let audioPool = metadata.audioOnlyFormats
        // Аудиодорожка добавляется только при подтверждённом её отсутствии
        // у видео. При unknown не подмешиваем поток и не обещаем звук.
        let audio = video.audioState == .absent ? bestAudio(from: audioPool) : nil
        let expression: String
        if video.hasAudio {
            expression = video.formatID
        } else if let audio {
            expression = "\(video.formatID)+\(audio.formatID)"
        } else {
            expression = video.formatID
        }
        let size = estimateSize(video: video, audio: audio)
        return MediaFormatSelection(
            videoFormat: video,
            audioFormat: audio,
            outputContainer: nil,
            expectedExtension: video.ext.lowercased(),
            formatExpression: expression,
            estimatedSize: size.value,
            sizeIsApproximate: size.approximate,
            requiresRemux: false,
            requiresAudioConversion: false,
            warnings: warnings,
            isLimitedMetadata: true
        )
    }

    // MARK: Audio

    private static func selectAudio(
        metadata: MediaMetadata,
        options: MediaDownloadOptions
    ) throws -> MediaFormatSelection {
        guard let selected = metadata.bestAudioFormat(for: options) else {
            throw MediaError.noMedia
        }

        var warnings: [String] = []
        var conversion = false
        let expectedExt: String

        switch options.audioFormat {
        case .original:
            expectedExt = selected.ext
            warnings.append(L10n.f("Original audio stream will be kept without re-encoding (%@, %@).", selected.audioCodec?.uppercased() ?? L10n.t("codec"), selected.ext))

        case .mp3:
            expectedExt = "mp3"
            conversion = true
            warnings.append(L10n.f("MP3 %lld kbps is created by transcoding the source audio; source quality is not improved.", options.mp3Bitrate))

        case .m4a:
            if selected.audioCodec == "aac" || selected.ext == "m4a" {
                expectedExt = "m4a"
                warnings.append(L10n.t("Original AAC stream will be saved as M4A without re-encoding."))
            } else {
                expectedExt = "m4a"
                conversion = true
                warnings.append(L10n.f("Original %@ stream will be transcoded to AAC (M4A). Increasing bitrate does not improve source quality.", selected.audioCodec?.uppercased() ?? ""))
            }

        case .flac, .wav:
            expectedExt = options.audioFormat.rawValue
            conversion = options.audioFormat == .wav || selected.audioCodec != "flac"
            if conversion {
                warnings.append(L10n.f("%@ conversion may increase file size. Audio quality is limited by the source.", options.audioFormat.title))
            }
        }

        let size = selected.sizeOrEstimate
        return MediaFormatSelection(
            videoFormat: nil,
            audioFormat: selected,
            outputContainer: nil,
            expectedExtension: expectedExt,
            formatExpression: selected.formatID,
            estimatedSize: size,
            sizeIsApproximate: !(selected.hasExactSize),
            requiresRemux: false,
            requiresAudioConversion: conversion,
            warnings: warnings
        )
    }

    private static func bestAudio(from pool: [MediaFormat]) -> MediaFormat? {
        pool.max { lhs, rhs in
            let lhsRate = lhs.audioBitrate ?? lhs.totalBitrate ?? 0
            let rhsRate = rhs.audioBitrate ?? rhs.totalBitrate ?? 0
            if lhsRate != rhsRate { return lhsRate < rhsRate }
            // Предпочитаем m4a/AAC при равенстве.
            let lhsScore = (lhs.audioCodec == "aac" ? 1 : 0)
            let rhsScore = (rhs.audioCodec == "aac" ? 1 : 0)
            return lhsScore < rhsScore
        }
    }

    private static func estimateSize(
        video: MediaFormat,
        audio: MediaFormat?
    ) -> (value: Int64?, approximate: Bool) {
        var value: Int64 = 0
        var known = false
        var approximate = false

        if let size = video.sizeOrEstimate {
            value += size
            known = true
            approximate = approximate || !video.hasExactSize
        } else {
            approximate = true
        }

        if let audio {
            if let size = audio.sizeOrEstimate {
                value += size
                known = true
                approximate = approximate || !audio.hasExactSize
            } else {
                approximate = true
            }
        }

        return (known ? value : nil, approximate)
    }
}
