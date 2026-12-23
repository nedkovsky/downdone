import Foundation

/// Direction of a transfer job. Older persisted jobs have no field and are
/// always treated as downloads. Upload jobs never run through the download
/// copy path, even if they share an engine kind with downloads.
enum JobDirection: String, Sendable, CaseIterable, Codable {
    case download
    case upload

    var isUpload: Bool { self == .upload }
}

enum DownloadStatus: String, Sendable, CaseIterable, Codable {
    case queued
    case waitingForDrive
    case preparing
    case downloading
    case paused
    case completed
    case failed
    case cancelled
    case interrupted

    var title: String {
        switch self {
        case .queued: L10n.t("Queued")
        case .waitingForDrive: L10n.t("Waiting for external drive")
        case .preparing: L10n.t("Preparing")
        case .downloading: L10n.t("Downloading")
        case .paused: L10n.t("Paused")
        case .completed: L10n.t("Completed")
        case .failed: L10n.t("Failed")
        case .cancelled: L10n.t("Cancelled")
        case .interrupted: L10n.t("Interrupted")
        }
    }

    var isActive: Bool {
        self == .preparing || self == .downloading
    }

    var isPaused: Bool { self == .paused }

    var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled || self == .interrupted
    }

    var isProblem: Bool {
        self == .failed || self == .cancelled || self == .interrupted
    }

    var isUnfinishedAtLaunch: Bool {
        self == .queued || self == .preparing || self == .downloading
    }
}

/// Этап выполнения медиа- или торрент-задания. Для остальных движков
/// не используется.
enum DownloadStage: String, Codable, Sendable, Equatable {
    case preparing
    case downloading
    case downloadingVideo
    case downloadingAudio
    case merging
    case converting
    case verifying
    case waitingForPeers
    case seeding
    case finishing

    var title: String {
        switch self {
        case .preparing: L10n.t("Preparing")
        case .downloading: L10n.t("Downloading")
        case .downloadingVideo: L10n.t("Downloading video")
        case .downloadingAudio: L10n.t("Downloading audio")
        case .merging: L10n.t("Merging streams")
        case .converting: L10n.t("Converting")
        case .verifying: L10n.t("Verifying data")
        case .waitingForPeers: L10n.t("Waiting for peers")
        case .seeding: L10n.t("Seeding")
        case .finishing: L10n.t("Finishing")
        }
    }
}

enum DownloadHistorySource: Equatable {
    case storageFolder(String)
    case website(URL)

    /// Use the same public-page policy when capturing a browser link, storing
    /// it and reopening it. Unknown signed URLs must stay transient.
    static func browserPageURL(_ raw: String) -> URL? {
        websiteURL(raw, engine: .cloudPublic) ?? websiteURL(raw)
    }

    static func websiteURL(_ raw: String, engine: DownloadEngineKind? = nil) -> URL? {
        guard var parts = URLComponents(string: raw),
              let url = parts.url, HTTPURLPolicy.isPotentiallyAllowed(url) else { return nil }

        // Keep only the parameters that identify a page or grant public sharing access.
        // Generic download URLs with a query could be temporary signed links.
        let allowedQuery: Set<String>
        switch engine {
        case .cloudPublic:
            if GoogleDrivePublicResolver.parse(url) != nil {
                allowedQuery = ["id", "resourcekey"]
            } else if DropboxPublicResolver.parse(url) != .unknown {
                parts.host = "www.dropbox.com"
                allowedQuery = ["rlkey"]
            } else if OneDrivePublicResolver().canResolve(url) {
                allowedQuery = ["id", "cid", "resid", "authkey"]
            } else {
                return nil
            }
        case .ytdlp:
            guard let platform = MediaPlatform.detect(from: url) else { return nil }
            switch platform {
            case .youtube, .youtubeShorts: allowedQuery = ["v", "list"]
            case .facebook: allowedQuery = ["v", "story_fbid", "id"]
            case .vimeo: allowedQuery = ["h"]
            case .vk: allowedQuery = ["z"]
            default: allowedQuery = []
            }
        default:
            guard parts.percentEncodedQuery == nil, parts.fragment == nil else { return nil }
            return url
        }
        let query = (parts.queryItems ?? []).filter { allowedQuery.contains($0.name.lowercased()) }
        parts.queryItems = query.isEmpty ? nil : query
        parts.fragment = nil
        return parts.url
    }
}

