import Foundation

enum DownloadHistoryStoreError: LocalizedError {
    case cannotEncode
    case cannotWrite

    var errorDescription: String? {
        switch self {
        case .cannotEncode: L10n.t("Could not encode download history JSON.")
        case .cannotWrite: L10n.t("Could not write download history.")
        }
    }
}

/// Формат истории на диске. Токены, временные пути конфигурации и
/// текущая скорость сюда не попадают.
struct PersistedDownloadJob: Codable, Sendable {
    let id: UUID
    let accountID: String
    let remoteName: String
    let publicKey: String?
    let providerID: ProviderID
    let engineID: DownloadEngineKind
    let resourceType: LinkResourceType
    /// Upload direction is persisted explicitly. Jobs written before this
    /// field decode as downloads, so old history never becomes uploads.
    let direction: JobDirection
    /// Remote destination path for upload jobs. Empty for downloads.
    let destinationRemotePath: String
    let sourcePath: String
    let name: String
    let isDirectory: Bool
    let localPath: String
    let externalDestination: ExternalDownloadDestination?
    let expectedSize: Int64?
    let allowOverwrite: Bool
    let metadata: [String: String]
    let status: DownloadStatus
    let addedAt: Date
    let startedAt: Date?
    let completedAt: Date?
    let bytesDownloaded: Int64
    let totalBytes: Int64?
    let errorMessage: String?
    /// Торрент-параметры (без tracker passkeys и RPC-секретов).
    /// nil для всех остальных типов заданий.
    let torrent: TorrentJobInfo?
    let archiveExtractedFiles: Int?
    let archiveTotalFiles: Int?
    let archiveUncompressedWritten: Int64?
    let archiveUncompressedTotal: Int64?
    let archiveEntryPaths: [String]?
    /// Версия записи. Старые файлы без поля считаются версией 1.
    let schemaVersion: Int

    static let currentSchemaVersion = 5

    private enum CodingKeys: String, CodingKey {
        case id, accountID, remoteName, publicKey, providerID, engineID, resourceType
        case direction, destinationRemotePath
        case sourcePath, name, isDirectory, localPath, externalDestination
        case expectedSize, allowOverwrite, metadata, status, addedAt, startedAt, completedAt
        case bytesDownloaded, totalBytes, errorMessage, torrent, schemaVersion
        case archiveExtractedFiles, archiveTotalFiles, archiveUncompressedWritten, archiveUncompressedTotal, archiveEntryPaths
    }

    /// Protect the persistence boundary as well as the browser handoff. Old
    /// records may carry the entire address bar in either field.
    private static func safeSources(
        id: UUID, engine: DownloadEngineKind, source: String, metadata: [String: String]
    ) -> (String, [String: String]) {
        guard engine == .webkit || metadata["browserDownload"] == "true" else {
            return (source, metadata)
        }
        var safe = metadata
        safe["sourcePage"] = metadata["sourcePage"].flatMap(DownloadHistorySource.browserPageURL)?.absoluteString
        if metadata["browserStaticDirectURL"] == "true" {
            // Never turn a filtered landing page into a retryable direct URL.
            if DownloadHistorySource.websiteURL(source) != nil { return (source, safe) }
            safe.removeValue(forKey: "browserStaticDirectURL")
        }
        let safePath = DownloadHistorySource.browserPageURL(source)?.absoluteString
        return (safePath ?? "browser-session:\(id.uuidString)", safe)
    }

    init(job: DownloadJob) {
        self.id = job.id
        self.accountID = job.accountID
        self.remoteName = job.remoteName
        self.publicKey = job.publicKey
        self.providerID = job.providerID
        self.engineID = job.engineID
        self.resourceType = job.resourceType
        self.direction = job.direction
        self.destinationRemotePath = job.destinationRemotePath
        (sourcePath, metadata) = Self.safeSources(
            id: job.id, engine: job.engineID, source: job.sourcePath, metadata: job.metadata
        )
        self.name = job.name
        self.isDirectory = job.isDirectory
        self.localPath = job.destinationURL.path
        self.externalDestination = job.externalDestination
        self.expectedSize = job.expectedSize
        self.allowOverwrite = job.allowOverwrite
        self.status = job.status
        self.addedAt = job.addedAt
        self.startedAt = job.startedAt
        self.completedAt = job.completedAt
        self.bytesDownloaded = job.bytesDownloaded
        self.totalBytes = job.totalBytes
        self.errorMessage = job.errorMessage
        self.torrent = job.torrent
        self.archiveExtractedFiles = job.archiveExtractedFiles
        self.archiveTotalFiles = job.archiveTotalFiles
        self.archiveUncompressedWritten = job.archiveUncompressedWritten
        self.archiveUncompressedTotal = job.archiveUncompressedTotal
        self.archiveEntryPaths = job.archiveEntryPaths
        self.schemaVersion = Self.currentSchemaVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? ""
        remoteName = try container.decodeIfPresent(String.self, forKey: .remoteName) ?? ""
        publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey)
        providerID = try container.decodeIfPresent(ProviderID.self, forKey: .providerID) ?? .yandexDisk
        engineID = try container.decodeIfPresent(DownloadEngineKind.self, forKey: .engineID)
            ?? (providerID == .media
                ? .ytdlp
                : (providerID == .p2pShare
                    ? .p2pShare
                    : (providerID == .torrent
                        ? .torrent
                        : (providerID == .http ? .aria2 : (publicKey == nil ? .rclone : .publicHTTP)))))
        isDirectory = try container.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
        resourceType = try container.decodeIfPresent(LinkResourceType.self, forKey: .resourceType)
            ?? (isDirectory ? .folder : .file)
        direction = try container.decodeIfPresent(JobDirection.self, forKey: .direction) ?? .download
        destinationRemotePath = try container.decodeIfPresent(String.self, forKey: .destinationRemotePath) ?? ""
        (sourcePath, metadata) = Self.safeSources(
            id: id, engine: engineID,
            source: try container.decodeIfPresent(String.self, forKey: .sourcePath) ?? "",
            metadata: try container.decodeIfPresent([String: String].self, forKey: .metadata) ?? [:]
        )
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        localPath = try container.decode(String.self, forKey: .localPath)
        externalDestination = try container.decodeIfPresent(ExternalDownloadDestination.self, forKey: .externalDestination)
        expectedSize = try container.decodeIfPresent(Int64.self, forKey: .expectedSize)
        allowOverwrite = try container.decodeIfPresent(Bool.self, forKey: .allowOverwrite) ?? true
        status = try container.decode(DownloadStatus.self, forKey: .status)
        addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        bytesDownloaded = try container.decodeIfPresent(Int64.self, forKey: .bytesDownloaded) ?? 0
        totalBytes = try container.decodeIfPresent(Int64.self, forKey: .totalBytes)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        torrent = try container.decodeIfPresent(TorrentJobInfo.self, forKey: .torrent)
        archiveExtractedFiles = try container.decodeIfPresent(Int.self, forKey: .archiveExtractedFiles)
        archiveTotalFiles = try container.decodeIfPresent(Int.self, forKey: .archiveTotalFiles)
        archiveUncompressedWritten = try container.decodeIfPresent(Int64.self, forKey: .archiveUncompressedWritten)
        archiveUncompressedTotal = try container.decodeIfPresent(Int64.self, forKey: .archiveUncompressedTotal)
        archiveEntryPaths = try container.decodeIfPresent([String].self, forKey: .archiveEntryPaths)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }
}

