import Foundation

/// Минимальные настройки BitTorrent. 0 КБ/с означает «без ограничения»,
/// что совпадает с семантикой aria2 (`0` = unrestricted). Отдача не
/// отключается нулевым лимитом: для неё используется `--seed-time=0`.
struct TorrentSettings: Equatable, Sendable {
    static let maxDownloadKBpsKey = "torrentMaxDownloadKBps"
    static let maxUploadKBpsKey = "torrentMaxUploadKBps"
    static let maxConcurrentDownloadsKey = "maxConcurrentTorrentDownloads"
    static let privacyNoticeKey = "DownDone.torrentPrivacyNotice.v1"

    static let defaultMaxConcurrentDownloads = 1
    static let maximumConcurrentDownloads = 4

    var maxDownloadKBps: Int
    var maxUploadKBps: Int
    var maxConcurrentDownloads: Int

    init(
        maxDownloadKBps: Int = 0,
        maxUploadKBps: Int = 0,
        maxConcurrentDownloads: Int = TorrentSettings.defaultMaxConcurrentDownloads
    ) {
        self.maxDownloadKBps = Self.clampKBps(maxDownloadKBps)
        self.maxUploadKBps = Self.clampKBps(maxUploadKBps)
        self.maxConcurrentDownloads = Self.clampConcurrency(maxConcurrentDownloads)
    }

    static func load(defaults: UserDefaults = .standard) -> TorrentSettings {
        TorrentSettings(
            maxDownloadKBps: defaults.integer(forKey: maxDownloadKBpsKey),
            maxUploadKBps: defaults.integer(forKey: maxUploadKBpsKey),
            maxConcurrentDownloads: defaults.object(forKey: maxConcurrentDownloadsKey) == nil
                ? defaultMaxConcurrentDownloads
                : defaults.integer(forKey: maxConcurrentDownloadsKey)
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(maxDownloadKBps, forKey: Self.maxDownloadKBpsKey)
        defaults.set(maxUploadKBps, forKey: Self.maxUploadKBpsKey)
        defaults.set(maxConcurrentDownloads, forKey: Self.maxConcurrentDownloadsKey)
    }

    var downloadLimitBytesPerSecond: Int64? {
        maxDownloadKBps > 0 ? Int64(maxDownloadKBps) * 1024 : nil
    }

    var uploadLimitBytesPerSecond: Int64? {
        maxUploadKBps > 0 ? Int64(maxUploadKBps) * 1024 : nil
    }

    static func clampKBps(_ value: Int) -> Int {
        min(max(value, 0), 10_000_000)
    }

    static func clampConcurrency(_ value: Int) -> Int {
        min(max(value, 1), maximumConcurrentDownloads)
    }

    static func privacyNoticeAcknowledged(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: privacyNoticeKey)
    }

    static func acknowledgePrivacyNotice(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: privacyNoticeKey)
    }

    static let privacyNoticeText = """
    При скачивании через BitTorrent ваш IP-адрес может быть виден другим \
    участникам сети. Во время скачивания возможна отдача данных другим \
    участникам. DownDone не обеспечивает анонимность.
    """
}