/// Одно задание загрузки. Хранит параметры команды rclone и отображаемое состояние.
struct DownloadJob: Identifiable, Equatable, Sendable {
    let id: UUID
    let accountID: String
    let remoteName: String
    let publicKey: String?
    let providerID: ProviderID
    let engineID: DownloadEngineKind
    let resourceType: LinkResourceType
    /// Download (default) or upload. Persisted for every job.
    let direction: JobDirection
    /// Upload jobs only: destination path inside the remote (no `remote:` prefix).
    let destinationRemotePath: String
    let sourcePath: String
    var name: String
    var isDirectory: Bool
    var destinationURL: URL
    var externalDestination: ExternalDownloadDestination?
    let expectedSize: Int64?
    let addedAt: Date
    var allowOverwrite: Bool
    /// Безопасные метаданные источника: тип, домен, поддержка Range.
    /// Здесь не должно быть cookies, Authorization и временных URL.
    var metadata: [String: String]
    /// URL только для текущего выполнения. Не попадает в историю.
    var transientSourceURL: URL?

    var status: DownloadStatus
    var startedAt: Date?
    var completedAt: Date?
    var bytesDownloaded: Int64
    var totalBytes: Int64?
    var speed: Double?
    var eta: TimeInterval?
    var errorMessage: String?
    /// Текущий этап медиа- или торрент-загрузки. В историю не пишется.
    var stage: DownloadStage?
    /// Торрент-задание: метаданные, выбранные файлы и безопасный план путей.
    var torrent: TorrentJobInfo?
    /// Живая статистика BitTorrent (в историю не пишется).
    var peerCount: Int?
    var seederCount: Int?
    var uploadSpeed: Double?
    var uploadedBytes: Int64? = nil
    var seedRatio: Double? = nil
    var torrentPrivacy: TorrentPrivacyModes? = nil
    /// Живой маршрут P2P-соединения (LAN vs Direct P2P). В историю не пишется.
    var p2pRoute: P2PTransportRoute? = nil
    /// Dual progress & expandable entry preview list for selective archive extraction.
    var archiveExtractedFiles: Int? = nil
    var archiveTotalFiles: Int? = nil
    var archiveUncompressedWritten: Int64? = nil
    var archiveUncompressedTotal: Int64? = nil
    var archiveCurrentEntry: String? = nil
    var archiveEntryPaths: [String]? = nil

    init(
        id: UUID = UUID(),
        accountID: String,
        remoteName: String,
        publicKey: String? = nil,
        providerID: ProviderID = .yandexDisk,
        engineID: DownloadEngineKind? = nil,
        resourceType: LinkResourceType? = nil,
        sourcePath: String,
        name: String,
        isDirectory: Bool,
        destinationURL: URL,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        addedAt: Date = Date(),
        metadata: [String: String] = [:],
        transientSourceURL: URL? = nil,
        torrent: TorrentJobInfo? = nil,
        direction: JobDirection = .download,
        destinationRemotePath: String = "",
        externalDestination: ExternalDownloadDestination? = nil,
        archiveTotalFiles: Int? = nil,
        archiveUncompressedTotal: Int64? = nil,
        archiveEntryPaths: [String]? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.remoteName = remoteName
        self.publicKey = publicKey
        self.providerID = providerID
        self.engineID = engineID ?? DownloadRequest.defaultEngine(providerID: providerID, publicKey: publicKey)
        self.resourceType = resourceType ?? (isDirectory ? .folder : .file)
        self.direction = direction
        self.destinationRemotePath = destinationRemotePath
        self.sourcePath = sourcePath
        self.name = name
        self.isDirectory = isDirectory
        self.destinationURL = destinationURL
        self.externalDestination = externalDestination
        self.expectedSize = expectedSize
        self.allowOverwrite = allowOverwrite
        self.metadata = metadata
        self.transientSourceURL = transientSourceURL
        self.torrent = torrent
        self.addedAt = addedAt
        self.status = .queued
        self.stage = nil
        self.bytesDownloaded = 0
        self.totalBytes = (engineID == .archiveExtract || !isDirectory) ? expectedSize : nil
        self.archiveTotalFiles = archiveTotalFiles
        self.archiveUncompressedTotal = archiveUncompressedTotal
        self.archiveEntryPaths = archiveEntryPaths
    }

