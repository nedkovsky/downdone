import Darwin
import Foundation

/// Потокобезопасное хранилище активных `#secret` ссылок в оперативной памяти (по `job.id`).
/// Никогда не записывается в `download-history.json` и не логируется.
final class P2PSecretVault: @unchecked Sendable {
    private let lock = NSLock()
    private var links: [UUID: P2PShareLink] = [:]

    func store(_ link: P2PShareLink, for jobID: UUID) {
        lock.lock()
        links[jobID] = link
        lock.unlock()
    }

    func load(jobID: UUID) -> P2PShareLink? {
        lock.lock()
        defer { lock.unlock() }
        return links[jobID]
    }

    func remove(jobID: UUID) {
        lock.lock()
        links.removeValue(forKey: jobID)
        lock.unlock()
    }
}

/// Приватное хранилище состояния 6-часового возобновления P2P-получения.
/// Хранит `secret` + `resumeToken` + смещения ТОЛЬКО в приватных файлах `0600`
/// в `Application Support/DownDone/p2p-resume/` (каталог `0700`).
/// Файлы немедленно удаляются при завершении, отмене или истечении срока действия.
struct P2PResumeStore: Sendable {
    let baseDirectory: URL

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            self.baseDirectory = ApplicationPaths.dataDirectory()
                .appendingPathComponent("p2p-resume", isDirectory: true)
        }
    }

    func stateFileURL(for jobID: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(jobID.uuidString).json", isDirectory: false)
    }

    func stagingDirectory(for jobID: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(jobID.uuidString).staging", isDirectory: true)
    }

    func save(_ state: P2PReceiverResumeState) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)
        try SecureFiles.writePrivateAtomic(data, to: stateFileURL(for: state.jobID))
    }

    func load(jobID: UUID, now: Date = Date()) -> P2PReceiverResumeState? {
        let url = stateFileURL(for: jobID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(P2PReceiverResumeState.self, from: data) else {
            delete(jobID: jobID)
            return nil
        }
        if state.expiresAt <= now {
            delete(jobID: jobID)
            return nil
        }
        return state
    }

    /// Ищет активное (непросроченное) состояние resume по `sessionId`,
    /// чтобы повторная вставка той же ссылки не запускала `mode=initial`.
    func load(sessionId: String, now: Date = Date()) -> P2PReceiverResumeState? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var bestMatch: P2PReceiverResumeState?
        for url in items where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let state = try? decoder.decode(P2PReceiverResumeState.self, from: data),
                  state.sessionId == sessionId,
                  state.expiresAt > now else {
                continue
            }
            if let current = bestMatch {
                if state.expiresAt > current.expiresAt {
                    bestMatch = state
                }
            } else {
                bestMatch = state
            }
        }
        return bestMatch
    }

    /// Перепривязывает существующее состояние resume (и каталог staging) к новому `jobID`.
    func adopt(state: P2PReceiverResumeState, toJobID newJobID: UUID) throws -> P2PReceiverResumeState {
        if state.jobID == newJobID {
            return state
        }
        let fm = FileManager.default
        let oldStaging = stagingDirectory(for: state.jobID)
        let newStaging = stagingDirectory(for: newJobID)
        if fm.fileExists(atPath: oldStaging.path) {
            if fm.fileExists(atPath: newStaging.path) {
                if let entries = try? fm.contentsOfDirectory(atPath: newStaging.path), entries.isEmpty {
                    try fm.removeItem(at: newStaging)
                }
            }
            if !fm.fileExists(atPath: newStaging.path) {
                try fm.moveItem(at: oldStaging, to: newStaging)
            }
        }
        let updated = P2PReceiverResumeState(
            jobID: newJobID,
            sessionId: state.sessionId,
            baseURLString: state.baseURLString,
            secretString: state.secretString,
            resumeTokenHex: state.resumeTokenHex,
            manifest: state.manifest,
            currentFileIndex: state.currentFileIndex,
            currentFileOffset: state.currentFileOffset,
            completedFiles: state.completedFiles,
            stagingRootPath: newStaging.path,
            destinationDirectoryPath: state.destinationDirectoryPath,
            allowOverwrite: state.allowOverwrite,
            expiresAt: Date().addingTimeInterval(P2PShareConstants.localResumeRetentionSeconds)
        )
        try save(updated)
        try? fm.removeItem(at: stateFileURL(for: state.jobID))
        return updated
    }

    func delete(jobID: UUID) {
        let fm = FileManager.default
        try? fm.removeItem(at: stateFileURL(for: jobID))
        try? fm.removeItem(at: stagingDirectory(for: jobID))
    }

    /// Удаляет просроченные (> 6 ч) или осиротевшие файлы resume при запуске приложения.
    static func cleanupExpired(
        in directory: URL = ApplicationPaths.dataDirectory().appendingPathComponent("p2p-resume", isDirectory: true),
        now: Date = Date()
    ) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var validJobIDs: Set<String> = []

        for url in items where url.pathExtension == "json" {
            let jobIDStr = url.deletingPathExtension().lastPathComponent
            if let data = try? Data(contentsOf: url),
               let state = try? decoder.decode(P2PReceiverResumeState.self, from: data),
               state.expiresAt > now {
                validJobIDs.insert(jobIDStr)
            } else {
                try? fm.removeItem(at: url)
                try? fm.removeItem(at: directory.appendingPathComponent("\(jobIDStr).staging", isDirectory: true))
            }
        }

        for url in items where url.pathExtension == "staging" {
            let jobIDStr = url.deletingPathExtension().lastPathComponent
            if !validJobIDs.contains(jobIDStr) {
                try? fm.removeItem(at: url)
            }
        }
    }
}