extension DownloadJob {
    var persisted: PersistedDownloadJob {
        PersistedDownloadJob(job: self)
    }

    init(persisted: PersistedDownloadJob) {
        self.init(
            id: persisted.id,
            accountID: persisted.accountID,
            remoteName: persisted.remoteName,
            publicKey: persisted.publicKey,
            providerID: persisted.providerID,
            engineID: persisted.engineID,
            resourceType: persisted.resourceType,
            sourcePath: persisted.sourcePath,
            name: persisted.name,
            isDirectory: persisted.isDirectory,
            destinationURL: URL(fileURLWithPath: persisted.localPath),
            expectedSize: persisted.expectedSize,
            allowOverwrite: persisted.allowOverwrite,
            addedAt: persisted.addedAt,
            metadata: persisted.metadata,
            torrent: persisted.torrent,
            direction: persisted.direction,
            destinationRemotePath: persisted.destinationRemotePath,
            externalDestination: persisted.externalDestination,
            archiveTotalFiles: persisted.archiveTotalFiles,
            archiveUncompressedTotal: persisted.archiveUncompressedTotal,
            archiveEntryPaths: persisted.archiveEntryPaths
        )

        self.status = persisted.status.isUnfinishedAtLaunch ? .interrupted : persisted.status
        self.startedAt = persisted.startedAt
        self.completedAt = persisted.completedAt
        self.bytesDownloaded = persisted.bytesDownloaded
        self.totalBytes = persisted.totalBytes
        self.archiveExtractedFiles = persisted.archiveExtractedFiles
        self.archiveUncompressedWritten = persisted.archiveUncompressedWritten
        self.errorMessage = persisted.errorMessage
        self.speed = nil
        self.eta = nil
    }
}

/// Результат чтения записи истории с исходным незавершённым статусом на диске.
struct LoadedHistoryEntry: Sendable {
    let job: DownloadJob
    let wasUnfinishedAtLaunch: Bool
}

/// Постоянное хранение истории загрузок в приватном JSON.
/// Запись атомарная, повреждённые записи пропускаются поштучно.
struct DownloadHistoryStore: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let directory = ApplicationPaths.dataDirectory()
            self.fileURL = directory.appendingPathComponent("download-history.json")
        }
    }

    func loadWithLaunchStatus() -> [LoadedHistoryEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let entries = rawObject as? [Any] else {
            quarantineCorruptFile()
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var results: [LoadedHistoryEntry] = []
        for entry in entries {
            guard let entryData = try? JSONSerialization.data(withJSONObject: entry) else {
                continue
            }
            if let persisted = try? decoder.decode(PersistedDownloadJob.self, from: entryData) {
                results.append(
                    LoadedHistoryEntry(
                        job: DownloadJob(persisted: persisted),
                        wasUnfinishedAtLaunch: persisted.status.isUnfinishedAtLaunch
                    )
                )
            }
        }
        return results
    }

    func load() -> [DownloadJob] {
        loadWithLaunchStatus().map(\.job)
    }

    func save(_ jobs: [DownloadJob]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let records = jobs.map(\.persisted)
        guard let data = try? encoder.encode(records) else {
            throw DownloadHistoryStoreError.cannotEncode
        }

        do {
            try SecureFiles.writePrivateAtomic(data, to: fileURL)
        } catch {
            throw DownloadHistoryStoreError.cannotWrite
        }
    }

    private func quarantineCorruptFile() {
        let timestamp = Int(Date().timeIntervalSince1970)
        let backup = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("download-history.corrupt-\(timestamp).json")
        try? FileManager.default.moveItem(at: fileURL, to: backup)
    }
}