    init(request: DownloadRequest) {
        self.init(
            id: request.archivePlan?.jobID ?? UUID(),
            accountID: request.accountID,
            remoteName: request.remoteName,
            publicKey: request.publicKey,
            providerID: request.providerID,
            engineID: request.engineID,
            resourceType: request.resourceType,
            sourcePath: request.sourcePath,
            name: request.name,
            isDirectory: request.isDirectory,
            destinationURL: request.destinationURL,
            expectedSize: request.expectedSize,
            allowOverwrite: request.allowOverwrite,
            metadata: request.metadata,
            transientSourceURL: request.transientSourceURL,
            torrent: request.torrent,
            direction: request.direction,
            destinationRemotePath: request.destinationRemotePath,
            externalDestination: request.externalDestination,
            archiveTotalFiles: request.archivePlan?.fileEntries.count,
            archiveUncompressedTotal: request.archivePlan.map { Int64($0.totalUncompressedBytes) },
            archiveEntryPaths: request.archivePlan.map { Array($0.fileEntries.prefix(200).map(\.path)) }
        )
    }

    var historySource: DownloadHistorySource? {
        guard status == .completed else { return nil }
        switch engineID {
        case .rclone, .iCloudDrive:
            guard !sourcePath.hasPrefix("/"), sourcePath != destinationURL.path else { return nil }
            let path = sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.contains("\0"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            return .storageFolder(isDirectory ? path : components.dropLast().joined(separator: "/"))
        case .archiveExtract:
            if providerID == .http {
                return DownloadHistorySource.websiteURL(sourcePath)
                    .map(DownloadHistorySource.website)
            }
            guard !sourcePath.hasPrefix("/"), sourcePath != destinationURL.path else { return nil }
            let path = sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.contains("\0"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            // Point back to the archive's parent folder in cloud storage
            return .storageFolder(components.dropLast().joined(separator: "/"))
        case .publicHTTP:
            guard let canonical = try? PublicURLPolicy.normalizePublicLink(publicKey ?? sourcePath),
                  let url = URL(string: canonical) else { return nil }
            return .website(url)
        case .aria2, .webkit:
            if engineID == .webkit || metadata["browserDownload"] == "true" {
                return metadata["sourcePage"].flatMap(DownloadHistorySource.browserPageURL)
                    .map(DownloadHistorySource.website)
            }
            return DownloadHistorySource.websiteURL(sourcePath).map(DownloadHistorySource.website)
        case .cloudPublic, .ytdlp:
            return DownloadHistorySource.websiteURL(sourcePath, engine: engineID)
                .map(DownloadHistorySource.website)
        case .torrent, .p2pShare, .lanShare:
            return nil
        }
    }

    /// Аргумент источника в синтаксисе rclone: `YD:путь` или локальный путь для тестов.
    var sourceSpec: String {
        let remote = remoteName.trimmingCharacters(in: .whitespaces)
        guard !remote.isEmpty else { return sourcePath }

        let normalizedRemote = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        let path = sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return path.isEmpty ? "\(normalizedRemote):" : "\(normalizedRemote):\(path)"
    }

    /// Upload jobs only. The local item being copied is stored in
    /// `destinationURL`; `destinationRemotePath` names the cloud destination.
    var isUpload: Bool { direction == .upload }

    /// Set when a provider rejected an upload for missing write permission.
    /// UI can offer a direct reconnect action without affecting downloads.
    var uploadNeedsReconnect: Bool {
        isUpload && metadata["uploadNeedsReconnect"] == "true"
    }

    var p2pNeedsConnectivityHelp: Bool {
        engineID == .p2pShare && (
            metadata["p2pConnectivityFailure"] == "true"
                || errorMessage == P2PShareConstants.natFailureMessage
        )
    }

    var localUploadSourceURL: URL { destinationURL }

    /// rclone destination spec for an upload (`REMOTE:path`). Tests may use an
    /// on-the-fly backend spec with an empty remote name.
    var uploadDestinationSpec: String {
        let remote = remoteName.trimmingCharacters(in: .whitespaces)
        let path = destinationRemotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !remote.isEmpty else { return destinationRemotePath }
        let normalizedRemote = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        return path.isEmpty ? "\(normalizedRemote):" : "\(normalizedRemote):\(path)"
    }

    /// Human-readable destination for UI. Uploads show the remote path,
    /// downloads keep showing the local path.
    var displayDestination: String {
        if isUpload {
            return uploadDestinationSpec
        }
        return destinationURL.path
    }

    var activityTitle: String {
        switch status {
        case .preparing, .queued:
            return isUpload ? L10n.t("Preparing") : status.title
        case .downloading:
            return isUpload ? L10n.t("Uploading") : status.title
        default:
            return displayStatusTitle
        }
    }

    /// Direction is visible even for terminal statuses: a completed upload
    /// must not read as a plain "Completed" download in history.
    var displayStatusTitle: String {
        guard isUpload else { return status.title }
        switch status {
        case .queued: return L10n.t("Queued upload")
        case .waitingForDrive: return status.title
        case .preparing: return L10n.t("Preparing upload")
        case .downloading: return L10n.t("Uploading")
        case .paused: return L10n.t("Upload paused")
        case .completed: return L10n.t("Uploaded")
        case .failed: return L10n.t("Upload failed")
        case .cancelled: return L10n.t("Upload cancelled")
        case .interrupted: return L10n.t("Upload interrupted")
        }
    }

    /// Прогресс 0...1. nil означает, что rclone ещё не сообщил общий объём.
    var progress: Double? {
        if status == .completed { return 1 }
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(bytesDownloaded) / Double(totalBytes)))
    }