/// Движок приёма одноразовых P2P-ссылок (`DownloadEngineKind.p2pShare`).
/// Поддерживает паузу и 6-часовое возобновление (`mode = 0x02` + `tailHash`),
/// потоковую запись `.part` в приватный staging, проверку SHA-256 каждого файла,
/// безопасный перенос без перезаписи (если `allowOverwrite == false`) и
/// отправку `TRANSFER_COMPLETE_ACK { mode: "disk_saved" }` только после `fsync` + переноса.
@MainActor
final class P2PDownloadEngine: P2PResumableEngine {
    let kind: DownloadEngineKind = .p2pShare

    private let transportFactory: P2PTransportFactory
    private let resumeStore: P2PResumeStore
    private let secretVault: P2PSecretVault
    private let urlSession: URLSession?
    private let allowLoopback: Bool

    private var pauseRequested: Set<UUID> = []
    private var activeCoordinators: [UUID: ReceiverRunCoordinator] = [:]
    private var isTerminating = false

    init(
        transportFactory: @escaping P2PTransportFactory = P2PDefaultTransport.makeTransport,
        resumeStore: P2PResumeStore = P2PResumeStore(),
        secretVault: P2PSecretVault = P2PSecretVault(),
        urlSession: URLSession? = nil,
        allowLoopback: Bool = P2PShareLink.defaultAllowLoopback
    ) {
        self.transportFactory = transportFactory
        self.resumeStore = resumeStore
        self.secretVault = secretVault
        self.urlSession = urlSession
        self.allowLoopback = allowLoopback
    }

    func hasResumableState(jobID: UUID) -> Bool {
        resumeStore.load(jobID: jobID) != nil
    }

    func storeSecret(from url: URL, for jobID: UUID) {
        if let parsed = try? P2PShareLink.parse(url, allowLoopback: allowLoopback) {
            secretVault.store(parsed, for: jobID)
        }
    }

    func cleanupState(jobID: UUID) {
        secretVault.remove(jobID: jobID)
        resumeStore.delete(jobID: jobID)
    }

    func markTerminating() {
        isTerminating = true
    }

    func prepareForTermination() async {
        isTerminating = true
        let coordinators = Array(activeCoordinators.values)
        for coordinator in coordinators {
            await coordinator.pauseAndPersist()
        }
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        if let coordinator = activeCoordinators[jobID] {
            await coordinator.pauseAndPersist()
        }
    }

    func cancelQueued(job: DownloadJob) async {
        guard !isTerminating else { return }
        cleanupState(jobID: job.id)
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            activeCoordinators.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
        }

        if isTerminating {
            throw CancellationError()
        }

        let jobID = job.id
        let destinationDirectory = job.destinationDirectory

        // 1. Определяем режим: resume (из приватного 0600-файла) или initial (из transientSourceURL/vault).
        let mode: UInt8
        let link: P2PShareLink
        let stagingRootURL: URL
        let existingResumeState: P2PReceiverResumeState?
        let resumeTokenBytes: Data?

