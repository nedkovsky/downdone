import AppKit
import Combine
import Foundation
import Network

struct RcloneProgressSnapshot: Sendable, Equatable {
    let bytes: Int64
    let totalBytes: Int64?
    let speed: Double?
    let eta: TimeInterval?
}

/// Разбирает JSON-логи rclone (`--use-json-log`) и извлекает только stats.
/// Строки логов буферизуются по переводу строки, секреты не читаются и не логируются.
final class RcloneStatsParser: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ data: Data, onStats: @Sendable (RcloneProgressSnapshot) -> Void) {
        lock.lock()
        buffer.append(data)

        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            if !line.isEmpty {
                lines.append(Data(line))
            }
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        lock.unlock()

        for line in lines {
            parse(line, onStats: onStats)
        }
    }

    func flush(onStats: @Sendable (RcloneProgressSnapshot) -> Void) {
        lock.lock()
        let remaining = buffer
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()

        if !remaining.isEmpty {
            parse(remaining, onStats: onStats)
        }
    }

    private func parse(_ line: Data, onStats: @Sendable (RcloneProgressSnapshot) -> Void) {
        guard let envelope = try? JSONDecoder().decode(RcloneLogEnvelope.self, from: line),
              let stats = envelope.stats else {
            return
        }

        let total = stats.totalBytes.flatMap { $0 > 0 ? $0 : nil }
        let speed = stats.speed.flatMap { $0 > 0 ? $0 : nil }
        let eta = stats.eta.flatMap { $0 >= 0 ? $0 : nil }

        onStats(
            RcloneProgressSnapshot(
                bytes: max(0, stats.bytes ?? 0),
                totalBytes: total,
                speed: speed,
                eta: eta
            )
        )
    }
}

/// Достаёт понятное сообщение из JSON-логов rclone. Секреты дополнительно вычищаются.
enum DownloadErrorParser {
    static func message(fromJSONLogs raw: String) -> String? {
        var messages: [String] = []

        for line in raw.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let log = try? JSONDecoder().decode(RcloneLogEnvelope.self, from: data),
                  log.stats == nil,
                  let message = log.msg,
                  !message.isEmpty else {
                continue
            }

            let level = (log.level ?? "").lowercased()
            if ["error", "critical", "fatal", "notice", "warning"].contains(level) {
                messages.append(message)
            }
        }

        guard !messages.isEmpty else { return nil }
        let combined = messages.suffix(3).joined(separator: "\n")
        let sanitized = RcloneService.sanitizedErrorMessage(combined)
        return sanitized.isEmpty ? nil : sanitized
    }
}

private struct RcloneLogEnvelope: Decodable {
    let level: String?
    let msg: String?
    let stats: RcloneStatsPayload?
}

private struct RcloneStatsPayload: Decodable {
    let bytes: Int64?
    let totalBytes: Int64?
    let speed: Double?
    let eta: Double?
}

final class LatestSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: RcloneProgressSnapshot?

    func set(_ snapshot: RcloneProgressSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    func get() -> RcloneProgressSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }
}

final class NetworkConnectivityMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.denbych.DownDone.networkMonitor")
    private let lock = NSLock()
    private var isStarted = false
    private var isStopped = false
    private var hasReceivedInitialPath = false
    private var currentSatisfied = true
    private var sawUnsatisfied = false
    private var lastRestoredAt: Date?
    private var onRestored: (@MainActor @Sendable () -> Void)?
    private var onLost: (@MainActor @Sendable () -> Void)?

    var isSatisfied: Bool {
        lock.withLock { currentSatisfied }
    }

    func wasRestored(since date: Date?) -> Bool {
        guard let date else { return false }
        return lock.withLock {
            guard let lastRestoredAt else { return false }
            return lastRestoredAt >= date
        }
    }

    func start(
        onRestored: @escaping @MainActor @Sendable () -> Void,
        onLost: @escaping @MainActor @Sendable () -> Void
    ) {
        lock.lock()
        guard !isStarted, !isStopped else {
            lock.unlock()
            return
        }
        isStarted = true
        self.onRestored = onRestored
        self.onLost = onLost
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(status: path.status)
        }
        monitor.start(queue: queue)
    }

    func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        onRestored = nil
        onLost = nil
        lock.unlock()
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }

    private func handlePathUpdate(status: NWPath.Status) {
        let satisfiedNow = (status == .satisfied)
        enum Event {
            case restored(@MainActor @Sendable () -> Void)
            case lost(@MainActor @Sendable () -> Void)
            case none
        }

        let event: Event = lock.withLock {
            guard !isStopped else { return .none }
            if !hasReceivedInitialPath {
                hasReceivedInitialPath = true
                currentSatisfied = satisfiedNow
                if !satisfiedNow {
                    sawUnsatisfied = true
                }
                return .none
            }

            let wasSatisfied = currentSatisfied
            currentSatisfied = satisfiedNow
            if !satisfiedNow {
                sawUnsatisfied = true
                if wasSatisfied, let onLost {
                    return .lost(onLost)
                }
                return .none
            }

            if sawUnsatisfied || !wasSatisfied {
                sawUnsatisfied = false
                lastRestoredAt = Date()
                if let onRestored {
                    return .restored(onRestored)
                }
            }
            return .none
        }

        switch event {
        case .restored(let handler):
            Task { @MainActor in
                handler()
            }
        case .lost(let handler):
            Task { @MainActor in
                handler()
            }
        case .none:
            break
        }
    }

    deinit {
        stop()
    }
}

/// Результат поиска существующей торрент-сессии в выбранной папке назначения.
enum TorrentExistingSessionMatch: Equatable, Sendable {
    case matchingJob(DownloadJob)
    case externalControlFile(URL)
    case conflictingControlFile(URL)
}

enum PostDownloadAction: Equatable, Sendable {
    case sleep
    case quit
    case sleepAndQuit
}

struct PendingPostDownloadAction: Equatable, Sendable {
    let action: PostDownloadAction
    let secondsRemaining: Int
}

protocol SpaceDownloadSession: Actor {
    nonisolated var downloadSpaceId: String { get }
    func downloadFile(itemId: String, destination: URL, expectedContentVersion: String?,
                      onProgress: @escaping @Sendable (SpaceFileDownloadEvent) -> Void) -> String?
    func pauseDownload(transferId: String)
}

extension SharedSpaceGuestSession: SpaceDownloadSession {}
extension SharedSpaceHostSession: SpaceDownloadSession {}

@MainActor
final class DownloadManager: ObservableObject {
    typealias ServiceProvider = (String) async throws -> RcloneService
    typealias LeaseAwareServiceProvider = RcloneDownloadEngine.LeaseAwareServiceProvider

    @Published private(set) var jobs: [DownloadJob] = []
    @Published private(set) var historySaveError: String?
    @Published var preventSleepDuringDownloads: Bool {
        didSet {
            UserDefaults.standard.set(preventSleepDuringDownloads, forKey: Self.preventSleepDefaultsKey)
            updateSleepAssertion()
        }
    }
    @Published var sleepAfterDownloads: Bool = false {
        didSet {
            if sleepAfterDownloads {
                postDownloadActionError = nil
            }
            updateSleepAssertion()
            reconcilePendingPostDownloadAction()
        }
    }
    @Published var quitAfterDownloads: Bool {
        didSet {
            UserDefaults.standard.set(quitAfterDownloads, forKey: Self.quitAfterDownloadsDefaultsKey)
            if quitAfterDownloads {
                postDownloadActionError = nil
            }
            reconcilePendingPostDownloadAction()
        }
    }
    @Published private(set) var pendingPostDownloadAction: PendingPostDownloadAction?
    @Published var postDownloadActionError: String?

    var onPostDownloadQuit: (@MainActor () -> Void)?

    private static let preventSleepDefaultsKey = "DownDone.preventSleepDuringDownloads"
    private static let quitAfterDownloadsDefaultsKey = "DownDone.quitAfterDownloads"
    static let maxNetworkAutoRetries = 3

    let maxConcurrentDownloads: Int
    @Published private(set) var maxConcurrentTorrentDownloads: Int
    private let historyStore: DownloadHistoryStore
    private let torrentStore: TorrentSessionStore
    private let archivePlanStore: ArchiveExtractionPlanStore
    private let engines: [DownloadEngineKind: any DownloadEngine]
    private let sleepPreventer = SleepPreventer()
    private let networkMonitor = NetworkConnectivityMonitor()
    private let networkRetryDebounceSeconds: TimeInterval
    private let mountedDisks: () -> [LocalDisk]
    private var diskMonitoring: AnyCancellable?
    private var disconnectedJobs: Set<UUID> = []
    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    private var terminalWaiters: [UUID: [CheckedContinuation<DownloadJob?, Never>]] = [:]
    private var spaceSessions: [UUID: any SpaceDownloadSession] = [:]
    private var lanCancellations: [UUID: @MainActor () async -> Void] = [:]
    private var cancellationRequested: Set<UUID> = []
    private var resumedFromPauseJobIDs: Set<UUID> = []
    private(set) var pendingNetworkRetryJobIDs: Set<UUID> = []
    private(set) var networkAutoRetryCounts: [UUID: Int] = [:]
    private var networkRetryDebounceTask: Task<Void, Never>?
    private var lastHistorySave: Date = .distantPast
    private var speedSamples: [UUID: SpeedSample] = [:]
    private var isShuttingDown = false
    private var batchHadCompletion = false
    private var postDownloadCountdownTask: Task<Void, Never>?
    private let postDownloadCountdownSeconds: Int
    private let systemSleepHandler: @MainActor () -> Bool
    private let appQuitHandler: (@MainActor () -> Void)?
    private let historySaveHook: (([DownloadJob]) throws -> Void)?
    private var activeReplacementGenerations: [UUID: UInt64] = [:]
    private var jobReplacementGenerations: [UUID: UInt64] = [:]
    private var nextReplacementGeneration: UInt64 = 0
    private var boundBrowserReplacementTargets: [UUID: (jobID: UUID, generation: UInt64, expectedFilename: String)] = [:]

    private struct SpeedSample {
        let date: Date
        let bytes: Int64
        let speed: Double?
    }

    private static let historySaveInterval: TimeInterval = 10

    init(
        maxConcurrentDownloads: Int = 1,
        historyStore: DownloadHistoryStore = DownloadHistoryStore(),
        rcloneEngine: (any DownloadEngine)? = nil,
        iCloudEngine: (any DownloadEngine)? = nil,
        publicEngine: PublicDownloadEngine = PublicDownloadEngine(),
        aria2Engine: (any DownloadEngine)? = nil,
        cloudPublicEngine: (any DownloadEngine)? = nil,
        webKitEngine: (any DownloadEngine)? = nil,
        ytdlpEngine: (any DownloadEngine)? = nil,
        torrentEngine: (any DownloadEngine)? = nil,
        p2pEngine: (any DownloadEngine)? = nil,
        archiveExtractEngine: (any DownloadEngine)? = nil,
        torrentStore: TorrentSessionStore = TorrentSessionStore(),
        archivePlanStore: ArchiveExtractionPlanStore = .shared,
        maxConcurrentTorrentDownloads: Int? = nil,
        leaseAwareServiceProvider: LeaseAwareServiceProvider? = nil,
        networkRetryDebounceSeconds: TimeInterval = 2.0,
        mountedDisks: @escaping () -> [LocalDisk] = LocalStorage.mountedDisks,
        historySaveHook: (([DownloadJob]) throws -> Void)? = nil,
        postDownloadCountdownSeconds: Int = 15,
        systemSleepHandler: @escaping @MainActor () -> Bool = { SystemPowerControl.sleepSystem() },
        appQuitHandler: (@MainActor () -> Void)? = nil,
        serviceProvider: @escaping ServiceProvider
    ) {
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.historyStore = historyStore
        self.historySaveHook = historySaveHook
        self.postDownloadCountdownSeconds = max(0, postDownloadCountdownSeconds)
        self.systemSleepHandler = systemSleepHandler
        self.appQuitHandler = appQuitHandler
        self.torrentStore = torrentStore
        self.archivePlanStore = archivePlanStore
        self.mountedDisks = mountedDisks
        self.networkRetryDebounceSeconds = max(0, networkRetryDebounceSeconds)
        self.preventSleepDuringDownloads = (UserDefaults.standard.object(forKey: Self.preventSleepDefaultsKey) as? Bool) ?? true
        self.quitAfterDownloads = UserDefaults.standard.bool(forKey: Self.quitAfterDownloadsDefaultsKey)
        self.maxConcurrentTorrentDownloads = TorrentSettings.clampConcurrency(
            maxConcurrentTorrentDownloads ?? TorrentSettings.load().maxConcurrentDownloads
        )
        let resolvedRcloneEngine: any DownloadEngine = if let rcloneEngine {
            rcloneEngine
        } else if let leaseAwareServiceProvider {
            RcloneDownloadEngine(leaseAwareServiceProvider: leaseAwareServiceProvider)
        } else {
            RcloneDownloadEngine(serviceProvider: serviceProvider)
        }
        var engines: [DownloadEngineKind: any DownloadEngine] = [
            .rclone: resolvedRcloneEngine,
            .publicHTTP: PublicDownloadEngineAdapter(engine: publicEngine),
            .aria2: aria2Engine ?? Aria2DownloadEngine(),
            .torrent: torrentEngine ?? TorrentDownloadEngine(store: torrentStore),
            .p2pShare: p2pEngine ?? P2PDownloadEngine(),
            .archiveExtract: archiveExtractEngine ?? ArchiveExtractionDownloadEngine(planStore: archivePlanStore, mountedDisks: mountedDisks)
        ]
        if let iCloudEngine {
            engines[.iCloudDrive] = iCloudEngine
        }
        if let cloudPublicEngine {
            engines[.cloudPublic] = cloudPublicEngine
        }
        if let webKitEngine {
            engines[.webkit] = webKitEngine
        }
        if let ytdlpEngine {
            engines[.ytdlp] = ytdlpEngine
        }
        self.engines = engines

        let loadedEntries = historyStore.loadWithLaunchStatus()
        var initialJobs: [DownloadJob] = []
        var promotedAnyUnfinished = false
        initialJobs.reserveCapacity(loadedEntries.count)
        for entry in loadedEntries {
            var job = entry.job
            if entry.wasUnfinishedAtLaunch, job.externalDestination != nil {
                job.status = .waitingForDrive
                job.completedAt = nil
                job.errorMessage = nil
                promotedAnyUnfinished = true
            } else if entry.wasUnfinishedAtLaunch,
                      Self.isRecoverableAtLaunch(job, torrentStore: torrentStore, archivePlanStore: archivePlanStore, engines: engines) {
                job.status = .paused
                job.completedAt = nil
                job.errorMessage = nil
                job.stage = nil
                job.speed = nil
                job.eta = nil
                job.uploadSpeed = nil
                job.peerCount = nil
                job.seederCount = nil
                job.uploadedBytes = nil
                job.seedRatio = nil
                job.torrentPrivacy = nil
                job.p2pRoute = nil
                promotedAnyUnfinished = true
            }
            initialJobs.append(job)
        }
        self.jobs = initialJobs
        if promotedAnyUnfinished {
            persistHistory(force: true)
        }

        let center = NSWorkspace.shared.notificationCenter
        diskMonitoring = Publishers.Merge3(
            center.publisher(for: NSWorkspace.didMountNotification),
            center.publisher(for: NSWorkspace.didUnmountNotification),
            center.publisher(for: NSWorkspace.didRenameVolumeNotification)
        ).sink { [weak self] _ in
            Task { @MainActor in self?.refreshMountedDisks() }
        }
        if initialJobs.contains(where: { $0.status == .waitingForDrive }) {
            Task { [weak self] in self?.startNextIfNeeded() }
        }

        networkMonitor.start(
            onRestored: { [weak self] in
                self?.handleNetworkRestored()
            },
            onLost: { [weak self] in
                self?.handleNetworkLost()
            }
        )
    }