    var displayTotalBytes: Int64? {
        if let totalBytes, totalBytes > 0 { return totalBytes }
        if let expectedSize, expectedSize > 0 { return expectedSize }
        return nil
    }

    var isRetryable: Bool {
        guard status.isProblem else { return false }
        if engineID == .webkit { return false }
        if engineID == .lanShare { return false }
        if engineID == .torrent, torrent == nil { return false }
        if engineID == .p2pShare, transientSourceURL == nil { return false }
        if metadata["browserDownload"] == "true",
           transientSourceURL == nil,
           metadata["browserStaticDirectURL"] != "true" {
            return false
        }
        return true
    }

    /// Копия задания с подменённым оперативным URL выполнения.
    /// Используется облачным публичным движком после повторного анализа
    /// исходной публичной ссылки: временный адрес живёт только в рамках
    /// запуска и не попадает в историю.
    func withTransientSource(_ url: URL?, mergingMetadata extraMetadata: [String: String]? = nil) -> DownloadJob {
        var merged = metadata
        if let extraMetadata {
            for (k, v) in extraMetadata {
                merged[k] = v
            }
        }
        return DownloadJob(
            id: id,
            accountID: accountID,
            remoteName: remoteName,
            publicKey: publicKey,
            providerID: providerID,
            engineID: engineID,
            resourceType: resourceType,
            sourcePath: sourcePath,
            name: name,
            isDirectory: isDirectory,
            destinationURL: destinationURL,
            expectedSize: expectedSize,
            allowOverwrite: allowOverwrite,
            addedAt: addedAt,
            metadata: merged,
            transientSourceURL: url,
            torrent: torrent,
            direction: direction,
            destinationRemotePath: destinationRemotePath,
            externalDestination: externalDestination
        )
    }