        if let saved = resumeStore.load(jobID: jobID) {
            guard let baseURL = URL(string: saved.baseURLString) else {
                resumeStore.delete(jobID: jobID)
                throw P2PShareError.invalidLink(
                    L10n.t("Invalid server address in saved resume state.")
                )
            }
            let sessionIdBytes = try P2PCrypto.base64UrlDecode(saved.sessionId)
            let secretBytes = try P2PCrypto.base64UrlDecode(saved.secretString)
            link = P2PShareLink(
                sessionId: saved.sessionId,
                sessionIdBytes: sessionIdBytes,
                secretString: saved.secretString,
                secretBytes: secretBytes,
                baseURL: baseURL
            )
            secretVault.store(link, for: jobID)
            resumeTokenBytes = try P2PCrypto.hexToBytes(saved.resumeTokenHex)
            stagingRootURL = URL(fileURLWithPath: saved.stagingRootPath, isDirectory: true)
            existingResumeState = saved
            mode = P2PWire.modeResume
        } else {
            let parsedLink: P2PShareLink
            if let transient = job.transientSourceURL {
                let parsed = try P2PShareLink.parse(transient, allowLoopback: allowLoopback)
                secretVault.store(parsed, for: jobID)
                parsedLink = parsed
            } else if let vaulted = secretVault.load(jobID: jobID) {
                parsedLink = vaulted
            } else {
                throw P2PShareError.missingSecret
            }
            if let matchedBySession = resumeStore.load(sessionId: parsedLink.sessionId),
               let adopted = try? resumeStore.adopt(state: matchedBySession, toJobID: jobID),
               let baseURL = URL(string: adopted.baseURLString),
               let sessionIdBytes = try? P2PCrypto.base64UrlDecode(adopted.sessionId),
               let secretBytes = try? P2PCrypto.base64UrlDecode(adopted.secretString),
               let tokenBytes = try? P2PCrypto.hexToBytes(adopted.resumeTokenHex) {
                let resumedLink = P2PShareLink(
                    sessionId: adopted.sessionId,
                    sessionIdBytes: sessionIdBytes,
                    secretString: adopted.secretString,
                    secretBytes: secretBytes,
                    baseURL: baseURL
                )
                secretVault.store(resumedLink, for: jobID)
                link = resumedLink
                resumeTokenBytes = tokenBytes
                stagingRootURL = URL(fileURLWithPath: adopted.stagingRootPath, isDirectory: true)
                existingResumeState = adopted
                mode = P2PWire.modeResume
            } else {
                link = parsedLink
                resumeTokenBytes = nil
                stagingRootURL = resumeStore.stagingDirectory(for: jobID)
                existingResumeState = nil
                mode = P2PWire.modeInitial
            }
        }

        try SecureFiles.ensurePrivateDirectory(stagingRootURL)

        let initialBytes: Int64
        let initialTotal: Int64?
        if let saved = existingResumeState {
            let doneBytes = saved.completedFiles.reduce(UInt64(0)) { $0 + $1.size }
            initialBytes = Int64(min(doneBytes + saved.currentFileOffset, UInt64(Int64.max)))
            initialTotal = Int64(min(saved.manifest.totalSize, UInt64(Int64.max)))
        } else {
            initialBytes = 0
            initialTotal = job.expectedSize
        }

        progress(DownloadEngineProgress(bytes: initialBytes, totalBytes: initialTotal, stage: .preparing))

        let coordinator = ReceiverRunCoordinator(
            jobID: jobID,
            link: link,
            mode: mode,
            resumeTokenBytes: resumeTokenBytes,
            existingResumeState: existingResumeState,
            stagingRootURL: stagingRootURL,
            destinationDirectory: destinationDirectory,
            allowOverwrite: job.allowOverwrite,
            resumeStore: resumeStore,
            transportFactory: transportFactory,
            urlSession: urlSession,
            progressHandler: progress
        )
        activeCoordinators[jobID] = coordinator