    deinit {
        networkMonitor.stop()
    }

    // MARK: - Derived state

    var activeJobs: [DownloadJob] {
        jobs.filter { $0.status.isActive }
    }

    var queuedJobs: [DownloadJob] {
        jobs.filter { $0.status == .queued || $0.status == .waitingForDrive }
    }

    var pausedJobs: [DownloadJob] {
        jobs.filter { $0.status == .paused }
    }

    var completedJobs: [DownloadJob] {
        jobs
            .filter { $0.status == .completed }
            .sorted { $0.historyDate > $1.historyDate }
    }

    /// Вся история: успешные, ошибки, отменённые и прерванные загрузки.
    var historyJobs: [DownloadJob] {
        jobs
            .filter { $0.status.isTerminal }
            .sorted { $0.historyDate > $1.historyDate }
    }

    /// Проблемы текущего сеанса. Прерванные задания после перезапуска
    /// показываются в истории, а не в блоке «Требуют внимания».
    /// Старые `.failed`/`.cancelled` записи скрываются, если существует
    /// более свежее задание с тем же `destinationURL` (активное, в очереди,
    /// на паузе, завершённое или новая неудачная попытка), чтобы при повторе
    /// не появлялись дублирующие карточки.
    var attentionJobs: [DownloadJob] {
        let enumerated = Array(jobs.enumerated())
        return enumerated.compactMap { index, job in
            guard job.status == .failed || job.status == .cancelled else { return nil }
            let isSuperseded = enumerated.contains { otherIndex, other in
                guard other.id != job.id else { return false }
                guard Self.sameTransferIdentity(job, other) else { return false }
                if other.addedAt != job.addedAt {
                    return other.addedAt > job.addedAt
                }
                return otherIndex > index
            }
            return isSuperseded ? nil : job
        }
    }

    /// A download's identity is its local destination. An upload additionally
    /// includes direction, account, and remote destination, so uploading the
    /// same local folder to two clouds/folders keeps two distinct cards and
    /// never hides or removes the other's failure.
    private static func sameTransferIdentity(_ lhs: DownloadJob, _ rhs: DownloadJob) -> Bool {
        guard lhs.isUpload == rhs.isUpload else { return false }
        guard lhs.destinationURL.standardizedFileURL.path
            == rhs.destinationURL.standardizedFileURL.path else { return false }
        guard lhs.isUpload else { return true }
        return lhs.accountID == rhs.accountID
            && lhs.remoteName == rhs.remoteName
            && lhs.destinationRemotePath == rhs.destinationRemotePath
    }

    var currentJob: DownloadJob? {
        activeJobs.first ?? queuedJobs.first ?? pausedJobs.first
    }

    var hasOngoingJobs: Bool {
        currentJob != nil
    }

    var activeOrQueuedCount: Int {
        activeJobs.count + queuedJobs.count + pausedJobs.count
    }

    /// Все незавершённые загрузки в порядке отображения: активные, пауза, очередь.
    var ongoingJobs: [DownloadJob] {
        activeJobs + pausedJobs + queuedJobs
    }

    /// Суммарная текущая скорость всех активных загрузок (байт/с).
    var totalDownloadSpeed: Double {
        activeJobs
            .compactMap(\.speed)
            .filter { $0 > 0 && $0.isFinite }
            .reduce(0, +)
    }

    /// Есть ли среди активных заданий хотя бы одно, поддерживающее паузу.
    var hasPausableActiveJobs: Bool {
        activeJobs.contains { canPause($0) }
    }

    var isSleepPrevented: Bool {
        sleepPreventer.isActive
    }

    func hasUnfinishedJobs(accountID: String) -> Bool {
        jobs.contains {
            $0.accountID == accountID && ($0.status == .queued || $0.status == .waitingForDrive || $0.status.isActive)
        }
    }

    // MARK: - Queue control

    @discardableResult
    func enqueue(_ requests: [DownloadRequest]) -> [UUID] {
        guard !requests.isEmpty else { return [] }
        var resultingIDs: [UUID] = []
        var newJobs: [DownloadJob] = []
        let disks = mountedDisks()

        for original in requests {
            var request = original
            if request.externalDestination == nil {
                request.externalDestination = Self.captureExternalDestination(request.destinationURL, disks: disks)
            }
            if let existingPaused = jobs.first(where: { matchesPausedJob($0, request: request) }) {
                if existingPaused.engineID == .p2pShare,
                   let freshURL = request.transientSourceURL,
                   let p2p = engines[.p2pShare] as? any P2PResumableEngine {
                    p2p.storeSecret(from: freshURL, for: existingPaused.id)
                }
                preparePausedJobForResume(existingPaused.id)
                resultingIDs.append(existingPaused.id)
                continue
            }

            if request.engineID == .p2pShare,
               let p2p = engines[.p2pShare] as? any P2PResumableEngine,
               let existingP2P = jobs.last(where: {
                   $0.engineID == .p2pShare
                       && $0.sourcePath == request.sourcePath
                       && ($0.status == .failed || $0.status == .interrupted || $0.status == .paused)
                       && p2p.hasResumableState(jobID: $0.id)
               }) {
                if let freshURL = request.transientSourceURL {
                    p2p.storeSecret(from: freshURL, for: existingP2P.id)
                }
                if existingP2P.status == .paused {
                    preparePausedJobForResume(existingP2P.id)
                } else {
                    _ = performRetry(jobID: existingP2P.id, resetAutoRetryCount: true)
                }
                resultingIDs.append(existingP2P.id)
                continue
            }

            let job = DownloadJob(request: request)
            if job.engineID == .archiveExtract, let plan = request.archivePlan {
                let boundPlan = plan.jobID == job.id
                    ? plan
                    : ArchiveExtractionPlan(
                        jobID: job.id,
                        archiveName: plan.archiveName,
                        archiveParentPath: plan.archiveParentPath,
                        targetDescriptor: plan.targetDescriptor,
                        versionToken: plan.versionToken,
                        fileSize: plan.fileSize,
                        encoding: plan.encoding,
                        comment: plan.comment,
                        centralDirectoryOffset: plan.centralDirectoryOffset,
                        centralDirectorySize: plan.centralDirectorySize,
                        isZip64: plan.isZip64,
                        entries: plan.entries,
                        totalCompressedBytes: plan.totalCompressedBytes,
                        totalUncompressedBytes: plan.totalUncompressedBytes,
                        allowOverwrite: plan.allowOverwrite
                    )
                try? archivePlanStore.save(boundPlan)
            }
            if job.engineID == .torrent {
                if let data = request.torrentData {
                    try? torrentStore.saveSource(job.id, data: data)
                } else if let sourceID = request.torrentSourceJobID,
                          let data = torrentStore.loadSource(sourceID) {
                    try? torrentStore.saveSource(job.id, data: data)
                }
                if let torrent = job.torrent {
                    try? torrentStore.saveManifest(job.id, info: torrent)
                }
                if let overrides = request.torrentNetworkOverrides, !overrides.isEmpty {
                    try? torrentStore.saveNetworkOverrides(job.id, overrides: overrides)
                } else if let sourceID = request.torrentSourceJobID {
                    torrentStore.copyNetworkOverrides(from: sourceID, to: job.id)
                }
            }
            newJobs.append(job)
            resultingIDs.append(job.id)
        }

        if !newJobs.isEmpty {
            jobs.append(contentsOf: newJobs)
        }
        if !resultingIDs.isEmpty {
            cancelPendingPostDownloadAction(disarmSleep: false)
        }
        persistHistory(force: true)
        startNextIfNeeded()
        return resultingIDs
    }

    /// Возвращает true, если активное задание поддерживает честную паузу
    /// без потери прогресса на текущем этапе.
    func canPause(_ job: DownloadJob) -> Bool {
        guard job.status.isActive,
              !job.isUpload,
              !(job.engineID == .rclone && job.externalDestination != nil && !job.isDirectory),
              engines[job.engineID] is any PausableDownloadEngine else {
            return false
        }
        if job.metadata["browserDownload"] == "true" {
            guard job.metadata["browserStaticDirectURL"] == "true",
                  job.metadata["acceptRanges"] != "false" else {
                return false
            }
        }
        switch job.engineID {
        case .ytdlp:
            if job.metadata["mediaLiveMinutes"] != nil { return false }
            if let stage = job.stage,
               [.merging, .converting, .verifying, .finishing].contains(stage) {
                return false
            }
            return true
        case .p2pShare:
            if let stage = job.stage,
               [.verifying, .finishing].contains(stage) {
                return false
            }
            return true
        case .aria2, .cloudPublic:
            return job.metadata["acceptRanges"] != "false"
        case .rclone:
            return job.isDirectory || RcloneDownloadEngine.supportsSingleFileResume(for: job)
        case .torrent:
            return job.stage != .seeding
        default:
            return true
        }
    }

    /// Возвращает true, если торрент-задание находится на этапе раздачи
    /// и может быть штатно остановлено пользователем.
    func canStopSeeding(_ job: DownloadJob) -> Bool {
        job.status.isActive && job.engineID == .torrent && job.stage == .seeding
    }

