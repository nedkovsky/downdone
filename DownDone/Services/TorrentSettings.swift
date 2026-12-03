import Foundation

/// Минимальные настройки BitTorrent. 0 КБ/с означает «без ограничения»,
/// что совпадает с семантикой aria2 (`0` = unrestricted). Отдача не
/// отключается нулевым лимитом: для неё используется `--seed-time=0`.
struct TorrentSettings: Equatable, Sendable {
    static let maxDownloadKBpsKey = "torrentMaxDownloadKBps"
    static let maxUploadKBpsKey = "torrentMaxUploadKBps"
    static let maxConcurrentDownloadsKey = "maxConcurrentTorrentDownloads"
    static let privacyNoticeKey = "DownDone.torrentPrivacyNotice.v1"

    // B-10-1: Seeding (opt-in, default OFF)
    static let seedAfterDownloadKey = "torrentSeedAfterDownload"
    static let seedRatioLimitKey = "torrentSeedRatioLimit"
    static let seedTimeMinutesKey = "torrentSeedTimeMinutes"

    static let requirePeerEncryptionKey = "torrentRequirePeerEncryption"
    static let anonymousModeKey = "torrentAnonymousMode"
    static let disablePeerDiscoveryKey = "torrentDisablePeerDiscovery"

    // B-10-4: DHT over IPv6 & Manual Ports (default OFF / auto)
    static let enableDHT6Key = "torrentEnableDHT6"
    static let manualListenPortKey = "torrentManualListenPort"
    static let manualDHTPortKey = "torrentManualDHTPort"

    // B-10-5: Metadata Cache Retention (default manual / 0)
    static let cacheRetentionDaysKey = "torrentCacheRetentionDays"

    static let defaultMaxConcurrentDownloads = 1
    static let maximumConcurrentDownloads = 4
    static let defaultSeedRatioLimit: Double = 1.0
    static let maximumSeedRatioLimit: Double = 100.0
    static let maximumSeedTimeMinutes = 10_080
    static let maximumCacheRetentionDays = 365

    var maxDownloadKBps: Int
    var maxUploadKBps: Int
    var maxConcurrentDownloads: Int
    var seedAfterDownload: Bool
    var seedRatioLimit: Double
    var seedTimeMinutes: Int
    var requirePeerEncryption: Bool
    var anonymousMode: Bool
    var disablePeerDiscovery: Bool
    var enableDHT6: Bool
    var manualListenPort: UInt16?
    var manualDHTPort: UInt16?
    var cacheRetentionDays: Int

    init(
        maxDownloadKBps: Int = 0,
        maxUploadKBps: Int = 0,
        maxConcurrentDownloads: Int = TorrentSettings.defaultMaxConcurrentDownloads,
        seedAfterDownload: Bool = false,
        seedRatioLimit: Double = TorrentSettings.defaultSeedRatioLimit,
        seedTimeMinutes: Int = 0,
        requirePeerEncryption: Bool = true,
        anonymousMode: Bool = true,
        disablePeerDiscovery: Bool = false,
        enableDHT6: Bool = false,
        manualListenPort: UInt16? = nil,
        manualDHTPort: UInt16? = nil,
        cacheRetentionDays: Int = 0
    ) {
        self.maxDownloadKBps = Self.clampKBps(maxDownloadKBps)
        self.maxUploadKBps = Self.clampKBps(maxUploadKBps)
        self.maxConcurrentDownloads = Self.clampConcurrency(maxConcurrentDownloads)
        self.seedAfterDownload = seedAfterDownload
        self.seedRatioLimit = Self.clampSeedRatio(seedRatioLimit)
        self.seedTimeMinutes = Self.clampSeedTimeMinutes(seedTimeMinutes)
        self.requirePeerEncryption = requirePeerEncryption
        self.anonymousMode = anonymousMode
        self.disablePeerDiscovery = disablePeerDiscovery
        self.enableDHT6 = enableDHT6
        self.manualListenPort = manualListenPort.flatMap { Self.sanitizeManualPort(Int($0)) }
        self.manualDHTPort = manualDHTPort.flatMap { Self.sanitizeManualPort(Int($0)) }
        self.cacheRetentionDays = Self.clampCacheRetentionDays(cacheRetentionDays)
    }

