import Combine
import Foundation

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

/// Результат поиска существующей торрент-сессии в выбранной папке назначения.
enum TorrentExistingSessionMatch: Equatable, Sendable {
    case matchingJob(DownloadJob)
    case externalControlFile(URL)
    case conflictingControlFile(URL)
}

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

    private static let preventSleepDefaultsKey = "DownDone.preventSleepDuringDownloads"

    let maxConcurrentDownloads: Int
    @Published private(set) var maxConcurrentTorrentDownloads: Int
    private let historyStore: DownloadHistoryStore
    private let torrentStore: TorrentSessionStore
    private let engines: [DownloadEngineKind: any DownloadEngine]
    private let sleepPreventer = SleepPreventer()
    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    private var lanCancellations: [UUID: @MainActor () async -> Void] = [:]
    private var cancellationRequested: Set<UUID> = []
    private var resumedFromPauseJobIDs: Set<UUID> = []
    private var lastHistorySave: Date = .distantPast
    private var speedSamples: [UUID: SpeedSample] = [:]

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
        torrentStore: TorrentSessionStore = TorrentSessionStore(),
        maxConcurrentTorrentDownloads: Int? = nil,
        leaseAwareServiceProvider: LeaseAwareServiceProvider? = nil,
        serviceProvider: @escaping ServiceProvider
    ) {
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.historyStore = historyStore
        self.torrentStore = torrentStore
        self.preventSleepDuringDownloads = (UserDefaults.standard.object(forKey: Self.preventSleepDefaultsKey) as? Bool) ?? true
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
            .p2pShare: p2pEngine ?? P2PDownloadEngine()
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
        self.jobs = historyStore.load()
    }

    // MARK: - Derived state

    var activeJobs: [DownloadJob] {
        jobs.filter { $0.status.isActive }
    }

    var queuedJobs: [DownloadJob] {
        jobs.filter { $0.status == .queued }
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
            let targetPath = job.destinationURL.standardizedFileURL.path
            let isSuperseded = enumerated.contains { otherIndex, other in
                guard other.id != job.id else { return false }
                guard other.destinationURL.standardizedFileURL.path == targetPath else { return false }
                if other.addedAt != job.addedAt {
                    return other.addedAt > job.addedAt
                }
                return otherIndex > index
            }
            return isSuperseded ? nil : job
        }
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
            $0.accountID == accountID && ($0.status == .queued || $0.status.isActive)
        }
    }

    // MARK: - Queue control

    @discardableResult
    func enqueue(_ requests: [DownloadRequest]) -> [UUID] {
        guard !requests.isEmpty else { return [] }
        var resultingIDs: [UUID] = []
        var newJobs: [DownloadJob] = []

        for request in requests {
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

            let job = DownloadJob(request: request)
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
        persistHistory(force: true)
        startNextIfNeeded()
        return resultingIDs
    }

    /// Возвращает true, если активное задание поддерживает честную паузу
    /// без потери прогресса на текущем этапе.
    func canPause(_ job: DownloadJob) -> Bool {
        guard job.status.isActive,
              engines[job.engineID] is any PausableDownloadEngine else {
            return false
        }
        if job.metadata["browserDownload"] == "true" {
            return false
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
        guard let job = jobs.first(where: { $0.id == jobID }),
              canPause(job),
              let engine = engines[job.engineID] as? any PausableDownloadEngine else {
            return
        }

        await engine.pause(jobID: jobID)
        if let task = runningTasks[jobID] {
            await task.value
        }
        if let current = jobs.first(where: { $0.id == jobID }), current.status.isActive {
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
            }
        }
    }

    func setMaxConcurrentTorrentDownloads(_ value: Int) {
        let clamped = TorrentSettings.clampConcurrency(value)
        guard clamped != maxConcurrentTorrentDownloads else { return }
        maxConcurrentTorrentDownloads = clamped
        startNextIfNeeded()
    }

    func cancel(jobID: UUID) async {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }

        switch job.status {
        case .queued:
            resumedFromPauseJobIDs.remove(jobID)
            if let engine = engines[job.engineID] {
                await engine.cancelQueued(job: job)
            }
            updateJob(jobID) { job in
                job.status = .cancelled
                job.completedAt = Date()
                job.errorMessage = L10n.t("Download cancelled before starting.")
            }
            persistHistory(force: true)
            startNextIfNeeded()
            updateSleepAssertion()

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
                finishJob(jobID, status: .cancelled, errorMessage: L10n.t("Download cancelled."))
            }

        case .paused:
            resumedFromPauseJobIDs.remove(jobID)
            if job.engineID == .p2pShare, let engine = engines[job.engineID] {
                await engine.cancelQueued(job: job)
            }
            updateJob(jobID) { job in
                job.status = .cancelled
                job.completedAt = Date()
                job.errorMessage = L10n.t("Download cancelled.")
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

        case .completed, .failed, .cancelled, .interrupted:
            break
        }
    }

    private func matchesPausedJob(_ existing: DownloadJob, request: DownloadRequest) -> Bool {
        guard existing.status == .paused else { return false }
        guard existing.destinationURL.standardizedFileURL.path == request.destinationURL.standardizedFileURL.path,
              existing.sourcePath == request.sourcePath,
              existing.engineID == request.engineID,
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
        return copy
    }

    /// Возвращает true, если задание можно повторить (включая `.p2pShare`
    /// с активным 6-часовым состоянием возобновления после перезапуска).
    func canRetry(_ job: DownloadJob) -> Bool {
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
        guard job.status == .completed, job.engineID != .p2pShare, job.engineID != .lanShare else {
            return false
        }
        if job.engineID == .torrent {
            return torrentStore.hasSource(job.id)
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
        case .preparing, .downloading, .queued:
            return true
        case .completed:
            return false
        }
    }

    @discardableResult
    func retry(jobID: UUID) -> UUID? {
        guard let job = jobs.first(where: { $0.id == jobID }), canRetry(job) else {
            return nil
        }
        // H1: для .p2pShare с сохранённым 6-часовым состоянием (p2p-resume/<jobID>.json)
        // возобновляем на месте с тем же UUID, сохраняя bytesDownloaded и allowOverwrite.
        if job.engineID == .p2pShare,
           (job.status == .failed || job.status == .interrupted),
           let p2p = engines[.p2pShare] as? any P2PResumableEngine,
           p2p.hasResumableState(jobID: job.id) {
            resumedFromPauseJobIDs.insert(job.id)
            updateJob(job.id) { current in
                current.status = .queued
                current.completedAt = nil
                current.errorMessage = nil
                current.stage = nil
                current.speed = nil
                current.eta = nil
            }
            persistHistory(force: true)
            startNextIfNeeded()
            return job.id
        }
        let request = DownloadRequest(
            job: job,
            torrentSourceJobID: job.engineID == .torrent ? job.id : nil
        )
        return enqueue([request]).first
    }

    @discardableResult
    func redownload(jobID: UUID) -> UUID? {
        guard let job = jobs.first(where: { $0.id == jobID }), canRedownload(job) else {
            return nil
        }
        let request = DownloadRequest(
            job: job,
            torrentSourceJobID: job.engineID == .torrent ? job.id : nil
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
            let targetPath = target.destinationURL.standardizedFileURL.path
            for (otherIndex, other) in jobs.enumerated() where other.id != target.id {
                guard other.status == .failed || other.status == .cancelled else { continue }
                guard other.destinationURL.standardizedFileURL.path == targetPath else { continue }
                let isOlder = (other.addedAt != target.addedAt) ? (other.addedAt < target.addedAt) : (otherIndex < index)
                if isOlder {
                    idsToRemove.insert(other.id)
                }
            }
        }

        let removedJobs = jobs.filter { idsToRemove.contains($0.id) }
        jobs.removeAll { idsToRemove.contains($0.id) }
        cleanupP2PStates(for: removedJobs)
        cleanupTorrentDirectories(for: removedJobs)
        persistHistory(force: true)
        return true
    }

    /// Удаляет из списка все задания из блока «Требуют внимания»
    /// (ошибки и отменённые). Файлы на диске не удаляются.
    func clearAttentionJobs() {
        let removed = jobs.filter { $0.status == .cancelled || $0.status == .failed }
        jobs.removeAll { $0.status == .cancelled || $0.status == .failed }
        cleanupP2PStates(for: removed)
        cleanupTorrentDirectories(for: removed)
        persistHistory(force: true)
    }

    /// Очищает историю завершённых/ошибочных/отменённых/прерванных заданий.
    /// Активные и ожидающие задания сохраняются, файлы на диске не удаляются.
    func clearHistory() {
        let removed = jobs.filter { $0.status.isTerminal }
        jobs.removeAll { $0.status.isTerminal }
        cleanupP2PStates(for: removed)
        cleanupTorrentDirectories(for: removed)
        persistHistory(force: true)
    }

    /// Идентификаторы всех незавершённых торрент-заданий (активных, в очереди
    /// и на паузе). Их приватные каталоги метаданных никогда не очищаются.
    var protectedTorrentJobIDs: Set<UUID> {
        Set(jobs.filter { !$0.status.isTerminal && $0.engineID == .torrent }.map(\.id))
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

    /// Аварийное завершение при выходе из приложения: отменяет Tasks,
    /// что через ProcessRunner отправляет rclone сигнал завершения.
    func cancelAllImmediately() {
        persistHistory(force: true)
        for task in runningTasks.values {
            task.cancel()
        }
        sleepPreventer.release()
    }

    // MARK: - Execution

    /// An accepted LAN socket is already live, so it uses a separate execution slot.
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
        persistHistory(force: true)
        updateSleepAssertion()
    }

    func updateLANReceive(id: UUID, progress: DownloadEngineProgress) {
        guard lanCancellations[id] != nil else { return }
        applyProgress(progress, to: id)
    }

    func finishLANReceive(id: UUID, result: Result<URL, Error>) {
        guard lanCancellations.removeValue(forKey: id) != nil else { return }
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

    private func startNextIfNeeded() {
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
            job.stage = job.engineID == .ytdlp ? .preparing : nil
            job.torrentPrivacy = nil
            if !job.isDirectory {
                job.totalBytes = job.totalBytes ?? job.expectedSize
            }
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.resolveEngineAndRun(jobID)
        }
        runningTasks[jobID] = task
    }

    private func resolveEngineAndRun(_ jobID: UUID) async {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }

        if Task.isCancelled || cancellationRequested.contains(jobID) {
            finishJob(jobID, status: .cancelled, errorMessage: L10n.t("Download cancelled."))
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

        let progressCallback: @MainActor @Sendable (DownloadEngineProgress) -> Void = { [weak self] snapshot in
            self?.applyProgress(snapshot, to: jobID)
        }

        do {
            try await engine.download(job: job, progress: progressCallback)
            finishJob(jobID, status: .completed)
        } catch TorrentEngineError.pausedByUser {
            if cancellationRequested.contains(jobID) || Task.isCancelled {
                finishJob(jobID, status: .cancelled, errorMessage: L10n.t("Download cancelled."))
            } else {
                finishJob(jobID, status: .paused)
            }
        } catch DownloadEngineError.pausedByUser {
            if cancellationRequested.contains(jobID) || Task.isCancelled {
                await engine.cancelQueued(job: job)
                finishJob(jobID, status: .cancelled, errorMessage: L10n.t("Download cancelled."))
            } else {
                finishJob(jobID, status: .paused)
            }
        } catch P2PShareError.pausedByUser {
            if cancellationRequested.contains(jobID) || Task.isCancelled {
                await engine.cancelQueued(job: job)
                finishJob(jobID, status: .cancelled, errorMessage: L10n.t("Download cancelled."))
            } else {
                finishJob(jobID, status: .paused)
            }
        } catch is CancellationError {
            if job.engineID == .p2pShare {
                await engine.cancelQueued(job: job)
            }
            finishJob(jobID, status: .cancelled, errorMessage: L10n.t("Download cancelled."))
        } catch {
            finishJob(jobID, status: .failed, errorMessage: error.localizedDescription)
        }
    }

    private func applyProgress(_ snapshot: DownloadEngineProgress, to jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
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
        updateJob(jobID) { job in
            job.status = status
            if status != .paused {
                job.completedAt = Date()
            }
            job.speed = nil
            job.eta = nil
            job.uploadSpeed = nil
            job.peerCount = nil
            job.seederCount = nil
            job.uploadedBytes = nil
            job.seedRatio = nil
            job.torrentPrivacy = nil
            job.p2pRoute = nil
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

            case .failed:
                job.errorMessage = errorMessage ?? L10n.t("Unknown download error.")

            case .cancelled:
                job.errorMessage = errorMessage ?? L10n.t("Download cancelled.")

            case .interrupted:
                job.errorMessage = errorMessage ?? L10n.t("Download was interrupted.")

            case .paused:
                job.errorMessage = nil

            case .queued, .preparing, .downloading:
                break
            }
        }

        runningTasks.removeValue(forKey: jobID)
        cancellationRequested.remove(jobID)
        resumedFromPauseJobIDs.remove(jobID)
        speedSamples.removeValue(forKey: jobID)
        persistHistory(force: true)
        startNextIfNeeded()
        updateSleepAssertion()
    }

    private func persistHistory(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastHistorySave) >= Self.historySaveInterval else {
            return
        }
        lastHistorySave = now

        do {
            try historyStore.save(jobs)
            historySaveError = nil
        } catch {
            historySaveError = error.localizedDescription
        }
    }

    private func updateJob(_ jobID: UUID, _ mutate: (inout DownloadJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        var job = jobs[index]
        mutate(&job)
        jobs[index] = job
    }

    private func updateSleepAssertion() {
        if preventSleepDuringDownloads && jobs.contains(where: { $0.status.isActive }) {
            sleepPreventer.acquire()
        } else {
            sleepPreventer.release()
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