        do {
            try await withTaskCancellationHandler {
                try await coordinator.run()
            } onCancel: {
                Task {
                    await coordinator.cancelFromTask()
                }
            }

            // Успешное завершение: удаляем 0600 resume-файл, staging и секрет из памяти.
            if isTerminating {
                throw CancellationError()
            }
            resumeStore.delete(jobID: jobID)
            secretVault.remove(jobID: jobID)
        } catch {
            // При штатном завершении / перезагрузке Mac сохраняем checkpoint и не удаляем resume-данные.
            if isTerminating {
                await coordinator.persistLatestCheckpointIfPossible()
                throw CancellationError()
            }
            // КРИТИЧНО (M4): при внешней отмене (в т.ч. в гонке Pause -> Cancel)
            // немедленно удаляем 0600 resume-файл, staging и секрет из памяти.
            if Task.isCancelled || error is CancellationError {
                resumeStore.delete(jobID: jobID)
                secretVault.remove(jobID: jobID)
                throw CancellationError()
            }
            if pauseRequested.contains(jobID) {
                await coordinator.persistLatestCheckpointIfPossible()
                throw DownloadEngineError.pausedByUser
            }
            if Self.isTerminalSignalingError(error) {
                resumeStore.delete(jobID: jobID)
                secretVault.remove(jobID: jobID)
            } else {
                await coordinator.persistLatestCheckpointIfPossible()
            }
            throw error
        }
    }

    private static func isTerminalSignalingError(_ error: Error) -> Bool {
        if case P2PShareError.resumeExpired = error { return true }
        if case P2PShareError.signalingFailed(let code, _) = error {
            return ["SESSION_REVOKED", "SESSION_EXPIRED", "SESSION_COMPLETED", "SESSION_NOT_FOUND", "SESSION_ALREADY_CLAIMED"].contains(code)
        }
        return false
    }

    /// Безопасно перемещает проверенные файлы из приватного staging в каталог назначения
    /// без перезаписи существующих файлов (если `allowOverwrite == false`).
    nonisolated static func finalizeDeliveredFiles(
        manifest: P2PManifest,
        stagingRootURL: URL,
        destinationDirectory: URL,
        allowOverwrite: Bool
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        if !manifest.isMultiFile, manifest.files.count == 1 {
            let entry = manifest.files[0]
            let srcURL = try P2PPathPolicy.safeDestinationURL(root: stagingRootURL, relPath: entry.relPath)
            let rawName = URL(fileURLWithPath: entry.relPath).lastPathComponent
            let safeName = try P2PPathPolicy.validateShareName(rawName)
            let targetURL = uniqueTargetFileURL(
                in: destinationDirectory,
                fileName: safeName,
                allowOverwrite: allowOverwrite
            )
            try moveFileAtomically(from: srcURL, to: targetURL, allowOverwrite: allowOverwrite)
            guard fm.fileExists(atPath: targetURL.path) else {
                throw P2PShareError.ioError(L10n.t("Final file not found after moving."))
            }
            return targetURL
        }

        let safeFolderName = try P2PPathPolicy.validateShareName(manifest.shareName)
        let targetRoot = uniqueTargetFolderURL(
            in: destinationDirectory,
            folderName: safeFolderName,
            allowOverwrite: allowOverwrite
        )
        try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)

        for entry in manifest.files {
            let srcURL = try P2PPathPolicy.safeDestinationURL(root: stagingRootURL, relPath: entry.relPath)
            let dstURL = try P2PPathPolicy.safeDestinationURL(root: targetRoot, relPath: entry.relPath)
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try moveFileAtomically(from: srcURL, to: dstURL, allowOverwrite: allowOverwrite)
            guard fm.fileExists(atPath: dstURL.path) else {
                throw P2PShareError.ioError(
                    L10n.f("File \"%@\" not found after moving.", entry.relPath)
                )
            }
        }
        return targetRoot
    }

    /// LAN puts the entire verified tree on the destination volume before publishing it.
    nonisolated static func finalizeDeliveredFiles(
        manifest: P2PManifest,
        privateStagingFD: Int32,
        contentFD: Int32,
        destinationFD: Int32,
        destinationDirectory: URL
    ) throws -> URL {
        let isDirectory = manifest.isMultiFile
        let name = try P2PPathPolicy.validateShareName(manifest.shareName)
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let sourceFD = isDirectory ? privateStagingFD : contentFD
        let sourceName = isDirectory ? "files" : name
        for attempt in 1...10_000 {
            let candidate: String
            if attempt == 1 {
                candidate = name
            } else {
                let suffix = " (\(attempt))" + (ext.isEmpty ? "" : ".\(ext)")
                let suffixBytes = suffix.utf8.count > 245 ? " (\(attempt))" : suffix
                var shortened = stem
                while shortened.utf8.count + suffixBytes.utf8.count > 255 { shortened.removeLast() }
                candidate = shortened + suffixBytes
            }
            if renameatx_np(sourceFD, sourceName, destinationFD, candidate, UInt32(RENAME_EXCL)) == 0 {
                return destinationDirectory.appendingPathComponent(candidate, isDirectory: isDirectory)
            }
            guard errno == EEXIST else {
                throw P2PShareError.ioError(L10n.t("Could not save the local transfer."))
            }
        }
        throw P2PShareError.ioError(L10n.t("Could not save the local transfer."))
    }

    nonisolated private static func moveFileAtomically(from src: URL, to dst: URL, allowOverwrite: Bool) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            if allowOverwrite {
                _ = try fm.replaceItemAt(dst, withItemAt: src, backupItemName: nil, options: [])
                return
            } else {
                throw P2PShareError.ioError(
                    L10n.f("Destination file already exists: %@", dst.lastPathComponent)
                )
            }
        }
        try fm.moveItem(at: src, to: dst)
    }

    nonisolated private static func uniqueTargetFileURL(in directory: URL, fileName: String, allowOverwrite: Bool) -> URL {
        let base = directory.appendingPathComponent(fileName, isDirectory: false)
        if allowOverwrite || !FileManager.default.fileExists(atPath: base.path) {
            return base
        }
        let ext = base.pathExtension
        let stem = base.deletingPathExtension().lastPathComponent
        var attempt = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) (\(attempt))" : "\(stem) (\(attempt)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName, isDirectory: false)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            attempt += 1
        }
    }

    nonisolated private static func uniqueTargetFolderURL(in directory: URL, folderName: String, allowOverwrite: Bool) -> URL {
        let base = directory.appendingPathComponent(folderName, isDirectory: true)
        if allowOverwrite || !FileManager.default.fileExists(atPath: base.path) {
            return base
        }
        var attempt = 2
        while true {
            let candidate = directory.appendingPathComponent("\(folderName) (\(attempt))", isDirectory: true)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            attempt += 1
        }
    }
}