    func withReplacedSource(
        sourcePath: String,
        transientSourceURL: URL?,
        providerID: ProviderID,
        engineID: DownloadEngineKind,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        metadata: [String: String],
        status: DownloadStatus,
        bytesDownloaded: Int64,
        totalBytes: Int64?
    ) -> DownloadJob {
        var copy = DownloadJob(
            id: id,
            accountID: accountID,
            remoteName: remoteName,
            publicKey: publicKey,
            providerID: providerID,
            engineID: engineID,
            resourceType: resourceType,
            sourcePath: sourcePath,
            name: name,
            isDirectory: isDirectory,
            destinationURL: destinationURL,
            expectedSize: expectedSize,
            allowOverwrite: allowOverwrite,
            addedAt: addedAt,
            metadata: metadata,
            transientSourceURL: transientSourceURL,
            torrent: torrent,
            direction: direction,
            destinationRemotePath: destinationRemotePath,
            externalDestination: externalDestination,
            archiveTotalFiles: archiveTotalFiles,
            archiveUncompressedTotal: archiveUncompressedTotal,
            archiveEntryPaths: archiveEntryPaths
        )
        copy.status = status
        copy.startedAt = startedAt
        copy.completedAt = nil
        copy.bytesDownloaded = bytesDownloaded
        copy.totalBytes = totalBytes
        copy.errorMessage = nil
        copy.stage = nil
        copy.speed = nil
        copy.eta = nil
        return copy
    }

    var isPublic: Bool { engineID == .publicHTTP || publicKey != nil }

    /// Медиа- или торрент-загрузка: отображаемое состояние этапа вместо
    /// общего «Скачивание».
    var driveWaitTitle: String {
        guard let name = externalDestination?.volumeName, !name.isEmpty else { return status.title }
        return L10n.f("Waiting for %@", name)
    }

    var activeStageTitle: String? {
        guard status.isActive else { return nil }
        guard engineID == .ytdlp || engineID == .torrent || engineID == .p2pShare else { return nil }
        return stage?.title
    }

    var destinationDirectory: URL {
        destinationURL.deletingLastPathComponent()
    }

    var destinationExists: Bool {
        if let externalDestination {
            guard let disk = externalDestination.connectedDisk(in: LocalStorage.mountedDisks()),
                  externalDestination.target(on: disk, isDirectory: isDirectory).path == destinationURL.path else {
                return false
            }
        }
        return FileManager.default.fileExists(atPath: destinationURL.path)
    }

    var historyDate: Date {
        completedAt ?? startedAt ?? addedAt
    }

    var accountDisplayName: String {
        if engineID == .lanShare { return L10n.t("LAN") }
        if isPublic { return L10n.t("Public link") }
        if providerID == .p2pShare { return L10n.t("Direct P2P Transfer") }
        if providerID == .torrent { return "BitTorrent" }
        if providerID == .media { return L10n.t("Media") }
        if providerID == .http || providerID == .local { return providerID == .http ? "HTTP/HTTPS" : L10n.t("Local files") }
        if providerID == .browser { return L10n.t("Browser") }
        if providerID != .yandexDisk { return providerID.rawValue }
        return remoteName.isEmpty ? "—" : "\(remoteName):"
    }
}

