import Foundation

/// Универсальный снимок прогресса любого движка.
struct DownloadEngineProgress: Sendable, Equatable {
    let bytes: Int64
    let totalBytes: Int64?
    let speed: Double?
    let eta: TimeInterval?
    /// Этап медиазагрузки (9A). nil для существующих движков.
    let stage: DownloadStage?
    /// Постобработка без точного прогресса (объединение/конвертация).
    let indeterminate: Bool
    /// BitTorrent: отдача, пиры, сиды и статистика раздачи. Для остальных движков nil.
    let uploadSpeed: Double?
    let peerCount: Int?
    let seederCount: Int?
    let uploadedBytes: Int64?
    let seedRatio: Double?
    let torrentPrivacy: TorrentPrivacyModes?
    /// P2P-доставка: фактическое имя, итоговый путь и признак папки,
    /// ставшие известными после расшифровки MANIFEST / финализации.
    let deliveredName: String?
    let deliveredDestinationURL: URL?
    let deliveredIsDirectory: Bool?
    /// Живой маршрут P2P-соединения (LAN vs Direct P2P).
    let p2pRoute: P2PTransportRoute?
    /// Selective archive extraction dual progress metrics.
    let archiveExtractedFiles: Int?
    let archiveTotalFiles: Int?
    let archiveUncompressedWritten: Int64?
    let archiveUncompressedTotal: Int64?
    let archiveCurrentEntry: String?
    /// Network payload bytes transferred while resuming a replaced link (distinct from verificationWireBytes).
    let resumedWireBytes: Int64?

    init(
        bytes: Int64,
        totalBytes: Int64?,
        speed: Double? = nil,
        eta: TimeInterval? = nil,
        stage: DownloadStage? = nil,
        indeterminate: Bool = false,
        uploadSpeed: Double? = nil,
        peerCount: Int? = nil,
        seederCount: Int? = nil,
        uploadedBytes: Int64? = nil,
        seedRatio: Double? = nil,
        torrentPrivacy: TorrentPrivacyModes? = nil,
        deliveredName: String? = nil,
        deliveredDestinationURL: URL? = nil,
        deliveredIsDirectory: Bool? = nil,
        p2pRoute: P2PTransportRoute? = nil,
        archiveExtractedFiles: Int? = nil,
        archiveTotalFiles: Int? = nil,
        archiveUncompressedWritten: Int64? = nil,
        archiveUncompressedTotal: Int64? = nil,
        archiveCurrentEntry: String? = nil,
        resumedWireBytes: Int64? = nil
    ) {
        self.bytes = bytes
        self.totalBytes = totalBytes
        self.speed = speed
        self.eta = eta
        self.stage = stage
        self.indeterminate = indeterminate
        self.uploadSpeed = uploadSpeed
        self.peerCount = peerCount
        self.seederCount = seederCount
        self.uploadedBytes = uploadedBytes
        self.seedRatio = seedRatio
        self.torrentPrivacy = torrentPrivacy
        self.deliveredName = deliveredName
        self.deliveredDestinationURL = deliveredDestinationURL
        self.deliveredIsDirectory = deliveredIsDirectory
        self.p2pRoute = p2pRoute
        self.archiveExtractedFiles = archiveExtractedFiles
        self.archiveTotalFiles = archiveTotalFiles
        self.archiveUncompressedWritten = archiveUncompressedWritten
        self.archiveUncompressedTotal = archiveUncompressedTotal
        self.archiveCurrentEntry = archiveCurrentEntry
        self.resumedWireBytes = resumedWireBytes
    }
}

enum DownloadEngineError: LocalizedError, Equatable {
    case unsupportedEngine
    case missingPublicKey
    case rcloneTimedOut
    case rcloneFailed(String)
    /// Stable, non-localized permission failure for uploads. The manager keys
    /// reconnect UI off this case instead of matching English error text.
    case uploadPermissionDenied
    case pausedByUser

    var errorDescription: String? {
        switch self {
        case .unsupportedEngine:
            L10n.t("No download engine is available for this task.")
        case .missingPublicKey:
            L10n.t("Public link is not specified.")
        case .rcloneTimedOut:
            L10n.t("rclone did not complete the download in time.")
        case .rcloneFailed(let message):
            message.isEmpty
                ? L10n.t("rclone exited with an error.")
                : message
        case .uploadPermissionDenied:
            L10n.t("Uploading is not allowed for this account. Reconnect it and grant write access.")
        case .pausedByUser:
            L10n.t("Download paused.")
        }
    }
}

/// Движок выполняет одно задание. Очередь, история, отмена Task и прогресс
/// остаются ответственностью DownloadManager.
@MainActor
protocol DownloadEngine {
    var kind: DownloadEngineKind { get }
    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws

    /// Вызывается, если задание отменено до запуска. Для большинства
    /// движков ничего делать не нужно.
    func cancelQueued(job: DownloadJob) async

    /// Вызывается при штатном завершении приложения (перезагрузка Mac / Cmd+Q),
    /// чтобы движок успел сохранить чекпоинты и не трактовал остановку как
    /// пользовательскую отмену с удалением временных данных докачки.
    func prepareForTermination() async

    /// Вызывается при удалении терминального задания из истории (или очистке
    /// истории), чтобы движок удалил приватные временные каталоги докачки.
    func cleanupRemovedJob(_ job: DownloadJob)
}

extension DownloadEngine {
    func cancelQueued(job: DownloadJob) async {}
    func prepareForTermination() async {}
    func cleanupRemovedJob(_ job: DownloadJob) {}
}

/// Движки, которые поддерживают паузу без потери уже полученных данных.
/// DownloadManager вызывает pause, затем дожидается завершения задачи.
@MainActor
protocol PausableDownloadEngine: DownloadEngine {
    func pause(jobID: UUID) async
}

/// Движки, поддерживающие явную остановку этапа раздачи (seeding) без ошибки.
@MainActor
protocol SeedingStoppableEngine: DownloadEngine {
    func stopSeeding(jobID: UUID) async
}

/// Движок прямой P2P-передачи с приватным 6-часовым состоянием возобновления
/// и оперативным хранилищем `#secret` в памяти.
@MainActor
protocol P2PResumableEngine: PausableDownloadEngine {
    func hasResumableState(jobID: UUID) -> Bool
    func storeSecret(from url: URL, for jobID: UUID)
    func cleanupState(jobID: UUID)
}