/// Внутренний координатор одного запуска приёма P2P (связывает Signaling WS, WebRTC Transport и `P2PReceiverProtocolSession`).
private actor ReceiverRunCoordinator {
    private let jobID: UUID
    private let link: P2PShareLink
    private let mode: UInt8
    private let resumeTokenBytes: Data?
    private var resumeState: P2PReceiverResumeState?
    private let stagingRootURL: URL
    private let destinationDirectory: URL
    private let allowOverwrite: Bool
    private let resumeStore: P2PResumeStore
    private let transportFactory: P2PTransportFactory
    private let urlSession: URLSession?
    private let progressHandler: @MainActor @Sendable (DownloadEngineProgress) -> Void

    private var signaling: P2PSignalingClient?
    private var transport: (any P2PDataChannelTransport)?
    private var protocolSession: P2PReceiverProtocolSession?
    private var transportTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var finishContinuation: CheckedContinuation<Void, Error>?
    private var finishResult: Result<Void, Error>?
    private var finished = false
    private var didCompleteProtocol = false
    private var isPaused = false
    private var senderWasOffline = false
    private var didReceiveOffer = false

    private var lastProgressEmit: Date = .distantPast
    private var speedAnchorDate: Date?
    private var speedAnchorBytes: UInt64 = 0
    private var smoothedSpeed: Double?
    private var detectedRoute: P2PTransportRoute?

    init(
        jobID: UUID,
        link: P2PShareLink,
        mode: UInt8,
        resumeTokenBytes: Data?,
        existingResumeState: P2PReceiverResumeState?,
        stagingRootURL: URL,
        destinationDirectory: URL,
        allowOverwrite: Bool,
        resumeStore: P2PResumeStore,
        transportFactory: @escaping P2PTransportFactory,
        urlSession: URLSession?,
        progressHandler: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) {
        self.jobID = jobID
        self.link = link
        self.mode = mode
        self.resumeTokenBytes = resumeTokenBytes
        self.resumeState = existingResumeState
        self.stagingRootURL = stagingRootURL
        self.destinationDirectory = destinationDirectory
        self.allowOverwrite = allowOverwrite
        self.resumeStore = resumeStore
        self.transportFactory = transportFactory
        self.urlSession = urlSession
        self.progressHandler = progressHandler
    }

    func run() async throws {
        if let finishResult {
            try finishResult.get()
            return
        }
        let client = P2PSignalingClient(baseURL: link.baseURL, urlSession: urlSession)
        self.signaling = client
        let stream = try client.connectWebSocket()

        let signalTask = Task { [weak self] in
            await self?.consumeSignaling(stream: stream, client: client)
        }

        defer {
            signalTask.cancel()
            teardownTransportAndTimers()
            client.close()
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if let finishResult {
                continuation.resume(with: finishResult)
            } else if finished {
                continuation.resume()
            } else {
                self.finishContinuation = continuation
            }
        }
    }

    func pauseAndPersist() async {
        guard !finished, !didCompleteProtocol else { return }
        isPaused = true
        await persistLatestCheckpointIfPossible()
        finish(with: .failure(DownloadEngineError.pausedByUser))
    }

    func cancelFromTask() async {
        if isPaused { return }
        finish(with: .failure(CancellationError()))
    }

    func persistLatestCheckpointIfPossible() async {
        guard !didCompleteProtocol else { return }
        guard let session = protocolSession else { return }
        await session.flushAndCloseOpenFile()
        guard var state = resumeState else { return }
        let snap = await session.currentProgressState()
        state.currentFileIndex = snap.fileIndex
        state.currentFileOffset = snap.offset
        state.completedFiles = snap.completedFiles
        state.expiresAt = Date().addingTimeInterval(P2PShareConstants.localResumeRetentionSeconds)
        self.resumeState = state
        try? resumeStore.save(state)
    }

    private func consumeSignaling(stream: AsyncStream<P2PSignalingEvent>, client: P2PSignalingClient) async {
        var didReceiveChallenge = false
        var didAuthOK = false
        self.didReceiveOffer = false

        for await event in stream {
            if finished { break }
            do {
                switch event {
                case .challenge(let nonce):
                    guard !didReceiveChallenge else {
                        throw P2PShareError.protocolError(
                            L10n.t("Duplicate CHALLENGE from signaling server.")
                        )
                    }
                    didReceiveChallenge = true
                    if mode == P2PWire.modeResume, let resumeTokenBytes {
                        try await client.sendAuthReceiverResume(
                            sessionId: link.sessionId,
                            resumeTokenBytes: resumeTokenBytes,
                            nonce: nonce
                        )
                    } else {
                        try await client.sendAuthReceiverInitial(
                            sessionId: link.sessionId,
                            secretBytes: link.secretBytes,
                            nonce: nonce
                        )
                    }

                case .authOK(let role, _, _, _, _, let senderOnline, let servers):
                    guard !didAuthOK, role == "receiver" else {
                        throw P2PShareError.protocolError(L10n.t("Invalid AUTH_OK response."))
                    }
                    didAuthOK = true
                    senderWasOffline = (senderOnline == false)
                    try startTransport(iceServers: servers, client: client)

                case .peerConnected(let role, _):
                    if role == "sender" {
                        senderWasOffline = false
                    }

                case .offer(let sdp):
                    guard didAuthOK, !didReceiveOffer, let transport, let protocolSession else {
                        throw P2PShareError.protocolError(L10n.t("Unexpected OFFER message."))
                    }
                    didReceiveOffer = true
                    senderWasOffline = false
                    try await protocolSession.setFingerprints(localSDP: nil, remoteSDP: sdp)
                    try transport.setRemoteDescription(sdp: sdp, type: "offer")

                case .iceCandidate(let candidate, let sdpMid, _):
                    if let transport {
                        try transport.addRemoteCandidate(candidate: candidate, sdpMid: sdpMid)
                    }

                case .bye:
                    if !didCompleteProtocol {
                        throw P2PShareError.protocolError(
                            L10n.t("The sender closed the connection before the transfer completed.")
                        )
                    }

                case .peerDisconnected:
                    if !didCompleteProtocol, transport?.isOpen != true {
                        throw P2PShareError.protocolError(
                            L10n.t("The sender disconnected before the transfer completed.")
                        )
                    }

                case .sessionRevoked:
                    if !didCompleteProtocol {
                        throw P2PShareError.signalingFailed(code: "SESSION_REVOKED", message: "")
                    }

                case .sessionExpired:
                    if !didCompleteProtocol {
                        throw P2PShareError.signalingFailed(code: "SESSION_EXPIRED", message: "")
                    }

                case .sessionCompleted:
                    if didCompleteProtocol {
                        finish(with: .success(()))
                        return
                    } else {
                        throw P2PShareError.signalingFailed(code: "SESSION_COMPLETED", message: "")
                    }

                case .error(let code, let message):
                    if !didCompleteProtocol {
                        throw P2PShareError.signalingFailed(code: code, message: message)
                    }

                case .closed:
                    if didCompleteProtocol {
                        finish(with: .success(()))
                        return
                    }
                    // Если DataChannel уже открыт, закрытие сигналинга не прерывает активную P2P-передачу.
                    if transport?.isOpen != true {
                        throw P2PShareError.signalingFailed(
                            code: "WS_CLOSED",
                            message: L10n.t("Connection to the signaling server was closed.")
                        )
                    }

                default:
                    break
                }
            } catch {
                finish(with: .failure(error))
                return
            }
        }

        if !finished {
            if didCompleteProtocol {
                finish(with: .success(()))
            } else if transport?.isOpen != true {
                finish(with: .failure(P2PShareError.signalingFailed(
                    code: "WS_CLOSED",
                    message: L10n.t("Connection to the signaling server was interrupted.")
                )))
            }
        }
    }

    private func startTransport(iceServers: [String], client: P2PSignalingClient) throws {
        let newTransport = try transportFactory(iceServers)
        self.transport = newTransport

        let jobID = self.jobID
        let link = self.link
        let stagingRootURL = self.stagingRootURL
        let destinationDirectory = self.destinationDirectory
        let allowOverwrite = self.allowOverwrite
        let resumeStore = self.resumeStore

        let hooks = P2PReceiverHooks(
            onManifestReceived: { [weak self] manifest, tokenBytes in
                guard let self else { throw CancellationError() }
                try await self.handleManifestReceived(
                    manifest: manifest,
                    tokenBytes: tokenBytes,
                    jobID: jobID,
                    link: link,
                    stagingRootURL: stagingRootURL,
                    destinationDirectory: destinationDirectory,
                    allowOverwrite: allowOverwrite,
                    resumeStore: resumeStore
                )
            },
            onStateCheckpoint: { [weak self] fileIndex, offset, completedFiles in
                await self?.handleCheckpoint(fileIndex: fileIndex, offset: offset, completedFiles: completedFiles)
            },
            onProgress: { [weak self] bytesReceived, totalBytes, stage in
                Task { [weak self] in
                    await self?.emitProgress(bytesReceived: bytesReceived, totalBytes: totalBytes, stage: stage)
                }
            },
            onBeforeCompleteAck: { [weak self] manifest, _ in
                await self?.emitProgress(
                    bytesReceived: manifest.totalSize,
                    totalBytes: manifest.totalSize,
                    stage: .finishing,
                    force: true
                )
                let deliveredURL = try P2PDownloadEngine.finalizeDeliveredFiles(
                    manifest: manifest,
                    stagingRootURL: stagingRootURL,
                    destinationDirectory: destinationDirectory,
                    allowOverwrite: allowOverwrite
                )
                await self?.emitProgress(
                    bytesReceived: manifest.totalSize,
                    totalBytes: manifest.totalSize,
                    stage: .finishing,
                    force: true,
                    deliveredName: deliveredURL.lastPathComponent,
                    deliveredDestinationURL: deliveredURL,
                    deliveredIsDirectory: manifest.isMultiFile
                )
            }
        )

        let session = P2PReceiverProtocolSession(
            sessionIdBytes: link.sessionIdBytes,
            secretBytes: link.secretBytes,
            mode: mode,
            stagingRootURL: stagingRootURL,
            transport: newTransport,
            hooks: hooks,
            resumeTokenBytes: resumeTokenBytes,
            existingManifest: resumeState?.manifest,
            startFileIndex: resumeState?.currentFileIndex ?? 0,
            startFileOffset: resumeState?.currentFileOffset ?? 0,
            completedFiles: resumeState?.completedFiles ?? []
        )
        self.protocolSession = session

        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(P2PShareConstants.connectTimeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.handleConnectTimeout()
        }

        transportTask = Task { [weak self] in
            await self?.consumeTransport(transport: newTransport, session: session, client: client)
        }
    }

    private func consumeTransport(
        transport: any P2PDataChannelTransport,
        session: P2PReceiverProtocolSession,
        client: P2PSignalingClient
    ) async {
        for await event in transport.events {
            if finished { break }
            do {
                switch event {
                case .localDescription(let sdp, let type):
                    try await session.setFingerprints(localSDP: sdp, remoteSDP: nil)
                    if type.lowercased() == "answer" {
                        try await client.sendAnswer(sdp: sdp)
                    }

                case .localCandidate(let candidate, let sdpMid):
                    try? await client.sendIceCandidate(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: 0)

                case .dataChannelOpen:
                    connectTimeoutTask?.cancel()
                    connectTimeoutTask = nil
                    if let route = transport.selectedRoute {
                        detectedRoute = route
                    }
                    try await session.handleTransportOpen()

                case .dataChannelMessage(let data):
                    try await session.handleIncomingMessage(data)
                    if await session.isCompleted() {
                        didCompleteProtocol = true
                        finish(with: .success(()))
                        return
                    }

                case .bufferedAmountLow:
                    break

                case .dataChannelClosed:
                    if didCompleteProtocol {
                        finish(with: .success(()))
                        return
                    }
                    if isPaused {
                        finish(with: .failure(DownloadEngineError.pausedByUser))
                        return
                    }
                    throw P2PShareError.protocolError(
                        L10n.t("Data channel closed before the download completed.")
                    )

                case .iceStateChanged(let state):
                    if state == .connected || state == .completed,
                       let route = transport.selectedRoute {
                        detectedRoute = route
                    }
                    if state == .failed && !didCompleteProtocol {
                        throw P2PShareError.natFailure
                    }

                case .connectionStateChanged(let state):
                    if state == .failed && !didCompleteProtocol {
                        throw P2PShareError.natFailure
                    }

                case .error(let msg):
                    if !didCompleteProtocol {
                        throw P2PShareError.protocolError(msg)
                    }
                }
            } catch {
                finish(with: .failure(error))
                return
            }
        }
    }

    private func handleConnectTimeout() {
        guard !finished, !didCompleteProtocol else { return }
        if transport?.isOpen != true {
            if senderWasOffline && !didReceiveOffer {
                finish(with: .failure(P2PShareError.signalingFailed(code: "SENDER_OFFLINE", message: "")))
            } else {
                finish(with: .failure(P2PShareError.natFailure))
            }
        }
    }

    private func handleManifestReceived(
        manifest: P2PManifest,
        tokenBytes: Data?,
        jobID: UUID,
        link: P2PShareLink,
        stagingRootURL: URL,
        destinationDirectory: URL,
        allowOverwrite: Bool,
        resumeStore: P2PResumeStore
    ) throws {
        if mode == P2PWire.modeInitial {
            guard let tokenBytes else {
                throw P2PShareError.protocolError(
                    L10n.t("Invalid resumeToken format in manifest")
                )
            }
            let cleanManifest = P2PManifest(
                version: manifest.version,
                shareName: manifest.shareName,
                totalSize: manifest.totalSize,
                isMultiFile: manifest.isMultiFile,
                files: manifest.files,
                resumeToken: nil
            )
            let state = P2PReceiverResumeState(
                jobID: jobID,
                sessionId: link.sessionId,
                baseURLString: link.baseURL.absoluteString,
                secretString: link.secretString,
                resumeTokenHex: P2PCrypto.bytesToHex(tokenBytes),
                manifest: cleanManifest,
                currentFileIndex: 0,
                currentFileOffset: 0,
                completedFiles: [],
                stagingRootPath: stagingRootURL.path,
                destinationDirectoryPath: destinationDirectory.path,
                allowOverwrite: allowOverwrite,
                expiresAt: Date().addingTimeInterval(P2PShareConstants.localResumeRetentionSeconds)
            )
            try resumeStore.save(state)
            self.resumeState = state
        }
        emitProgress(
            bytesReceived: (resumeState?.completedFiles.reduce(UInt64(0)) { $0 + $1.size } ?? 0)
                + (resumeState?.currentFileOffset ?? 0),
            totalBytes: manifest.totalSize,
            stage: .downloading,
            force: true,
            deliveredName: manifest.shareName,
            deliveredIsDirectory: manifest.isMultiFile
        )
    }

    private func handleCheckpoint(fileIndex: Int, offset: UInt64, completedFiles: [P2PVerifiedFile]) {
        guard var state = resumeState else { return }
        state.currentFileIndex = fileIndex
        state.currentFileOffset = offset
        state.completedFiles = completedFiles
        state.expiresAt = Date().addingTimeInterval(P2PShareConstants.localResumeRetentionSeconds)
        self.resumeState = state
        try? resumeStore.save(state)
    }

    private func emitProgress(
        bytesReceived: UInt64,
        totalBytes: UInt64,
        stage: DownloadStage,
        force: Bool = false,
        deliveredName: String? = nil,
        deliveredDestinationURL: URL? = nil,
        deliveredIsDirectory: Bool? = nil
    ) {
        let now = Date()
        if !force && stage == .downloading && now.timeIntervalSince(lastProgressEmit) < 0.1 {
            return
        }
        lastProgressEmit = now

        if let anchorDate = speedAnchorDate {
            let dt = now.timeIntervalSince(anchorDate)
            if dt >= 0.25 && bytesReceived >= speedAnchorBytes {
                let instant = Double(bytesReceived - speedAnchorBytes) / dt
                smoothedSpeed = smoothedSpeed.map { $0 * 0.7 + instant * 0.3 } ?? instant
                speedAnchorDate = now
                speedAnchorBytes = bytesReceived
            }
        } else {
            speedAnchorDate = now
            speedAnchorBytes = bytesReceived
        }

        let speed = smoothedSpeed.flatMap { $0 > 0 ? $0 : nil }
        let eta: TimeInterval?
        if let speed, totalBytes > bytesReceived {
            eta = Double(totalBytes - bytesReceived) / speed
        } else {
            eta = nil
        }

        let snapshot = DownloadEngineProgress(
            bytes: Int64(min(bytesReceived, UInt64(Int64.max))),
            totalBytes: Int64(min(totalBytes, UInt64(Int64.max))),
            speed: speed,
            eta: eta,
            stage: stage,
            deliveredName: deliveredName,
            deliveredDestinationURL: deliveredDestinationURL,
            deliveredIsDirectory: deliveredIsDirectory,
            p2pRoute: detectedRoute
        )
        let handler = progressHandler
        Task { @MainActor in
            handler(snapshot)
        }
    }

    private func teardownTransportAndTimers() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        transportTask?.cancel()
        transportTask = nil
        transport?.close()
        transport = nil
    }

    private func finish(with result: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        finishResult = result
        teardownTransportAndTimers()
        signaling?.close()
        let cont = finishContinuation
        finishContinuation = nil
        cont?.resume(with: result)
    }
}