    /// Штатно завершает этап раздачи (seeding) без ошибки и без отмены задания.
    func stopSeeding(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }),
              canStopSeeding(job),
              let engine = engines[.torrent] as? any SeedingStoppableEngine else {
            return
        }
        Task {
            await engine.stopSeeding(jobID: jobID)
        }
    }

    /// Приостанавливает активное задание, если движок поддерживает паузу,
    /// сохраняет частичные данные и освобождает слот очереди.
    func pause(jobID: UUID) async {
        if spaceSessions[jobID] != nil, let task = runningTasks[jobID] {
            task.cancel()
            await task.value
            return
        }
        guard let job = jobs.first(where: { $0.id == jobID }),
              canPause(job),
              let engine = engines[job.engineID] as? any PausableDownloadEngine else {
            return
        }

        await engine.pause(jobID: jobID)
        if let task = runningTasks[jobID] {
            await task.value
        }
        if !isShuttingDown, let current = jobs.first(where: { $0.id == jobID }), current.status.isActive {
            finishJob(jobID, status: .paused)
        }
    }

    /// Возвращает приостановленное задание в очередь. Частичные данные,
    /// control-файлы и настройки задания сохраняются.
    func resume(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }),
              job.status == .paused else {
            return
        }
        cancelPendingPostDownloadAction(disarmSleep: false)
        preparePausedJobForResume(jobID)
        persistHistory(force: true)
        startNextIfNeeded()
    }

    /// Приостанавливает все активные задания, поддерживающие паузу.
    func pauseAll() async {
        let targets = activeJobs.filter { canPause($0) }.map(\.id)
        for id in targets {
            await pause(jobID: id)
        }
    }

    /// Возвращает в очередь все приостановленные задания.
    func resumeAll() {
        let pausedIDs = pausedJobs.map(\.id)
        guard !pausedIDs.isEmpty else { return }
        cancelPendingPostDownloadAction(disarmSleep: false)
        for id in pausedIDs {
            preparePausedJobForResume(id)
        }
        persistHistory(force: true)
        startNextIfNeeded()
    }

    private func preparePausedJobForResume(_ jobID: UUID) {
        resumedFromPauseJobIDs.insert(jobID)
        updateJob(jobID) { job in
            job.status = .queued
            job.errorMessage = nil
            job.stage = nil
            job.speed = nil
            job.eta = nil
            job.uploadSpeed = nil
            job.peerCount = nil
            job.seederCount = nil
            job.uploadedBytes = nil
            job.seedRatio = nil
            if job.engineID == .torrent {
                job.metadata["torrentResume"] = "true"
            } else if job.engineID == .archiveExtract {
                job.metadata["archiveResume"] = "true"
            }
            job.metadata.removeValue(forKey: "uploadNeedsReconnect")
        }
    }

    func setMaxConcurrentTorrentDownloads(_ value: Int) {
        let clamped = TorrentSettings.clampConcurrency(value)
        guard clamped != maxConcurrentTorrentDownloads else { return }
        maxConcurrentTorrentDownloads = clamped
        startNextIfNeeded()
    }

    func cancel(jobID: UUID) async {
        if let job = jobs.first(where: { $0.id == jobID }), !job.status.isTerminal,
           let space = job.metadata["spaceID"], let item = job.metadata["spaceItem"],
           let version = job.metadata["spaceVersion"] {
            cancellationRequested.insert(jobID)
            if let task = runningTasks[jobID] {
                task.cancel()
                await task.value
            }
            SpaceFileDownload.discard(destination: job.destinationURL, spaceId: space, itemId: item, contentVersion: version)
            if jobs.first(where: { $0.id == jobID })?.status.isTerminal == false {
                finishJob(jobID, status: .cancelled)
            }
            return
        }
        pendingNetworkRetryJobIDs.remove(jobID)
        networkAutoRetryCounts.removeValue(forKey: jobID)
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }

        switch job.status {
        case .queued, .waitingForDrive:
            resumedFromPauseJobIDs.remove(jobID)
            updateJob(jobID) { job in
                job.status = .cancelled
                job.completedAt = Date()
                job.errorMessage = cancelledBeforeStartMessage(for: jobID)
            }
            if let engine = engines[job.engineID] {
                await engine.cancelQueued(job: job)
            }
            persistHistory(force: true)
            startNextIfNeeded()
            updateSleepAssertion()
            evaluatePostDownloadActionIfIdle()

        case .preparing, .downloading:
            cancellationRequested.insert(jobID)
            if let cancelLAN = lanCancellations[jobID] {
                await cancelLAN()
                return
            }
            if let task = runningTasks[jobID] {
                task.cancel()
                await task.value
            }

            if let current = jobs.first(where: { $0.id == jobID }), current.status.isActive {
                finishJob(jobID, status: .cancelled, errorMessage: cancelledMessage(for: jobID))
            }

        case .paused:
            resumedFromPauseJobIDs.remove(jobID)
            if job.engineID == .p2pShare, let engine = engines[job.engineID] {
                await engine.cancelQueued(job: job)
            }
            updateJob(jobID) { job in
                job.status = .cancelled
                job.completedAt = Date()
                job.errorMessage = cancelledMessage(for: jobID)
                job.stage = nil
                job.speed = nil
                job.eta = nil
                job.uploadSpeed = nil
                job.peerCount = nil
                job.seederCount = nil
                job.uploadedBytes = nil
                job.seedRatio = nil
            }
            persistHistory(force: true)
            startNextIfNeeded()
            updateSleepAssertion()
            evaluatePostDownloadActionIfIdle()

        case .completed, .failed, .cancelled, .interrupted:
            break
        }
    }

    private func matchesPausedJob(_ existing: DownloadJob, request: DownloadRequest) -> Bool {
        guard existing.status == .paused, existing.externalDestination == request.externalDestination else { return false }
        guard existing.destinationURL.standardizedFileURL.path == request.destinationURL.standardizedFileURL.path,
              existing.sourcePath == request.sourcePath,
              existing.engineID == request.engineID,
              existing.direction == request.direction,
              existing.destinationRemotePath == request.destinationRemotePath,
              existing.providerID == request.providerID,
              existing.accountID == request.accountID,
              existing.remoteName == request.remoteName,
              existing.publicKey == request.publicKey,
              existing.isDirectory == request.isDirectory,
              existing.allowOverwrite == request.allowOverwrite,
              existing.torrent?.selectedIndices == request.torrent?.selectedIndices else {
            return false
        }
        return Self.normalizedComparisonMetadata(existing.metadata)
            == Self.normalizedComparisonMetadata(request.metadata)
    }

    private static func normalizedComparisonMetadata(_ metadata: [String: String]) -> [String: String] {
        var copy = metadata
        copy.removeValue(forKey: "torrentResume")
        copy.removeValue(forKey: "archiveResume")
        return copy
    }

    /// Возвращает true, если задание можно повторить (включая `.p2pShare`
    /// с активным 6-часовым состоянием возобновления после перезапуска).
    func canRetry(_ job: DownloadJob) -> Bool {
        if let binding = job.externalDestination, Self.externalPreflight(binding) != nil {
            return false
        }
        if job.engineID == .archiveExtract {
            return job.status.isProblem && archivePlanStore.hasPlan(jobID: job.id)
        }
        if job.engineID == .p2pShare {
            guard job.status.isProblem else { return false }
            if job.transientSourceURL != nil { return true }
            if let p2p = engines[.p2pShare] as? any P2PResumableEngine {
                return p2p.hasResumableState(jobID: job.id)
            }
            return false
        }
        if job.engineID == .torrent {
            return job.isRetryable && torrentStore.hasSource(job.id)
        }
        return job.isRetryable
    }

    /// Возвращает true, если завершённое задание можно скачать повторно.
    /// Одноразовые P2P-ссылки сгорают после завершения передачи.
    func canRedownload(_ job: DownloadJob) -> Bool {
        guard job.status == .completed,
              !job.isUpload,
              job.engineID != .p2pShare,
              job.engineID != .lanShare else {
            return false
        }
        if job.engineID == .torrent {
            return torrentStore.hasSource(job.id)
        }
        if job.engineID == .archiveExtract {
            return archivePlanStore.hasPlan(jobID: job.id)
        }
        return true
    }

    /// Ищет существующую незавершённую торрент-сессию или `.aria2` control-файл
    /// в указанной папке назначения.
    func findExistingTorrentSession(
        infoHash: String,
        controlName: String,
        destinationDirectory: URL
    ) -> TorrentExistingSessionMatch? {
        let normalizedDir = destinationDirectory.standardizedFileURL
        let controlURL = normalizedDir.appendingPathComponent("\(controlName).aria2", isDirectory: false)
        let controlExists = FileManager.default.fileExists(atPath: controlURL.path)

        if controlExists {
            guard let controlHash = TorrentControlFile.infoHash(at: controlURL),
                  controlHash == infoHash else {
                return .conflictingControlFile(controlURL)
            }
        }

        let matching = jobs.filter { job in
            job.engineID == .torrent
                && job.status != .completed
                && job.torrent?.metadata.infoHash == infoHash
                && job.destinationDirectory.standardizedFileURL == normalizedDir
        }

        if let activeOrQueued = matching.first(where: { $0.status.isActive || $0.status == .queued }) {
            return .matchingJob(activeOrQueued)
        }
        if let paused = matching.first(where: { $0.status == .paused }) {
            return .matchingJob(paused)
        }
        if let recoverable = matching.last(where: { job in
            (job.status == .interrupted || job.status == .failed || job.status == .cancelled)
                && (controlExists || torrentStore.hasSource(job.id))
        }) {
            return .matchingJob(recoverable)
        }

        if controlExists {
            return .externalControlFile(controlURL)
        }
        return nil
    }

    /// Возобновляет или повторяет существующее торрент-задание из очереди/истории.
    @discardableResult
    func resumeOrRetryExistingTorrent(jobID: UUID) -> Bool {
        guard let job = jobs.first(where: { $0.id == jobID }),
              job.engineID == .torrent else {
            return false
        }
        switch job.status {
        case .paused:
            resume(jobID: jobID)
            return true
        case .interrupted, .failed, .cancelled:
            if canRetry(job) {
                return retry(jobID: jobID) != nil
            }
            return false
        case .preparing, .downloading, .queued, .waitingForDrive:
            return true
        case .completed:
            return false
        }
    }

    @discardableResult
    func retry(jobID: UUID) -> UUID? {
        performRetry(jobID: jobID, resetAutoRetryCount: true)
    }

    @discardableResult
    private func performRetry(jobID: UUID, resetAutoRetryCount: Bool) -> UUID? {
        guard let job = jobs.first(where: { $0.id == jobID }), canRetry(job) else {
            return nil
        }
        pendingNetworkRetryJobIDs.remove(job.id)
        if resetAutoRetryCount {
            networkAutoRetryCounts.removeValue(forKey: job.id)
        }
        cancelPendingPostDownloadAction(disarmSleep: false)
        resumedFromPauseJobIDs.insert(job.id)
        updateJob(job.id) { current in
            current.status = .queued
            current.completedAt = nil
            current.errorMessage = nil
            current.stage = nil
            current.speed = nil
            current.eta = nil
            current.uploadSpeed = nil
            current.peerCount = nil
            current.seederCount = nil
            current.uploadedBytes = nil
            current.seedRatio = nil
            current.torrentPrivacy = nil
            current.p2pRoute = nil
            if current.engineID != .p2pShare && !current.isUpload && (current.externalDestination == nil || current.engineID != .rclone) {
                current.allowOverwrite = true
            }
            if current.engineID == .torrent {
                current.metadata["torrentResume"] = "true"
            } else if current.engineID == .archiveExtract {
                current.metadata["archiveResume"] = "true"
            }
            current.metadata.removeValue(forKey: "uploadNeedsReconnect")
        }
        persistHistory(force: true)
        startNextIfNeeded()
        return job.id
    }

    @discardableResult
    func redownload(jobID: UUID) -> UUID? {
        guard let job = jobs.first(where: { $0.id == jobID }), canRedownload(job) else {
            return nil
        }
        var copiedPlan: ArchiveExtractionPlan?
        if job.engineID == .archiveExtract, let oldPlan = archivePlanStore.load(jobID: job.id) {
            copiedPlan = ArchiveExtractionPlan(
                jobID: UUID(),
                archiveName: oldPlan.archiveName,
                archiveParentPath: oldPlan.archiveParentPath,
                targetDescriptor: oldPlan.targetDescriptor,
                versionToken: oldPlan.versionToken,
                fileSize: oldPlan.fileSize,
                encoding: oldPlan.encoding,
                comment: oldPlan.comment,
                centralDirectoryOffset: oldPlan.centralDirectoryOffset,
                centralDirectorySize: oldPlan.centralDirectorySize,
                isZip64: oldPlan.isZip64,
                entries: oldPlan.entries,
                totalCompressedBytes: oldPlan.totalCompressedBytes,
                totalUncompressedBytes: oldPlan.totalUncompressedBytes,
                allowOverwrite: true
            )
        }
        let request = DownloadRequest(
            job: job,
            torrentSourceJobID: job.engineID == .torrent ? job.id : nil,
            archivePlan: copiedPlan
        )
        return enqueue([request]).first
    }

    /// Удаляет терминальное задание (завершённое, ошибочное, отменённое или
    /// прерванное) из списка. Активные, ожидающие и приостановленные задания
    /// не удаляются. Файлы и частичные данные на диске никогда не удаляются
    /// (кроме приватного секретного состояния `p2p-resume/` для P2P-заданий).
    @discardableResult
    func removeJob(jobID: UUID) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].status.isTerminal else {
            return false
        }
        let target = jobs[index]
        var idsToRemove: Set<UUID> = [target.id]

        // L3: при удалении карточки из «Требуют внимания» убираем также
        // более старые перекрытые .failed/.cancelled записи с тем же путём,
        // чтобы они не «воскресали» после удаления.
        if target.status == .failed || target.status == .cancelled {
            for (otherIndex, other) in jobs.enumerated() where other.id != target.id {
                guard other.status == .failed || other.status == .cancelled else { continue }
                guard Self.sameTransferIdentity(target, other) else { continue }
                let isOlder = (other.addedAt != target.addedAt) ? (other.addedAt < target.addedAt) : (otherIndex < index)
                if isOlder {
                    idsToRemove.insert(other.id)
                }
            }
        }

        for id in idsToRemove {
            pendingNetworkRetryJobIDs.remove(id)
            networkAutoRetryCounts.removeValue(forKey: id)
        }
        let removedJobs = jobs.filter { idsToRemove.contains($0.id) }
        jobs.removeAll { idsToRemove.contains($0.id) }
        cleanupRemovedEngineStates(for: removedJobs)
        for job in removedJobs {
            resolveTerminalWaiters(for: job.id, job: job)
        }
        persistHistory(force: true)
        return true
    }

    /// Удаляет из списка все задания из блока «Требуют внимания»
    /// (ошибки и отменённые). Файлы на диске не удаляются.
    func clearAttentionJobs() {
        let removed = jobs.filter { $0.status == .cancelled || $0.status == .failed }
        for job in removed {
            pendingNetworkRetryJobIDs.remove(job.id)
            networkAutoRetryCounts.removeValue(forKey: job.id)
        }
        jobs.removeAll { $0.status == .cancelled || $0.status == .failed }
        cleanupRemovedEngineStates(for: removed)
        for job in removed {
            resolveTerminalWaiters(for: job.id, job: job)
        }
        persistHistory(force: true)
    }

    /// Очищает историю завершённых/ошибочных/отменённых/прерванных заданий.
    /// Активные и ожидающие задания сохраняются, файлы на диске не удаляются.
    func clearHistory() {
        let removed = jobs.filter { $0.status.isTerminal }
        for job in removed {
            pendingNetworkRetryJobIDs.remove(job.id)
            networkAutoRetryCounts.removeValue(forKey: job.id)
        }
        jobs.removeAll { $0.status.isTerminal }
        cleanupRemovedEngineStates(for: removed)
        for job in removed {
            resolveTerminalWaiters(for: job.id, job: job)
        }
        persistHistory(force: true)
    }

    /// Идентификаторы всех восстанавливаемых торрент-заданий (активных, в очереди,
    /// на паузе, прерванных и завершившихся ошибкой). Их приватные каталоги
    /// метаданных никогда не очищаются, пока задание не завершено или не отменено.
    var protectedTorrentJobIDs: Set<UUID> {
        Set(jobs.filter { $0.engineID == .torrent && $0.status != .completed && $0.status != .cancelled }.map(\.id))
    }

    /// Возвращает сводку по приватным копиям метаданных завершённых торрентов,
    /// доступным для очистки без затрагивания пользовательских файлов.
    func torrentMetadataCacheSummary(olderThanDays: Int? = nil) -> TorrentCleanupSummary {
        torrentStore.cleanableSummary(
            protectedJobIDs: protectedTorrentJobIDs,
            olderThanDays: olderThanDays
        )
    }

    /// Очищает приватные копии метаданных завершённых/удалённых торрентов
    /// в `torrents/<jobID>/`. Пользовательские файлы и `.torrent` не затрагиваются.
    @discardableResult
    func cleanupCompletedTorrentMetadata(olderThanDays: Int? = nil) -> TorrentCleanupSummary {
        torrentStore.pruneCompletedDirectories(
            protectedJobIDs: protectedTorrentJobIDs,
            olderThanDays: olderThanDays
        )
    }

    private func cleanupRemovedEngineStates(for removedJobs: [DownloadJob]) {
        cleanupP2PStates(for: removedJobs)
        cleanupTorrentDirectories(for: removedJobs)
        for job in removedJobs {
            engines[job.engineID]?.cleanupRemovedJob(job)
        }
    }

    private func cleanupTorrentDirectories(for removedJobs: [DownloadJob]) {
        let protected = protectedTorrentJobIDs
        for job in removedJobs where job.engineID == .torrent && !protected.contains(job.id) {
            _ = torrentStore.removeJobDirectory(job.id)
        }
    }

    private func cleanupP2PStates(for removedJobs: [DownloadJob]) {
        guard let p2p = engines[.p2pShare] as? any P2PResumableEngine else { return }
        for job in removedJobs where job.engineID == .p2pShare {
            p2p.cleanupState(jobID: job.id)
        }
    }

    /// Сохраняет историю немедленно (например, при выходе из приложения).
    func saveHistoryNow() {
        persistHistory(force: true)
    }

    /// Штатное завершение при выходе из приложения или перезагрузке Mac:
    /// сохраняет активное состояние истории, просит движки сбросить чекпоинты
    /// и отменяет задачи без перезаписи истории на `.cancelled`.
    func shutdownForTermination() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        networkRetryDebounceTask?.cancel()
        networkRetryDebounceTask = nil
        pendingNetworkRetryJobIDs.removeAll()
        postDownloadCountdownTask?.cancel()
        postDownloadCountdownTask = nil
        pendingPostDownloadAction = nil
        networkMonitor.stop()
        persistHistory(force: true)
        for engine in engines.values {
            await engine.prepareForTermination()
        }
        for task in runningTasks.values {
            task.cancel()
        }
        drainTerminalWaiters()
        sleepPreventer.release()
    }

    /// Аварийное завершение при выходе из приложения: отменяет Tasks,
    /// что через ProcessRunner отправляет rclone сигнал завершения.
    func cancelAllImmediately() {
        isShuttingDown = true
        networkRetryDebounceTask?.cancel()
        networkRetryDebounceTask = nil
        pendingNetworkRetryJobIDs.removeAll()
        postDownloadCountdownTask?.cancel()
        postDownloadCountdownTask = nil
        pendingPostDownloadAction = nil
        networkMonitor.stop()
        persistHistory(force: true)
        (engines[.p2pShare] as? P2PDownloadEngine)?.markTerminating()
        for task in runningTasks.values {
            task.cancel()
        }
        drainTerminalWaiters()
        sleepPreventer.release()
    }

    /// Waits until the specified job reaches a terminal status (or is removed/cancelled).
    func waitForTerminalStatus(jobID: UUID) async -> DownloadJob? {
        if let existing = jobs.first(where: { $0.id == jobID }) {
            if existing.status.isTerminal {
                return existing
            }
        } else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            terminalWaiters[jobID, default: []].append(continuation)
        }
    }

    private func resolveTerminalWaiters(for jobID: UUID, job: DownloadJob?) {
        guard let waiters = terminalWaiters.removeValue(forKey: jobID) else { return }
        for waiter in waiters {
            waiter.resume(returning: job)
        }
    }

    private func drainTerminalWaiters() {
        let pendingWaiters = terminalWaiters
        terminalWaiters.removeAll()
        for (jobID, waiters) in pendingWaiters {
            let snapshot = jobs.first(where: { $0.id == jobID })
            for waiter in waiters {
                waiter.resume(returning: snapshot)
            }
        }
    }

    // MARK: - Execution

    /// An accepted LAN socket is already live, so it uses a separate execution slot.
    /// Sessions stay in memory. History stores only the publication identity, never grants or invite URLs.
    @discardableResult
    func enqueueSpaceFile(session: any SpaceDownloadSession, itemId: String,
                          contentVersion: String, destination: URL) -> UUID {
        let metadata = ["spaceID": session.downloadSpaceId, "spaceItem": itemId, "spaceVersion": contentVersion]
        if let job = jobs.last(where: { row in
            metadata.allSatisfy { row.metadata[$0.key] == $0.value } &&
                (!row.status.isTerminal || row.status == .interrupted)
        }) {
            if job.status == .paused || job.status == .interrupted {
                spaceSessions[job.id] = session
                preparePausedJobForResume(job.id)
                startNextIfNeeded()
            }
            return job.id
        }
        var job = DownloadJob(id: UUID(), accountID: "", remoteName: "", providerID: .p2pShare,
                              engineID: .p2pShare, sourcePath: "", name: destination.lastPathComponent,
                              isDirectory: false, destinationURL: destination, expectedSize: nil, allowOverwrite: false)
        job.metadata = metadata
        job.status = .queued
        spaceSessions[job.id] = session
        jobs.append(job)
        cancelPendingPostDownloadAction(disarmSleep: false)
        persistHistory(force: true)
        startNextIfNeeded()
        return job.id
    }

    private func runSpaceDownload(_ job: DownloadJob) async {
        let id = job.id
        let (events, continuation) = AsyncStream<SpaceFileDownloadEvent>.makeStream(bufferingPolicy: .bufferingNewest(2))
        defer { continuation.finish() }
        guard let session = spaceSessions[id], session.downloadSpaceId == job.metadata["spaceID"],
              let item = job.metadata["spaceItem"], let version = job.metadata["spaceVersion"],
              let transfer = await session.downloadFile(itemId: item, destination: job.destinationURL,
                  expectedContentVersion: version, onProgress: { continuation.yield($0) }) else {
            finishJob(id, status: .paused)
            return
        }
        var previous = job.bytesDownloaded
        var sample = ProcessInfo.processInfo.systemUptime
        for await event in events {
            switch event {
            case let .progress(bytes, total):
                let now = ProcessInfo.processInfo.systemUptime
                let count = Int64(clamping: bytes)
                updateJob(id) {
                    $0.status = .downloading
                    $0.bytesDownloaded = count
                    $0.totalBytes = Int64(clamping: total)
                    if count < previous || now - sample >= 0.25 {
                        $0.speed = Double(max(0, count - previous)) / max(0.001, now - sample)
                        sample = now
                        previous = count
                    }
                }
                persistHistory(force: false)
            case .completed:
                finishJob(id, status: .completed)
                return
            case .failed:
                finishJob(id, status: .failed, errorMessage: L10n.t("Failed to load contents"))
                return
            case .interrupted:
                finishJob(id, status: .paused)
                return
            }
        }
        await session.pauseDownload(transferId: transfer)
        finishJob(id, status: cancellationRequested.contains(id) ? .cancelled : .paused)
    }

    func beginLANReceive(
        id: UUID, offer: LANOffer, directory: URL, cancel: @escaping @MainActor () async -> Void
    ) {
        var job = DownloadJob(
            id: id, accountID: "", remoteName: "", providerID: .p2pShare, engineID: .lanShare,
            sourcePath: "", name: offer.shareName, isDirectory: offer.isMultiFile,
            destinationURL: directory.appendingPathComponent(offer.shareName, isDirectory: offer.isMultiFile),
            expectedSize: offer.os == "ftp" ? nil : Int64(offer.totalBytes), allowOverwrite: false
        )
        job.status = .preparing
        job.startedAt = Date()
        job.totalBytes = job.expectedSize
        lanCancellations[id] = cancel
        jobs.append(job)
        cancelPendingPostDownloadAction(disarmSleep: false)
        persistHistory(force: true)
        updateSleepAssertion()
    }

    func updateLANReceive(id: UUID, progress: DownloadEngineProgress) {
        guard lanCancellations[id] != nil else { return }
        applyProgress(progress, to: id)
    }

    func finishLANReceive(id: UUID, result: Result<URL, Error>) {
        guard lanCancellations.removeValue(forKey: id) != nil else { return }
        if isShuttingDown, case .failure = result {
            return
        }
        switch result {
        case .success(let url):
            updateJob(id) {
                $0.name = url.lastPathComponent
                $0.destinationURL = url
            }
            finishJob(id, status: .completed)
        case .failure(let error):
            if error is CancellationError || cancellationRequested.contains(id) {
                finishJob(id, status: .cancelled)
            } else {
                finishJob(id, status: .failed, errorMessage: error.localizedDescription)
            }
        }
    }

    private static func captureExternalDestination(_ url: URL, disks: [LocalDisk]) -> ExternalDownloadDestination? {
        // Resolve aliases in the parent, while keeping the requested filename.
        let target = url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent)
        return ExternalDownloadDestination.capture(target: target, disks: disks)
            ?? ExternalDownloadDestination.capture(target: url, disks: disks)
    }

    private static func externalPreflight(_ binding: ExternalDownloadDestination) -> ExternalDestinationError? {
        guard binding.uuid != nil else { return .unidentified }
        guard !binding.components.isEmpty, binding.components.allSatisfy(ExternalDownloadDestination.validComponent) else {
            return .invalidPath
        }
        return nil
    }

    func refreshMountedDisks() {
        guard !isShuttingDown else { return }
        let disks = mountedDisks()
        for job in activeJobs {
            guard let binding = job.externalDestination else { continue }
            let current = binding.connectedDisk(in: disks)?.url
            let runningRoot = runningVolumeRoots[job.id]
            if current?.path != runningRoot?.path || current == nil {
                disconnectedJobs.insert(job.id)
                runningTasks[job.id]?.cancel()
            }
        }
        startNextIfNeeded(disks: disks)
    }

    private var runningVolumeRoots: [UUID: URL] = [:]

    private func startNextIfNeeded(disks suppliedDisks: [LocalDisk]? = nil) {
        guard !isShuttingDown else { return }
        let candidates = queuedJobs
        let disks = suppliedDisks ?? (candidates.isEmpty ? [] : mountedDisks())
        var changed = false
        var roots: [UUID: URL] = [:]
        for candidate in candidates {
            let binding = candidate.externalDestination
                ?? Self.captureExternalDestination(candidate.destinationURL, disks: disks)
            guard let binding else { continue }
            if let issue = Self.externalPreflight(binding) {
                updateJob(candidate.id) {
                    $0.externalDestination = binding
                    $0.status = .failed
                    $0.completedAt = Date()
                    $0.errorMessage = issue.localizedDescription
                }
                changed = true
            } else if let disk = binding.connectedDisk(in: disks) {
                roots[candidate.id] = disk.url
                let target = binding.target(on: disk, isDirectory: candidate.isDirectory)
                if candidate.status != .queued || candidate.destinationURL != target || candidate.externalDestination == nil {
                    updateJob(candidate.id) {
                        $0.externalDestination = binding
                        $0.destinationURL = target
                        $0.status = .queued
                    }
                    changed = true
                }
            } else if candidate.status != .waitingForDrive {
                updateJob(candidate.id) {
                    $0.externalDestination = binding
                    $0.status = .waitingForDrive
                }
                changed = true
            }
        }
        if changed { persistHistory(force: true) }
        // Слоты разделены по категориям: обычные загрузки не ждут торрент
        // и наоборот. Приостановленный торрент слот не занимает.
        // Загрузки .rclone одного аккаунта сериализуются (B-1), чтобы
        // минимизировать конкурентную ротацию OAuth refresh-токенов;
        // разные аккаунты и браузер остаются параллельными.
        let normalActive = jobs.filter {
            $0.status.isActive && $0.engineID != .torrent && $0.engineID != .lanShare
        }.count
        let torrentActive = jobs.filter { $0.status.isActive && $0.engineID == .torrent }.count
        var normalSlots = maxConcurrentDownloads - normalActive
        var torrentSlots = maxConcurrentTorrentDownloads - torrentActive
        var activeRcloneAccounts = Set(
            jobs.filter { $0.status.isActive && $0.engineID == .rclone && !$0.accountID.isEmpty }
                .map(\.accountID)
        )

        for candidate in jobs where candidate.status == .queued {
            if candidate.engineID == .torrent {
                guard torrentSlots > 0 else { continue }
                torrentSlots -= 1
            } else {
                guard normalSlots > 0 else { continue }
                if candidate.engineID == .rclone,
                   !candidate.accountID.isEmpty,
                   activeRcloneAccounts.contains(candidate.accountID) {
                    continue
                }
                normalSlots -= 1
                if candidate.engineID == .rclone, !candidate.accountID.isEmpty {
                    activeRcloneAccounts.insert(candidate.accountID)
                }
            }
            runningVolumeRoots[candidate.id] = roots[candidate.id]
            launchJob(candidate.id)
        }

        updateSleepAssertion()
    }

    private func launchJob(_ jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].status == .queued else {
            return
        }

        let wasResumedFromPause = resumedFromPauseJobIDs.remove(jobID) != nil
        cancelPendingPostDownloadAction(disarmSleep: false)
        updateJob(jobID) { job in
            job.status = .preparing
            job.startedAt = Date()
            job.completedAt = nil
            if !wasResumedFromPause {
                job.bytesDownloaded = 0
            }
            job.speed = nil
            job.eta = nil
            job.uploadSpeed = nil
            job.peerCount = nil
            job.seederCount = nil
            job.uploadedBytes = nil
            job.seedRatio = nil
            job.errorMessage = nil
            job.metadata.removeValue(forKey: "p2pConnectivityFailure")
            job.stage = job.engineID == .ytdlp ? .preparing : nil
            job.torrentPrivacy = nil
            if !job.isDirectory {
                job.totalBytes = job.totalBytes ?? job.expectedSize
            }
        }
        persistHistory(force: true)

        let task = Task { [weak self] in
            guard let self else { return }
            await self.resolveEngineAndRun(jobID)
        }
        runningTasks[jobID] = task
    }

    private func resolveEngineAndRun(_ jobID: UUID) async {
        if isShuttingDown { return }
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }

        if job.metadata["spaceID"] != nil {
            await runSpaceDownload(job)
            return
        }

        if Task.isCancelled || cancellationRequested.contains(jobID) {
            if isShuttingDown { return }
            if finishWaitingForDrive(job) { return }
            finishJob(jobID, status: .cancelled, errorMessage: cancelledMessage(for: jobID))
            return
        }

        guard let engine = engines[job.engineID] else {
            finishJob(
                jobID,
                status: .failed,
                errorMessage: DownloadEngineError.unsupportedEngine.localizedDescription
            )
            return
        }

        if let binding = job.externalDestination {
            // Recheck after taking a slot and after any earlier asynchronous work.
            // File-writing rclone/iCloud variants validate the opened root again.
            guard let disk = binding.connectedDisk(in: mountedDisks()),
                  disk.url.path == runningVolumeRoots[jobID]?.path else {
                finishJob(jobID, status: .waitingForDrive)
                return
            }
        }

        let progressCallback: @MainActor @Sendable (DownloadEngineProgress) -> Void = { [weak self] snapshot in
            self?.applyProgress(snapshot, to: jobID)
        }

        do {
            try await engine.download(job: job, progress: progressCallback)
            if isShuttingDown { return }
            finishJob(jobID, status: .completed)
        } catch TorrentEngineError.pausedByUser {
            if isShuttingDown { return }
            if cancellationRequested.contains(jobID) || Task.isCancelled {
                finishJob(jobID, status: .cancelled, errorMessage: cancelledMessage(for: jobID))
            } else {
                finishJob(jobID, status: .paused)
            }
        } catch DownloadEngineError.pausedByUser {
            if isShuttingDown { return }
            if cancellationRequested.contains(jobID) || Task.isCancelled {
                await engine.cancelQueued(job: job)
                finishJob(jobID, status: .cancelled, errorMessage: cancelledMessage(for: jobID))
            } else {
                finishJob(jobID, status: .paused)
            }
        } catch P2PShareError.pausedByUser {
            if isShuttingDown { return }
            if cancellationRequested.contains(jobID) || Task.isCancelled {
                await engine.cancelQueued(job: job)
                finishJob(jobID, status: .cancelled, errorMessage: cancelledMessage(for: jobID))
            } else {
                finishJob(jobID, status: .paused)
            }
        } catch is CancellationError {
            if isShuttingDown { return }
            if finishWaitingForDrive(job) { return }
            if job.engineID == .p2pShare {
                await engine.cancelQueued(job: job)
            }
            finishJob(jobID, status: .cancelled, errorMessage: cancelledMessage(for: jobID))
        } catch {
            if isShuttingDown { return }
            if finishWaitingForDrive(job) { return }
            let wasCancelledByUser = cancellationRequested.contains(jobID)
            let message = error.localizedDescription
            if job.isUpload,
               let engineError = error as? DownloadEngineError,
               case .uploadPermissionDenied = engineError {
                updateJob(jobID) { current in
                    current.metadata["uploadNeedsReconnect"] = "true"
                }
            }
            if let p2pError = error as? P2PShareError, case .natFailure = p2pError {
                updateJob(jobID) { current in
                    current.metadata["p2pConnectivityFailure"] = "true"
                }
            }
            if let p2pError = error as? P2PShareError,
               case .signalingFailed(let code, _) = p2pError,
               ["SESSION_ALREADY_CLAIMED", "SESSION_EXPIRED", "SESSION_REVOKED", "SESSION_COMPLETED", "SESSION_NOT_FOUND"].contains(code.uppercased()) {
                updateJob(jobID) { current in
                    current.transientSourceURL = nil
                }
            }
            finishJob(jobID, status: .failed, errorMessage: message)
            if !wasCancelledByUser {
                scheduleNetworkRetryIfEligible(jobID: jobID, error: error, startedAt: job.startedAt)
            }
        }
    }

    private func cancelledMessage(for jobID: UUID) -> String {
        isUploadJob(jobID) ? L10n.t("Upload cancelled.") : L10n.t("Download cancelled.")
    }

    private func cancelledBeforeStartMessage(for jobID: UUID) -> String {
        isUploadJob(jobID)
            ? L10n.t("Upload cancelled before starting.")
            : L10n.t("Download cancelled before starting.")
    }

    private func unknownErrorMessage(for jobID: UUID) -> String {
        isUploadJob(jobID) ? L10n.t("Unknown upload error.") : L10n.t("Unknown download error.")
    }

    private func interruptedMessage(for jobID: UUID) -> String {
        isUploadJob(jobID)
            ? L10n.t("Upload was interrupted.")
            : L10n.t("Download was interrupted.")
    }

    private func isUploadJob(_ jobID: UUID) -> Bool {
        jobs.first(where: { $0.id == jobID })?.isUpload ?? false
    }

    private func finishWaitingForDrive(_ job: DownloadJob) -> Bool {
        guard let binding = job.externalDestination, !cancellationRequested.contains(job.id) else { return false }
        let removed = disconnectedJobs.contains(job.id)
        guard removed || binding.connectedDisk(in: mountedDisks())?.url.path != runningVolumeRoots[job.id]?.path
            else { return false }
        finishJob(job.id, status: .waitingForDrive)
        return true
    }

    private func applyProgress(_ snapshot: DownloadEngineProgress, to jobID: UUID) {
        guard !isShuttingDown,
              let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].status.isActive else {
            return
        }

        var job = jobs[index]
        if job.status == .preparing {
            job.status = .downloading
        }
        if let stage = snapshot.stage {
            job.stage = stage
        }
        if let deliveredName = snapshot.deliveredName, !deliveredName.isEmpty {
            job.name = deliveredName
        }
        if let deliveredDestinationURL = snapshot.deliveredDestinationURL {
            job.destinationURL = deliveredDestinationURL
        }
        if let deliveredIsDirectory = snapshot.deliveredIsDirectory {
            job.isDirectory = deliveredIsDirectory
        }
        if job.engineID == .torrent {
            job.uploadSpeed = snapshot.uploadSpeed
            job.peerCount = snapshot.peerCount
            job.seederCount = snapshot.seederCount
            job.uploadedBytes = snapshot.uploadedBytes
            job.seedRatio = snapshot.seedRatio
            if let privacy = snapshot.torrentPrivacy {
                job.torrentPrivacy = privacy
            }
        }
        if job.engineID == .p2pShare, let route = snapshot.p2pRoute {
            job.p2pRoute = route
        }
        if let extracted = snapshot.archiveExtractedFiles {
            job.archiveExtractedFiles = extracted
        }
        if let totalFiles = snapshot.archiveTotalFiles {
            job.archiveTotalFiles = totalFiles
        }
        if let written = snapshot.archiveUncompressedWritten {
            job.archiveUncompressedWritten = written
        }
        if let uncompTotal = snapshot.archiveUncompressedTotal {
            job.archiveUncompressedTotal = uncompTotal
        }
        if let currentEntry = snapshot.archiveCurrentEntry {
            job.archiveCurrentEntry = currentEntry
        }
        if let wire = snapshot.resumedWireBytes {
            job.metadata["resumedWireBytes"] = String(wire)
        }

        if snapshot.indeterminate {
            // Постобработка/проверка: точный прогресс недоступен.
            job.totalBytes = nil
            job.bytesDownloaded = 0
            job.speed = nil
            job.eta = nil
            job.uploadSpeed = nil
            jobs[index] = job
            persistHistory(force: false)
            return
        }

        if let total = snapshot.totalBytes, total > 0 {
            job.totalBytes = total
        } else if !job.isDirectory, let expected = job.expectedSize, expected > 0, job.totalBytes == nil {
            job.totalBytes = expected
        }
        job.bytesDownloaded = max(0, snapshot.bytes)

        if job.engineID == .publicHTTP && snapshot.speed == nil {
            let now = Date()
            if let previous = speedSamples[jobID],
               now.timeIntervalSince(previous.date) >= 0.15,
               snapshot.bytes >= previous.bytes {
                let interval = now.timeIntervalSince(previous.date)
                if interval > 0 {
                    let instant = Double(snapshot.bytes - previous.bytes) / interval
                    let smoothed = previous.speed.map { $0 * 0.7 + instant * 0.3 } ?? instant
                    job.speed = smoothed > 0 ? smoothed : nil
                    if let total = job.totalBytes, total > snapshot.bytes, smoothed > 0 {
                        job.eta = Double(total - snapshot.bytes) / smoothed
                    } else {
                        job.eta = nil
                    }
                }
            } else if let previous = speedSamples[jobID], snapshot.bytes < previous.bytes {
                job.speed = nil
                job.eta = nil
            }

            speedSamples[jobID] = SpeedSample(
                date: now,
                bytes: snapshot.bytes,
                speed: job.speed
            )
        } else {
            job.speed = snapshot.speed
            job.eta = snapshot.eta
        }

        jobs[index] = job
        persistHistory(force: false)
    }

    private func finishJob(_ jobID: UUID, status: DownloadStatus, errorMessage: String? = nil) {
        if status.isTerminal { spaceSessions[jobID] = nil }
        updateJob(jobID) { job in
            job.status = status
            job.completedAt = status.isTerminal ? Date() : nil
            job.speed = nil
            job.eta = nil
            job.uploadSpeed = nil
            job.peerCount = nil
            job.seederCount = nil
            job.uploadedBytes = nil
            job.seedRatio = nil
            job.torrentPrivacy = nil
            job.p2pRoute = nil
            job.archiveCurrentEntry = nil
            job.stage = nil

            switch status {
            case .completed:
                job.errorMessage = nil
                if let total = job.totalBytes {
                    job.bytesDownloaded = total
                } else if job.bytesDownloaded == 0, let expected = job.expectedSize {
                    job.bytesDownloaded = expected
                }
                job.totalBytes = job.totalBytes ?? job.expectedSize ?? job.bytesDownloaded
                job.eta = 0

                // Clean up old partials preserved during an explicit separate-staging restart ONLY after completion.
                if let oldPartial = job.metadata.removeValue(forKey: "linkReplacementOldPartialPath") {
                    try? FileManager.default.removeItem(atPath: oldPartial)
                }
                if let oldSidecar = job.metadata.removeValue(forKey: "linkReplacementOldSidecarPath") {
                    try? FileManager.default.removeItem(atPath: oldSidecar)
                }
                if let oldAria2 = job.metadata.removeValue(forKey: "linkReplacementOldAria2Path") {
                    try? FileManager.default.removeItem(atPath: oldAria2)
                }
                job.metadata.removeValue(forKey: "linkReplacementStagingPath")
                job.metadata.removeValue(forKey: "linkReplacementRestartOpID")

            case .failed:
                job.errorMessage = errorMessage ?? unknownErrorMessage(for: jobID)

            case .cancelled:
                job.errorMessage = errorMessage ?? cancelledMessage(for: jobID)
                // Remove only our own restart staging file when cancelled; keep pre-existing partial safe.
                if let staging = job.metadata.removeValue(forKey: "linkReplacementStagingPath") {
                    try? FileManager.default.removeItem(atPath: staging)
                    try? FileManager.default.removeItem(atPath: staging + ".json")
                }
                job.metadata.removeValue(forKey: "linkReplacementRestartOpID")

            case .interrupted:
                job.errorMessage = errorMessage ?? interruptedMessage(for: jobID)

            case .paused, .waitingForDrive:
                job.errorMessage = nil

            case .queued, .preparing, .downloading:
                break
            }
        }

        runningTasks.removeValue(forKey: jobID)
        runningVolumeRoots.removeValue(forKey: jobID)
        disconnectedJobs.remove(jobID)
        cancellationRequested.remove(jobID)
        resumedFromPauseJobIDs.remove(jobID)
        speedSamples.removeValue(forKey: jobID)
        if status != .failed {
            pendingNetworkRetryJobIDs.remove(jobID)
        }
        if status == .completed {
            batchHadCompletion = true
        }
        if status == .completed || status == .cancelled {
            networkAutoRetryCounts.removeValue(forKey: jobID)
        }
        if status.isTerminal {
            resolveTerminalWaiters(for: jobID, job: jobs.first(where: { $0.id == jobID }))
        }
        persistHistory(force: true)
        startNextIfNeeded()
        updateSleepAssertion()
        evaluatePostDownloadActionIfIdle()
    }

    // MARK: - Launch recovery & network-recovery auto-resume

    func isPendingNetworkRetry(_ jobID: UUID) -> Bool {
        pendingNetworkRetryJobIDs.contains(jobID)
    }

    func handleNetworkRestored() {
        guard !isShuttingDown, !pendingNetworkRetryJobIDs.isEmpty else { return }
        schedulePendingNetworkRetry()
    }

    func simulateNetworkRestoredForTesting() {
        handleNetworkRestored()
    }

    private func handleNetworkLost() {
        networkRetryDebounceTask?.cancel()
        networkRetryDebounceTask = nil
    }

    private func scheduleNetworkRetryIfEligible(
        jobID: UUID,
        error: Error,
        startedAt: Date?
    ) {
        guard !isShuttingDown else { return }
        guard let job = jobs.first(where: { $0.id == jobID }),
              job.status == .failed,
              canRetry(job),
              Self.isTransientNetworkError(error) else {
            return
        }
        let retryCount = networkAutoRetryCounts[jobID, default: 0]
        guard retryCount < Self.maxNetworkAutoRetries else {
            return
        }
        pendingNetworkRetryJobIDs.insert(jobID)
        if networkMonitor.wasRestored(since: startedAt ?? job.startedAt) {
            schedulePendingNetworkRetry()
        }
    }

    private func schedulePendingNetworkRetry() {
        networkRetryDebounceTask?.cancel()
        let debounceNanoseconds = UInt64(max(0, networkRetryDebounceSeconds) * 1_000_000_000)
        networkRetryDebounceTask = Task { [weak self] in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard !Task.isCancelled else { return }
            self?.performPendingNetworkRetries()
        }
    }

    private func performPendingNetworkRetries() {
        networkRetryDebounceTask = nil
        guard !isShuttingDown else { return }

        let candidateIDs = jobs
            .map(\.id)
            .filter { pendingNetworkRetryJobIDs.contains($0) }

        for jobID in candidateIDs {
            pendingNetworkRetryJobIDs.remove(jobID)
            guard let job = jobs.first(where: { $0.id == jobID }),
                  job.status == .failed,
                  canRetry(job) else {
                continue
            }
            let currentCount = networkAutoRetryCounts[jobID, default: 0]
            guard currentCount < Self.maxNetworkAutoRetries else {
                continue
            }
            networkAutoRetryCounts[jobID] = currentCount + 1
            _ = performRetry(jobID: jobID, resetAutoRetryCount: false)
        }
    }

    static func isRecoverableAtLaunch(
        _ job: DownloadJob,
        torrentStore: TorrentSessionStore = TorrentSessionStore(),
        archivePlanStore: ArchiveExtractionPlanStore = .shared,
        engines: [DownloadEngineKind: any DownloadEngine]
    ) -> Bool {
        if job.metadata["browserDownload"] == "true",
           job.metadata["browserStaticDirectURL"] != "true" {
            return false
        }
        switch job.engineID {
        case .rclone, .iCloudDrive, .publicHTTP, .aria2, .cloudPublic, .ytdlp:
            return true
        case .torrent:
            return job.torrent != nil && torrentStore.hasSource(job.id)
        case .archiveExtract:
            return archivePlanStore.hasPlan(jobID: job.id)
        case .p2pShare:
            if job.metadata["spaceID"] != nil { return true }
            return (engines[.p2pShare] as? any P2PResumableEngine)?.hasResumableState(jobID: job.id) == true
        case .webkit, .lanShare:
            return false
        }
    }

    static func isTransientNetworkError(_ error: Error) -> Bool {
        if error is CancellationError {
            return false
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .timedOut,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .dataNotAllowed,
                 .internationalRoamingOff:
                return true
            default:
                return false
            }
        }

        if let engineError = error as? DownloadEngineError {
            switch engineError {
            case .rcloneTimedOut:
                return true
            case .rcloneFailed(let message):
                return indicatesTransientNetworkFailure(message)
            case .unsupportedEngine, .missingPublicKey, .pausedByUser, .uploadPermissionDenied:
                return false
            }
        }

        if let rcloneError = error as? RcloneError {
            switch rcloneError {
            case .timedOut:
                return true
            case .commandFailed(let message, _):
                return indicatesTransientNetworkFailure(message)
            case .notFound, .launchFailed, .invalidOutput, .noYandexRemotes, .cancelled:
                return false
            }
        }

        if let publicAPIError = error as? PublicAPIError {
            switch publicAPIError {
            case .network:
                return true
            default:
                return false
            }
        }

        if let rangeError = error as? HTTPRangeDownloadError {
            switch rangeError {
            case .network:
                return true
            default:
                return false
            }
        }

        if let probeError = error as? HTTPProbeError {
            switch probeError {
            case .network:
                return true
            default:
                return false
            }
        }

        if let cloudError = error as? CloudPublicEngineError {
            switch cloudError {
            case .resolveFailed(let details):
                return indicatesTransientNetworkFailure(details)
            case .invalidSourceURL, .directUnavailable, .browserRequired:
                return false
            }
        }

        if let credentialError = error as? CloudCredentialUnavailableError {
            switch credentialError.failure {
            case .network, .timeout:
                return true
            case .rateLimit, .invalidGrant, .cooldownRetry:
                return false
            }
        }

        if let aria2Error = error as? Aria2EngineError {
            switch aria2Error {
            case .downloadFailed(let code):
                guard let code else { return false }
                return [2, 6, 19, 22, 28, 29].contains(code)
            default:
                return false
            }
        }

        if let torrentError = error as? TorrentEngineError {
            switch torrentError {
            case .downloadFailed(let code):
                guard let code else { return false }
                return [2, 6, 19, 22, 28, 29].contains(code)
            default:
                return false
            }
        }

        if let mediaError = error as? MediaError {
            switch mediaError {
            case .downloadFailed(let message):
                return indicatesTransientNetworkFailure(message)
            default:
                return false
            }
        }

        if let p2pError = error as? P2PShareError {
            switch p2pError {
            case .natFailure:
                return true
            case .signalingFailed(let code, let message):
                let upperCode = code.uppercased()
                let permanentCodes: Set<String> = [
                    "SESSION_REVOKED",
                    "SESSION_EXPIRED",
                    "SESSION_COMPLETED",
                    "SESSION_NOT_FOUND",
                    "SESSION_ALREADY_CLAIMED",
                    "AUTH_REJECTED"
                ]
                if permanentCodes.contains(upperCode) {
                    return false
                }
                if upperCode == "WS_CLOSED" || upperCode == "NETWORK_ERROR" {
                    return !containsPermanentFailureIndicators(message)
                }
                return indicatesTransientNetworkFailure(message)
            case .protocolError(let message):
                return indicatesTransientNetworkFailure(message)
            default:
                return false
            }
        }

        if let posixError = error as? POSIXError {
            switch posixError.code {
            case .ENETDOWN, .ENETUNREACH, .ENETRESET, .ECONNABORTED, .ECONNRESET, .ETIMEDOUT, .EHOSTDOWN, .EHOSTUNREACH:
                return true
            default:
                return false
            }
        }

        return false
    }

    private static func containsPermanentFailureIndicators(_ raw: String) -> Bool {
        let text = raw.lowercased()
        if text.range(of: #"\b(401|403|404|410)\b"#, options: .regularExpression) != nil {
            return true
        }
        let permanentSubstrings = [
            "unauthorized",
            "forbidden",
            "access denied",
            "permission denied",
            "insufficient",
            "write access",
            "uploading is not allowed",
            "reconnect",
            "invalid_grant",
            "token expired",
            "invalid refresh",
            "invalid token",
            "authentication",
            "already exists",
            "destination folder does not exist",
            "destination unavailable",
            "no space left",
            "disk full",
            "insufficient space",
            "insufficient disk",
            "size mismatch",
            "sha256",
            "sha-256",
            "checksum",
            "hash mismatch",
            "verification failed",
            "not installed",
            "unsupported engine",
            "unsupported resource",
            "session_revoked",
            "session_expired",
            "session_completed",
            "session_not_found",
            "resume window",
            "auth_rejected",
            "invalid auth",
            "unexpected offer",
            "failed to encode",
            "object not found",
            "file not found",
            "directory not found",
            "path not found",
            "cancelled",
            "canceled",
            "paused"
        ]
        return permanentSubstrings.contains { text.contains($0) }
    }

    private static func indicatesTransientNetworkFailure(_ raw: String) -> Bool {
        guard !raw.isEmpty, !containsPermanentFailureIndicators(raw) else {
            return false
        }
        let text = raw.lowercased()
        let transientIndicators = [
            "not connected to the internet",
            "network is unreachable",
            "network is down",
            "network connection lost",
            "network",
            "no route to host",
            "host is down",
            "connection reset",
            "connection refused",
            "connection closed",
            "connection aborted",
            "connection timed out",
            "connection was closed",
            "connection was interrupted",
            "failed to connect",
            "could not connect",
            "unable to connect",
            "timed out",
            "timeout",
            "deadline exceeded",
            "dns",
            "lookup",
            "name resolution",
            "temporary failure in name resolution",
            "nodename nor servname",
            "name or service not known",
            "could not resolve",
            "no such host",
            "broken pipe",
            "unexpected eof",
            "eof",
            "tls handshake timeout",
            "i/o timeout",
            "context deadline exceeded",
            "socket",
            "offline",
            "unreachable",
            "disconnected",
            "data channel closed",
            "dial tcp",
            "dial udp"
        ]
        return transientIndicators.contains { text.contains($0) }
    }

    private func persistHistory(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastHistorySave) >= Self.historySaveInterval else {
            return
        }
        lastHistorySave = now

        do {
            try saveHistorySnapshot(jobs)
            historySaveError = nil
        } catch {
            historySaveError = error.localizedDescription
        }
    }

    private func saveHistorySnapshot(_ snapshot: [DownloadJob]) throws {
        if let historySaveHook {
            try historySaveHook(snapshot)
        } else {
            try historyStore.save(snapshot)
        }
    }

    // MARK: - Managed Link Replacement & Crash-Safe Recovery (Stage 6.4)

    func canReplaceLink(_ job: DownloadJob) -> Bool {
        guard !job.isUpload,
              !job.isDirectory,
              job.status != .completed,
              job.status != .cancelled,
              job.engineID != .p2pShare,
              job.engineID != .lanShare,
              job.engineID != .torrent,
              job.engineID != .archiveExtract else {
            return false
        }
        return job.status == .paused || job.status.isProblem || job.status == .waitingForDrive
    }

    enum LinkReplacementOperationError: LocalizedError, Equatable {
        case jobNotFound
        case concurrentReplacementInProgress
        case staleOperationGeneration
        case invalidJobState(String)
        case writerDidNotStop
        case jobMutatedDuringVerification
        case partialMutatedDuringVerification
        case externalVolumeMismatch
        case accountUnavailable
        case persistenceFailed(String)
        case restartRequiresConfirmation
        case verificationRejected(LinkReplacementVerificationOutcome)

        var errorDescription: String? {
            switch self {
            case .jobNotFound:
                L10n.t("Download job was not found.")
            case .concurrentReplacementInProgress:
                L10n.t("A link replacement check is already in progress for this task.")
            case .staleOperationGeneration:
                L10n.t("This replacement check is no longer current because the task changed.")
            case .invalidJobState(let details):
                details
            case .writerDidNotStop:
                L10n.t("The active transfer writer did not finish stopping cleanly.")
            case .jobMutatedDuringVerification:
                L10n.t("The download task was modified or cancelled during verification.")
            case .partialMutatedDuringVerification:
                L10n.t("Local partial data changed during verification; auto-resume was aborted.")
            case .externalVolumeMismatch:
                L10n.t("The external drive for this task is disconnected or replaced by a different volume.")
            case .accountUnavailable:
                L10n.t("The connected cloud account for this task is no longer available.")
            case .persistenceFailed(let details):
                L10n.f("Failed to save updated task state: %@", details)
            case .restartRequiresConfirmation:
                L10n.t("Explicit user confirmation is required before restarting from scratch.")
            case .verificationRejected(let outcome):
                switch outcome {
                case .mismatch(let msg),
                     .rangeUnsupported(let msg),
                     .incompatiblePartialState(let msg),
                     .policyBlocked(let msg),
                     .networkUnavailable(let msg):
                    msg
                case .browserRequired(_, _, let msg):
                    msg
                case .requiresPrefixVerification(let prefixLen, _, _, _):
                    L10n.f("Full-prefix verification (%lld bytes) is required before resuming.", prefixLen)
                case .verifiedDirectResume:
                    ""
                }
            }
        }
    }

    struct LinkReplacementVerifySession: Sendable, Equatable {
        let jobID: UUID
        let generation: UInt64
        let candidateURLString: String
        let outcome: LinkReplacementVerificationOutcome
        let preVerifyPartial: LocalPartialInspection
        let preVerifyAccountID: String
        let preVerifyVolumeUUID: String?
        let sourcePageURL: String?
        let transientDirectURL: URL?
        let isCapabilitySecretURL: Bool
    }

    struct LinkReplacementCommitReport: Sendable, Equatable {
        let jobID: UUID
        let generation: UInt64
        let resumeOffset: Int64
        let verificationWireBytes: Int64
        let resumedWireBytesBaseline: Int64
        let usedSeparateRestartStaging: Bool
        let stagingFilePath: String?
    }

    struct BrowserReplacementCandidateResult: Sendable, Equatable {
        let targetJobID: UUID
        let isAmbiguousFilename: Bool
        let suggestedFilename: String
        let session: LinkReplacementVerifySession
    }

    /// 6-step Steps 1–4: Pins job + generation, quiesces active writer, verifies without mutating
    /// persisted state, and re-validates post-verify invariants.
    func verifyReplacementLink(
        jobID: UUID,
        candidateURLString: String,
        preResolvedLink: ResolvedLink? = nil,
        sourcePageURL: String? = nil,
        isCapabilitySecretURL: Bool = false,
        allowFullPrefixRead: Bool = false,
        verifier: DownloadLinkReplacementVerifier = DownloadLinkReplacementVerifier(),
        accountExists: ((String) -> Bool)? = nil
    ) async throws -> LinkReplacementVerifySession {
        let (pinnedJob, generation, prePartial, preVolumeUUID) = try await acquireAndQuiesceReplacement(
            for: jobID,
            accountExists: accountExists
        )
        defer { activeReplacementGenerations.removeValue(forKey: jobID) }

        // Step 3: Verify candidate link without mutating any persisted job fields or partial files.
        let outcome = await verifier.verify(
            job: pinnedJob,
            candidateURLString: candidateURLString,
            preResolvedLink: preResolvedLink,
            allowFullPrefixRead: allowFullPrefixRead
        )

        // Step 4: Re-validate invariants after asynchronous network probe.
        try validatePostVerifyInvariants(
            jobID: jobID,
            generation: generation,
            preVerifyJob: pinnedJob,
            prePartial: prePartial,
            preVolumeUUID: preVolumeUUID,
            accountExists: accountExists
        )

        let transientDirect: URL? = switch outcome {
        case .verifiedDirectResume(_, let resolvedURL, _, _, _):
            resolvedURL
        case .requiresPrefixVerification(_, _, let resolvedURL, _):
            resolvedURL
        default:
            nil
        }

        return LinkReplacementVerifySession(
            jobID: jobID,
            generation: generation,
            candidateURLString: candidateURLString,
            outcome: outcome,
            preVerifyPartial: prePartial,
            preVerifyAccountID: pinnedJob.accountID,
            preVerifyVolumeUUID: preVolumeUUID,
            sourcePageURL: sourcePageURL,
            transientDirectURL: transientDirect,
            isCapabilitySecretURL: isCapabilitySecretURL
        )
    }

    /// 6-step Steps 4–6: Re-validates all invariants, atomically saves safe source + updated state
    /// (with rollback on persistence failure), re-keys sidecar after save, and resumes same job UUID.
    @discardableResult
    func commitVerifiedReplacement(
        session: LinkReplacementVerifySession,
        autoResume: Bool = true,
        accountExists: ((String) -> Bool)? = nil
    ) async throws -> LinkReplacementCommitReport {
        guard case let .verifiedDirectResume(
            evidence,
            resolvedURL,
            resumeOffset,
            verificationWireBytes,
            ifRangeValidator
        ) = session.outcome else {
            throw LinkReplacementOperationError.verificationRejected(session.outcome)
        }

        guard activeReplacementGenerations[session.jobID] == nil else {
            throw LinkReplacementOperationError.concurrentReplacementInProgress
        }
        guard jobReplacementGenerations[session.jobID] == session.generation else {
            throw LinkReplacementOperationError.staleOperationGeneration
        }

        activeReplacementGenerations[session.jobID] = session.generation
        defer { activeReplacementGenerations.removeValue(forKey: session.jobID) }

        // Quiesce again in case the writer resumed after verify and before commit.
        try await quiesceRunningWriter(for: session.jobID)

        guard let index = jobs.firstIndex(where: { $0.id == session.jobID }) else {
            throw LinkReplacementOperationError.jobNotFound
        }
        let previousJob = jobs[index]

        // Re-validate post-verify invariants right before atomic state commit.
        try validatePostVerifyInvariants(
            jobID: session.jobID,
            generation: session.generation,
            preVerifyJob: previousJob,
            prePartial: session.preVerifyPartial,
            preVolumeUUID: session.preVerifyVolumeUUID,
            accountExists: accountExists
        )

        // Step 5: Build updated job keeping exact UUID, destinationURL, and externalDestination.
        let safeSource: String = {
            if let page = session.sourcePageURL,
               let parsedPage = URL(string: page) {
                return DownloadIdentityEvidence.sanitizeIdentityURL(parsedPage)
            }
            if let candidateURL = URL(string: session.candidateURLString) {
                if session.isCapabilitySecretURL {
                    var stripped = URLComponents(url: candidateURL, resolvingAgainstBaseURL: false)
                    stripped?.user = nil
                    stripped?.password = nil
                    stripped?.fragment = nil
                    stripped?.query = nil
                    return stripped?.string ?? DownloadIdentityEvidence.sanitizeIdentityURL(candidateURL)
                }
                return DownloadIdentityEvidence.sanitizeIdentityURL(candidateURL)
            }
            return previousJob.sourcePath
        }()

        let nextTransientURL: URL?
        var nextMeta = evidence.applying(to: previousJob.metadata)
        if session.isCapabilitySecretURL {
            nextTransientURL = session.transientDirectURL ?? resolvedURL
            nextMeta["browserDownload"] = "true"
            nextMeta.removeValue(forKey: "browserStaticDirectURL")
        } else {
            nextTransientURL = (resolvedURL.absoluteString != safeSource) ? resolvedURL : nil
        }

        let nextProviderID = evidence.providerID ?? previousJob.providerID
        let nextEngineID: DownloadEngineKind = {
            if session.preVerifyPartial.format == .contiguousPart || (session.preVerifyPartial.format == .none && [.aria2, .publicHTTP, .cloudPublic].contains(previousJob.engineID)) {
                return .publicHTTP
            }
            if let engineKind = evidence.engineKind,
               engineKind == .publicHTTP || engineKind == .aria2 || engineKind == .cloudPublic {
                return (previousJob.engineID == .publicHTTP || previousJob.engineID == .aria2 || previousJob.engineID == .cloudPublic)
                    ? previousJob.engineID
                    : engineKind
            }
            return previousJob.engineID
        }()
        let nextExpectedSize = evidence.expectedTotalSize ?? previousJob.expectedSize
        let nextTotalBytes = evidence.expectedTotalSize ?? previousJob.totalBytes

        nextMeta["verificationWireBytes"] = String(verificationWireBytes)
        nextMeta["resumedWireBytes"] = "0"
        nextMeta["linkReplacementResumeOffset"] = String(resumeOffset)
        nextMeta["linkReplacementGeneration"] = String(session.generation)
        if resumeOffset > 0 {
            nextMeta["linkReplacementStrict206"] = "true"
            if let ifRangeValidator, !ifRangeValidator.isEmpty {
                nextMeta["linkReplacementPinnedValidator"] = ifRangeValidator
            } else {
                nextMeta.removeValue(forKey: "linkReplacementPinnedValidator")
            }
        } else {
            nextMeta.removeValue(forKey: "linkReplacementStrict206")
            nextMeta.removeValue(forKey: "linkReplacementPinnedValidator")
        }
        if let safePage = session.sourcePageURL,
           let parsedPage = URL(string: safePage) {
            nextMeta["sourcePage"] = DownloadIdentityEvidence.sanitizeIdentityURL(parsedPage)
        } else if nextMeta["sourcePage"] == nil, let canon = evidence.canonicalURL {
            nextMeta["sourcePage"] = canon
        }
        nextMeta.removeValue(forKey: "linkReplacementStagingPath")
        nextMeta.removeValue(forKey: "linkReplacementRestartOpID")

        let updated = previousJob.withReplacedSource(
            sourcePath: safeSource,
            transientSourceURL: nextTransientURL,
            providerID: nextProviderID,
            engineID: nextEngineID,
            expectedSize: nextExpectedSize,
            allowOverwrite: previousJob.allowOverwrite,
            metadata: nextMeta,
            status: autoResume ? .queued : .paused,
            bytesDownloaded: resumeOffset,
            totalBytes: nextTotalBytes
        )

        // Persist FIRST; rollback in-memory job immediately if disk save throws.
        jobs[index] = updated
        do {
            try saveHistorySnapshot(jobs)
            lastHistorySave = Date()
            historySaveError = nil
        } catch {
            jobs[index] = previousJob
            throw LinkReplacementOperationError.persistenceFailed(error.localizedDescription)
        }

        // Re-key contiguous partial sidecar only AFTER atomic history save succeeds.
        if let sidecarURL = session.preVerifyPartial.sidecarURL,
           session.preVerifyPartial.format == .contiguousPart {
            try? PublicDownloadEngine.updateSidecarIdentity(
                at: sidecarURL,
                identityKey: updated.publicKey ?? updated.sourcePath,
                expectedSize: updated.expectedSize,
                sha256: evidence.contentSHA256,
                md5: updated.metadata["md5"],
                strongETag: evidence.strongETag,
                lastModified: evidence.lastModified,
                originHost: evidence.originHost
            )
        }

        // Step 6: Bump generation & start the same job UUID.
        nextReplacementGeneration += 1
        jobReplacementGenerations[session.jobID] = nextReplacementGeneration
        if autoResume {
            resumedFromPauseJobIDs.insert(session.jobID)
            startNextIfNeeded()
        }

        return LinkReplacementCommitReport(
            jobID: session.jobID,
            generation: nextReplacementGeneration,
            resumeOffset: resumeOffset,
            verificationWireBytes: verificationWireBytes,
            resumedWireBytesBaseline: 0,
            usedSeparateRestartStaging: false,
            stagingFilePath: nil
        )
    }

    /// Explicit user-confirmed restart using an isolated `<name>.downdone.restart-<opID>.part` staging file.
    /// Preserves old partial data and destination file until the new download completes cleanly.
    @discardableResult
    func restartJobWithNewLink(
        jobID: UUID,
        candidateURLString: String,
        confirmedByUser: Bool,
        preResolvedLink: ResolvedLink? = nil,
        sourcePageURL: String? = nil,
        isCapabilitySecretURL: Bool = false,
        allowOverwriteFinalDestination: Bool? = nil,
        autoStart: Bool = true,
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting,
        accountExists: ((String) -> Bool)? = nil
    ) async throws -> LinkReplacementCommitReport {
        guard confirmedByUser else {
            throw LinkReplacementOperationError.restartRequiresConfirmation
        }
        guard let candidateURL = URL(string: candidateURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw LinkReplacementOperationError.invalidJobState(L10n.t("Enter a valid http(s) URL."))
        }
        do {
            try HTTPURLPolicy.validate(candidateURL, allowLoopbackForTesting: allowLoopbackForTesting)
        } catch {
            throw LinkReplacementOperationError.invalidJobState(error.localizedDescription)
        }

        let (pinnedJob, generation, prePartial, _) = try await acquireAndQuiesceReplacement(
            for: jobID,
            accountExists: accountExists
        )
        defer { activeReplacementGenerations.removeValue(forKey: jobID) }

        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            throw LinkReplacementOperationError.jobNotFound
        }

        let opID = UUID().uuidString.prefix(8).lowercased()
        let dest = pinnedJob.destinationURL
        let stagingURL = dest
            .deletingLastPathComponent()
            .appendingPathComponent(".\(dest.lastPathComponent).downdone.restart-\(opID).part")

        let safeSource: String = {
            if let page = sourcePageURL, let parsedPage = URL(string: page) {
                return DownloadIdentityEvidence.sanitizeIdentityURL(parsedPage)
            }
            if isCapabilitySecretURL {
                var stripped = URLComponents(url: candidateURL, resolvingAgainstBaseURL: false)
                stripped?.user = nil
                stripped?.password = nil
                stripped?.fragment = nil
                stripped?.query = nil
                return stripped?.string ?? DownloadIdentityEvidence.sanitizeIdentityURL(candidateURL)
            }
            return DownloadIdentityEvidence.sanitizeIdentityURL(candidateURL)
        }()

        let nextTransientURL: URL? = if let directStr = preResolvedLink?.payload["directURL"], let direct = URL(string: directStr) {
            direct
        } else if isCapabilitySecretURL || safeSource != candidateURL.absoluteString {
            candidateURL
        } else {
            nil
        }

        let nextEngineID: DownloadEngineKind = (pinnedJob.engineID == .aria2 || pinnedJob.engineID == .publicHTTP || pinnedJob.engineID == .cloudPublic)
            ? .publicHTTP
            : pinnedJob.engineID

        var meta = pinnedJob.metadata
        meta["linkReplacementStagingPath"] = stagingURL.path
        meta["linkReplacementRestartOpID"] = opID
        meta["resumedWireBytes"] = "0"
        meta["verificationWireBytes"] = "0"
        meta["linkReplacementResumeOffset"] = "0"
        meta["linkReplacementGeneration"] = String(generation)
        meta.removeValue(forKey: "linkReplacementStrict206")
        meta.removeValue(forKey: "linkReplacementPinnedValidator")
        if let oldPart = prePartial.partialURL {
            meta["linkReplacementOldPartialPath"] = oldPart.path
        }
        if let oldSidecar = prePartial.sidecarURL {
            meta["linkReplacementOldSidecarPath"] = oldSidecar.path
        }
        if let oldAria2 = prePartial.aria2StateURL {
            meta["linkReplacementOldAria2Path"] = oldAria2.path
        }
        if let page = sourcePageURL, let parsedPage = URL(string: page) {
            meta["sourcePage"] = DownloadIdentityEvidence.sanitizeIdentityURL(parsedPage)
        }

        let updated = pinnedJob.withReplacedSource(
            sourcePath: safeSource,
            transientSourceURL: nextTransientURL,
            providerID: pinnedJob.providerID,
            engineID: nextEngineID,
            expectedSize: pinnedJob.expectedSize,
            allowOverwrite: allowOverwriteFinalDestination ?? pinnedJob.allowOverwrite,
            metadata: meta,
            status: autoStart ? .queued : .paused,
            bytesDownloaded: 0,
            totalBytes: pinnedJob.expectedSize
        )

        jobs[index] = updated
        do {
            try saveHistorySnapshot(jobs)
            lastHistorySave = Date()
            historySaveError = nil
        } catch {
            jobs[index] = pinnedJob
            throw LinkReplacementOperationError.persistenceFailed(error.localizedDescription)
        }

        if autoStart {
            startNextIfNeeded()
        }

        return LinkReplacementCommitReport(
            jobID: jobID,
            generation: generation,
            resumeOffset: 0,
            verificationWireBytes: 0,
            resumedWireBytesBaseline: 0,
            usedSeparateRestartStaging: true,
            stagingFilePath: stagingURL.path
        )
    }

    // MARK: Browser Replacement Session Binding

    func registerBrowserReplacementSession(
        sessionID: UUID,
        targetJobID: UUID
    ) async throws -> UInt64 {
        let (job, generation, _, _) = try await acquireAndQuiesceReplacement(for: targetJobID, accountExists: nil)
        activeReplacementGenerations.removeValue(forKey: targetJobID)
        boundBrowserReplacementTargets[sessionID] = (
            jobID: targetJobID,
            generation: generation,
            expectedFilename: job.name
        )
        return generation
    }

    func cancelBrowserReplacementSession(sessionID: UUID) {
        // Cancelling the browser leaves targetJobID and all of its partial data completely untouched.
        boundBrowserReplacementTargets.removeValue(forKey: sessionID)
    }

    func evaluateBrowserReplacementDownload(
        sessionID: UUID,
        suggestedFilename: String,
        candidateURLString: String,
        sourcePageURL: String?,
        preResolvedLink: ResolvedLink? = nil,
        allowFullPrefixRead: Bool = false,
        verifier: DownloadLinkReplacementVerifier = DownloadLinkReplacementVerifier(),
        accountExists: ((String) -> Bool)? = nil
    ) async throws -> BrowserReplacementCandidateResult {
        guard let binding = boundBrowserReplacementTargets[sessionID] else {
            throw LinkReplacementOperationError.staleOperationGeneration
        }
        let session = try await verifyReplacementLink(
            jobID: binding.jobID,
            candidateURLString: candidateURLString,
            preResolvedLink: preResolvedLink,
            sourcePageURL: sourcePageURL,
            isCapabilitySecretURL: true,
            allowFullPrefixRead: allowFullPrefixRead,
            verifier: verifier,
            accountExists: accountExists
        )
        let normExpected = binding.expectedFilename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normSuggested = suggestedFilename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isAmbiguous = !normExpected.isEmpty && !normSuggested.isEmpty && normExpected != normSuggested
        return BrowserReplacementCandidateResult(
            targetJobID: binding.jobID,
            isAmbiguousFilename: isAmbiguous,
            suggestedFilename: suggestedFilename,
            session: session
        )
    }

    // MARK: Replacement Invariant Helpers

    private func acquireAndQuiesceReplacement(
        for jobID: UUID,
        accountExists: ((String) -> Bool)?
    ) async throws -> (DownloadJob, UInt64, LocalPartialInspection, String?) {
        guard activeReplacementGenerations[jobID] == nil else {
            throw LinkReplacementOperationError.concurrentReplacementInProgress
        }
        guard let initial = jobs.first(where: { $0.id == jobID }) else {
            throw LinkReplacementOperationError.jobNotFound
        }
        try validateEligibleForLinkReplacement(initial, accountExists: accountExists)

        nextReplacementGeneration += 1
        let generation = nextReplacementGeneration
        activeReplacementGenerations[jobID] = generation
        jobReplacementGenerations[jobID] = generation

        // Step 2: Quiesce any active writer before reading partial bytes or mutating state.
        do {
            try await quiesceRunningWriter(for: jobID)
        } catch {
            activeReplacementGenerations.removeValue(forKey: jobID)
            throw error
        }

        guard let pinnedJob = jobs.first(where: { $0.id == jobID }) else {
            activeReplacementGenerations.removeValue(forKey: jobID)
            throw LinkReplacementOperationError.jobNotFound
        }
        do {
            try validateEligibleForLinkReplacement(pinnedJob, accountExists: accountExists)
        } catch {
            activeReplacementGenerations.removeValue(forKey: jobID)
            throw error
        }

        let prePartial: LocalPartialInspection
        do {
            prePartial = try LocalPartialInspection.inspect(job: pinnedJob, computePrefixHash: true)
        } catch {
            activeReplacementGenerations.removeValue(forKey: jobID)
            throw LinkReplacementOperationError.invalidJobState(error.localizedDescription)
        }
        let preVolumeUUID = pinnedJob.externalDestination?.uuid
        return (pinnedJob, generation, prePartial, preVolumeUUID)
    }

    private func quiesceRunningWriter(for jobID: UUID) async throws {
        if let job = jobs.first(where: { $0.id == jobID }), job.status.isActive {
            if let engine = engines[job.engineID] as? any PausableDownloadEngine {
                await engine.pause(jobID: jobID)
            } else {
                runningTasks[jobID]?.cancel()
            }
        }
        if let task = runningTasks[jobID] {
            await task.value
        }
        if runningTasks[jobID] != nil {
            throw LinkReplacementOperationError.writerDidNotStop
        }
    }

    private func validateEligibleForLinkReplacement(
        _ job: DownloadJob,
        accountExists: ((String) -> Bool)?
    ) throws {
        guard !job.isUpload,
              !job.isDirectory,
              job.status != .completed,
              job.status != .cancelled,
              job.engineID != .p2pShare,
              job.engineID != .lanShare,
              job.engineID != .torrent else {
            throw LinkReplacementOperationError.invalidJobState(
                L10n.t("Link replacement is only supported for unfinished file downloads.")
            )
        }
        if let accountExists,
           !job.accountID.isEmpty,
           ![ProviderID.http.rawValue, ProviderID.browser.rawValue, "local"].contains(job.accountID),
           !accountExists(job.accountID) {
            throw LinkReplacementOperationError.accountUnavailable
        }
        if let binding = job.externalDestination {
            if Self.externalPreflight(binding) != nil {
                throw LinkReplacementOperationError.externalVolumeMismatch
            }
            let disks = mountedDisks()
            guard let connected = binding.connectedDisk(in: disks),
                  let expectedUUID = binding.uuid,
                  connected.uuid == expectedUUID else {
                throw LinkReplacementOperationError.externalVolumeMismatch
            }
        }
    }

    private func validatePostVerifyInvariants(
        jobID: UUID,
        generation: UInt64,
        preVerifyJob: DownloadJob,
        prePartial: LocalPartialInspection,
        preVolumeUUID: String?,
        accountExists: ((String) -> Bool)?
    ) throws {
        guard jobReplacementGenerations[jobID] == generation,
              let current = jobs.first(where: { $0.id == jobID }),
              current.status != .completed,
              current.status != .cancelled,
              current.destinationURL == preVerifyJob.destinationURL,
              current.externalDestination?.uuid == preVolumeUUID else {
            throw LinkReplacementOperationError.jobMutatedDuringVerification
        }
        try validateEligibleForLinkReplacement(current, accountExists: accountExists)

        let postPartial = try LocalPartialInspection.inspect(job: current, computePrefixHash: true)
        guard postPartial.confirmedPrefixLength == prePartial.confirmedPrefixLength,
              postPartial.prefixSHA256 == prePartial.prefixSHA256 else {
            throw LinkReplacementOperationError.partialMutatedDuringVerification
        }
    }

    private func updateJob(_ jobID: UUID, _ mutate: (inout DownloadJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        var job = jobs[index]
        mutate(&job)
        jobs[index] = job
    }

    private func updateSleepAssertion() {
        if (preventSleepDuringDownloads || sleepAfterDownloads)
            && pendingPostDownloadAction == nil
            && jobs.contains(where: { $0.status.isActive }) {
            sleepPreventer.acquire()
        } else {
            sleepPreventer.release()
        }
    }

    private func resolvedPostDownloadAction() -> PostDownloadAction? {
        if sleepAfterDownloads && quitAfterDownloads { return .sleepAndQuit }
        if sleepAfterDownloads { return .sleep }
        if quitAfterDownloads { return .quit }
        return nil
    }

    private var hasPendingDownloadWork: Bool {
        jobs.contains(where: {
            $0.status.isActive || $0.status == .queued || $0.status == .waitingForDrive
        }) || !pendingNetworkRetryJobIDs.isEmpty
    }

    private func evaluatePostDownloadActionIfIdle() {
        guard !isShuttingDown, !hasPendingDownloadWork else { return }
        let hadCompletion = batchHadCompletion
        batchHadCompletion = false
        guard hadCompletion, let action = resolvedPostDownloadAction() else { return }
        startPostDownloadCountdown(for: action)
    }

    private func startPostDownloadCountdown(for action: PostDownloadAction) {
        postDownloadCountdownTask?.cancel()
        postDownloadActionError = nil
        guard postDownloadCountdownSeconds > 0 else {
            pendingPostDownloadAction = PendingPostDownloadAction(action: action, secondsRemaining: 0)
            executePendingPostDownloadActionNow()
            return
        }
        pendingPostDownloadAction = PendingPostDownloadAction(
            action: action,
            secondsRemaining: postDownloadCountdownSeconds
        )
        updateSleepAssertion()
        postDownloadCountdownTask = Task { @MainActor [weak self] in
            var remaining = self?.postDownloadCountdownSeconds ?? 0
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                remaining -= 1
                if remaining <= 0 {
                    self.executePendingPostDownloadActionNow()
                    return
                }
                if let current = self.pendingPostDownloadAction {
                    self.pendingPostDownloadAction = PendingPostDownloadAction(
                        action: current.action,
                        secondsRemaining: remaining
                    )
                } else {
                    return
                }
            }
        }
    }

    private func reconcilePendingPostDownloadAction() {
        guard let current = pendingPostDownloadAction else { return }
        guard let desired = resolvedPostDownloadAction() else {
            postDownloadCountdownTask?.cancel()
            postDownloadCountdownTask = nil
            pendingPostDownloadAction = nil
            updateSleepAssertion()
            return
        }
        if desired != current.action {
            pendingPostDownloadAction = PendingPostDownloadAction(
                action: desired,
                secondsRemaining: current.secondsRemaining
            )
        }
    }

    func cancelPendingPostDownloadAction(disarmSleep: Bool = true) {
        let hadPending = pendingPostDownloadAction != nil
        postDownloadCountdownTask?.cancel()
        postDownloadCountdownTask = nil
        pendingPostDownloadAction = nil
        if disarmSleep && sleepAfterDownloads {
            sleepAfterDownloads = false
        }
        if hadPending {
            updateSleepAssertion()
        }
    }

    func executePendingPostDownloadActionNow() {
        guard let pending = pendingPostDownloadAction else { return }
        postDownloadCountdownTask?.cancel()
        postDownloadCountdownTask = nil
        pendingPostDownloadAction = nil
        postDownloadActionError = nil
        if pending.action == .sleep || pending.action == .sleepAndQuit {
            sleepAfterDownloads = false
        }
        sleepPreventer.release()
        persistHistory(force: true)

        switch pending.action {
        case .sleep:
            if !systemSleepHandler() {
                postDownloadActionError = L10n.t("Could not put your Mac to sleep.")
            }
        case .quit:
            if let appQuitHandler {
                appQuitHandler()
            } else {
                onPostDownloadQuit?()
            }
        case .sleepAndQuit:
            if !systemSleepHandler() {
                postDownloadActionError = L10n.t("Could not put your Mac to sleep.")
            } else if let appQuitHandler {
                appQuitHandler()
            } else {
                onPostDownloadQuit?()
            }
        }
    }

    // MARK: - Command building

    /// Сохранено как точка входа для тестов и внешних вызовов;
    /// фактическую сборку аргументов выполняет rclone-адаптер.
    static func downloadArguments(
        for job: DownloadJob,
        rcEndpoint: RcloneRCEndpoint? = nil
    ) -> [String] {
        RcloneDownloadEngine.downloadArguments(for: job, rcEndpoint: rcEndpoint)
    }

    static func rcEnvironment(for endpoint: RcloneRCEndpoint?) -> [String: String]? {
        RcloneDownloadEngine.rcEnvironment(for: endpoint)
    }
}