/// Параметры новой загрузки, подготовленные интерфейсом до постановки в очередь.
struct DownloadRequest: Equatable, Sendable {
    let accountID: String
    let remoteName: String
    let publicKey: String?
    let providerID: ProviderID
    let engineID: DownloadEngineKind
    let resourceType: LinkResourceType
    /// Download (default) or upload. Never inferred from engine kind.
    let direction: JobDirection
    /// Upload jobs only: destination path inside the remote.
    let destinationRemotePath: String
    let sourcePath: String
    let name: String
    let isDirectory: Bool
    let expectedSize: Int64?
    let destinationURL: URL
    var externalDestination: ExternalDownloadDestination?
    let allowOverwrite: Bool
    let metadata: [String: String]
    var transientSourceURL: URL?
    let torrent: TorrentJobInfo?
    /// Исходные байты .torrent для первого сохранения в приватный каталог.
    /// Не попадают в историю и не передаются в аргументы процессов.
    let torrentData: Data?
    /// Для повтора/повторного скачивания: откуда взять source.torrent,
    /// если в запросе нет байтов. Не сохраняется в историю.
    let torrentSourceJobID: UUID?
    /// Приватные дополнительные трекеры и web seed для публичного торрента.
    /// Сохраняются только в 0600 `network-overrides.json`, не попадают в историю.
    let torrentNetworkOverrides: TorrentNetworkOverrides?
    /// Secret-free plan for selective ZIP/ZIP64 archive extraction.
    let archivePlan: ArchiveExtractionPlan?

    init(
        accountID: String,
        remoteName: String,
        publicKey: String? = nil,
        providerID: ProviderID = .yandexDisk,
        engineID: DownloadEngineKind? = nil,
        resourceType: LinkResourceType? = nil,
        sourcePath: String,
        name: String,
        isDirectory: Bool,
        expectedSize: Int64?,
        destinationURL: URL,
        allowOverwrite: Bool,
        metadata: [String: String] = [:],
        transientSourceURL: URL? = nil,
        torrent: TorrentJobInfo? = nil,
        torrentData: Data? = nil,
        torrentSourceJobID: UUID? = nil,
        torrentNetworkOverrides: TorrentNetworkOverrides? = nil,
        direction: JobDirection = .download,
        destinationRemotePath: String = "",
        externalDestination: ExternalDownloadDestination? = nil,
        archivePlan: ArchiveExtractionPlan? = nil
    ) {
        self.accountID = accountID
        self.remoteName = remoteName
        self.publicKey = publicKey
        self.providerID = providerID
        self.engineID = engineID ?? Self.defaultEngine(providerID: providerID, publicKey: publicKey)
        self.resourceType = resourceType ?? (isDirectory ? .folder : .file)
        self.direction = direction
        self.destinationRemotePath = destinationRemotePath
        self.sourcePath = sourcePath
        self.name = name
        self.isDirectory = isDirectory
        self.expectedSize = expectedSize
        self.destinationURL = destinationURL
        self.externalDestination = externalDestination
        self.allowOverwrite = allowOverwrite
        self.metadata = metadata
        self.transientSourceURL = transientSourceURL
        self.torrent = torrent
        self.torrentData = torrentData
        self.torrentSourceJobID = torrentSourceJobID
        self.torrentNetworkOverrides = torrentNetworkOverrides
        self.archivePlan = archivePlan
    }

    static func defaultEngine(
        providerID: ProviderID,
        publicKey: String?
    ) -> DownloadEngineKind {
        if publicKey != nil {
            return .publicHTTP
        }
        if providerID == .media {
            return .ytdlp
        }
        if providerID == .p2pShare {
            return .p2pShare
        }
        if providerID == .torrent {
            return .torrent
        }
        if providerID == .http {
            return .aria2
        }
        if [.googleDrive, .dropbox, .oneDrive].contains(providerID) {
            return .cloudPublic
        }
        return .rclone
    }