    static func load(defaults: UserDefaults = .standard) -> TorrentSettings {
        TorrentSettings(
            maxDownloadKBps: defaults.integer(forKey: maxDownloadKBpsKey),
            maxUploadKBps: defaults.integer(forKey: maxUploadKBpsKey),
            maxConcurrentDownloads: defaults.object(forKey: maxConcurrentDownloadsKey) == nil
                ? defaultMaxConcurrentDownloads
                : defaults.integer(forKey: maxConcurrentDownloadsKey),
            seedAfterDownload: defaults.bool(forKey: seedAfterDownloadKey),
            seedRatioLimit: defaults.object(forKey: seedRatioLimitKey) == nil
                ? defaultSeedRatioLimit
                : defaults.double(forKey: seedRatioLimitKey),
            seedTimeMinutes: defaults.integer(forKey: seedTimeMinutesKey),
            requirePeerEncryption: defaults.object(forKey: requirePeerEncryptionKey) == nil
                || defaults.bool(forKey: requirePeerEncryptionKey),
            anonymousMode: defaults.object(forKey: anonymousModeKey) == nil
                || defaults.bool(forKey: anonymousModeKey),
            disablePeerDiscovery: defaults.bool(forKey: disablePeerDiscoveryKey),
            enableDHT6: defaults.bool(forKey: enableDHT6Key),
            manualListenPort: sanitizeManualPort(defaults.integer(forKey: manualListenPortKey)),
            manualDHTPort: sanitizeManualPort(defaults.integer(forKey: manualDHTPortKey)),
            cacheRetentionDays: defaults.integer(forKey: cacheRetentionDaysKey)
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(Self.clampKBps(maxDownloadKBps), forKey: Self.maxDownloadKBpsKey)
        defaults.set(Self.clampKBps(maxUploadKBps), forKey: Self.maxUploadKBpsKey)
        defaults.set(Self.clampConcurrency(maxConcurrentDownloads), forKey: Self.maxConcurrentDownloadsKey)
        defaults.set(seedAfterDownload, forKey: Self.seedAfterDownloadKey)
        defaults.set(Self.clampSeedRatio(seedRatioLimit), forKey: Self.seedRatioLimitKey)
        defaults.set(Self.clampSeedTimeMinutes(seedTimeMinutes), forKey: Self.seedTimeMinutesKey)
        defaults.set(requirePeerEncryption, forKey: Self.requirePeerEncryptionKey)
        defaults.set(anonymousMode, forKey: Self.anonymousModeKey)
        defaults.set(disablePeerDiscovery, forKey: Self.disablePeerDiscoveryKey)
        defaults.set(enableDHT6, forKey: Self.enableDHT6Key)
        if let port = manualListenPort.flatMap({ Self.sanitizeManualPort(Int($0)) }) {
            defaults.set(Int(port), forKey: Self.manualListenPortKey)
        } else {
            defaults.removeObject(forKey: Self.manualListenPortKey)
        }
        if let port = manualDHTPort.flatMap({ Self.sanitizeManualPort(Int($0)) }) {
            defaults.set(Int(port), forKey: Self.manualDHTPortKey)
        } else {
            defaults.removeObject(forKey: Self.manualDHTPortKey)
        }
        defaults.set(Self.clampCacheRetentionDays(cacheRetentionDays), forKey: Self.cacheRetentionDaysKey)
    }

    var privacyModes: TorrentPrivacyModes {
        TorrentPrivacyModes(requireEncryption: requirePeerEncryption, anonymousMode: anonymousMode)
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

    static func clampSeedRatio(_ value: Double) -> Double {
        guard !value.isNaN else { return defaultSeedRatioLimit }
        return min(max(value, 0.0), maximumSeedRatioLimit)
    }

    static func clampSeedTimeMinutes(_ value: Int) -> Int {
        min(max(value, 0), maximumSeedTimeMinutes)
    }

    static func sanitizeManualPort(_ raw: Int) -> UInt16? {
        guard (1024...65535).contains(raw) else { return nil }
        return UInt16(raw)
    }

    static func clampCacheRetentionDays(_ value: Int) -> Int {
        min(max(value, 0), maximumCacheRetentionDays)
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

extension TorrentPrivacyModes {
    var aria2Options: [String] {
        var options: [String] = []
        if requireEncryption {
            options += ["bt-require-crypto=true", "bt-min-crypto-level=arc4"]
        }
        if anonymousMode {
            options += ["peer-id-prefix=", "peer-agent=BitTorrent", "user-agent=BitTorrent"]
        }
        return options
    }
}