    init(
        accountID: String,
        remote: RemoteConnection,
        item: RemoteFile,
        sourcePath: String,
        destinationDirectory: URL,
        allowOverwrite: Bool
    ) {
        self.init(
            accountID: accountID,
            remoteName: remote.name,
            sourcePath: sourcePath,
            name: item.name,
            isDirectory: item.isDir,
            expectedSize: item.isDir ? nil : item.size,
            destinationURL: destinationDirectory.appendingPathComponent(item.name, isDirectory: item.isDir),
            allowOverwrite: allowOverwrite
        )
    }

    init(
        publicKey: String,
        entry: PublicLinkEntry,
        destinationDirectory: URL,
        allowOverwrite: Bool
    ) {
        let safeName = PublicURLPolicy.safeLocalName(entry.name)
        var metadata: [String: String] = [:]
        if !entry.isDirectory {
            if let md5 = entry.md5, !md5.isEmpty {
                metadata["md5"] = md5
            }
            if let sha256 = entry.sha256, !sha256.isEmpty {
                metadata["sha256"] = sha256
            }
        }
        self.init(
            accountID: "public",
            remoteName: "",
            publicKey: publicKey,
            providerID: .yandexDisk,
            engineID: .publicHTTP,
            resourceType: entry.isDirectory ? .folder : .file,
            sourcePath: entry.apiPath,
            name: entry.name,
            isDirectory: entry.isDirectory,
            expectedSize: entry.isDirectory ? nil : entry.size,
            destinationURL: destinationDirectory.appendingPathComponent(safeName, isDirectory: entry.isDirectory),
            allowOverwrite: allowOverwrite,
            metadata: metadata
        )
    }

    /// Upload request: copies a local file or folder into the current remote
    /// directory. The original local item is never moved or deleted.
    init(
        uploadSourceURL: URL,
        accountID: String,
        remoteName: String,
        providerID: ProviderID,
        engineID: DownloadEngineKind,
        destinationRemotePath: String,
        name: String,
        isDirectory: Bool,
        expectedSize: Int64?,
        allowOverwrite: Bool
    ) {
        self.init(
            accountID: accountID,
            remoteName: remoteName,
            providerID: providerID,
            engineID: engineID,
            resourceType: isDirectory ? .folder : .file,
            sourcePath: uploadSourceURL.path,
            name: name,
            isDirectory: isDirectory,
            expectedSize: expectedSize,
            destinationURL: uploadSourceURL,
            allowOverwrite: allowOverwrite,
            direction: .upload,
            destinationRemotePath: destinationRemotePath
        )
    }

    /// Повторная загрузка в тот же путь. Пользователь уже явно запросил повтор.
    init(
        job: DownloadJob,
        torrentSourceJobID: UUID? = nil,
        archivePlan: ArchiveExtractionPlan? = nil
    ) {
        var metadata = job.metadata
        if job.engineID == .torrent {
            // Повтор/повторное скачивание явно разрешает продолжить
            // существующую control-сессию aria2.
            metadata["torrentResume"] = "true"
        } else if job.engineID == .archiveExtract {
            metadata.removeValue(forKey: "archiveResume")
        }
        self.init(
            accountID: job.accountID,
            remoteName: job.remoteName,
            publicKey: job.publicKey,
            providerID: job.providerID,
            engineID: job.engineID,
            resourceType: job.resourceType,
            sourcePath: job.sourcePath,
            name: job.name,
            isDirectory: job.isDirectory,
            expectedSize: job.expectedSize,
            destinationURL: job.destinationURL,
            allowOverwrite: job.isUpload
                ? job.allowOverwrite
                : (job.engineID == .p2pShare ? job.allowOverwrite : true),
            metadata: metadata,
            transientSourceURL: job.transientSourceURL,
            torrent: job.torrent,
            torrentSourceJobID: torrentSourceJobID,
            direction: job.direction,
            destinationRemotePath: job.destinationRemotePath,
            externalDestination: job.externalDestination,
            archivePlan: archivePlan
        )
    }

    static func destinationURL(for item: RemoteFile, in directory: URL) -> URL {
        directory.appendingPathComponent(item.name, isDirectory: item.isDir)
    }
}
