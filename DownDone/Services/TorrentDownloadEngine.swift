import Darwin
import Foundation

enum TorrentEngineError: LocalizedError, Equatable {
    case notInstalled
    case missingMetadata
    case missingSource
    case invalidSelection
    case destinationExists
    case controlConflict
    case destinationUnavailable
    case unsafePath(String)
    case insufficientSpace
    case startupFailed(String)
    case processFailed(Int32)
    case rpcFailed(String)
    case downloadFailed(Int?)
    case verificationFailed(String)
    case pausedByUser

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            L10n.t("aria2 not found. BitTorrent downloads are unavailable.")
        case .missingMetadata:
            L10n.t("The task has no verified torrent metadata.")
        case .missingSource:
            L10n.t("Original torrent metadata was not found. Add the torrent again.")
        case .invalidSelection:
            L10n.t("No torrent files selected.")
        case .destinationExists:
            L10n.t("The destination file or folder already exists. Choose another name or remove the old data manually.")
        case .controlConflict:
            L10n.t("The destination folder already has an incomplete aria2 torrent session. Resume the existing task or choose another folder.")
        case .destinationUnavailable:
            L10n.t("The destination folder does not exist, is not writable, or is on a disconnected drive.")
        case .unsafePath(let path):
            L10n.f("Unsafe save path: %@.", path)
        case .insufficientSpace:
            L10n.t("Not enough free disk space for the selected torrent files.")
        case .startupFailed(let details):
            L10n.f("Failed to start aria2 for the torrent. %@", details)
        case .processFailed(let code):
            L10n.f("aria2 exited with an error (code %lld).", Int64(code))
        case .rpcFailed(let details):
            L10n.f("Local aria2 RPC failure. %@", details)
        case .downloadFailed(let code):
            if let code {
                L10n.f("aria2 failed to download the torrent (code %lld).", Int64(code))
            } else {
                L10n.t("aria2 failed to download the torrent.")
            }
        case .verificationFailed(let details):
            L10n.f("Downloaded file verification failed. %@", details)
        case .pausedByUser:
            L10n.t("Download paused.")
        }
    }
}

/// BitTorrent-движок поверх встроенного aria2c. Очередь, история, прогресс,
/// сон и рабочие каталоги остаются в DownloadManager; движок выполняет одно
/// задание и управляет одним процессом aria2.
@MainActor
final class TorrentDownloadEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .torrent

    private let locator: @MainActor () -> URL?
    private let store: TorrentSessionStore
    private let settingsProvider: @MainActor () -> TorrentSettings
    private let policy: TorrentNetworkPolicy
    private let runner: any ProcessRunning
    private var pauseRequested: Set<UUID> = []

    init(
        locator: @escaping @MainActor () -> URL? = { Aria2Locator.currentExecutableURL() },
        store: TorrentSessionStore = TorrentSessionStore(),
        settingsProvider: @escaping @MainActor () -> TorrentSettings = { TorrentSettings.load() },
        policy: TorrentNetworkPolicy = .appDefault,
        runner: any ProcessRunning = ProcessRunner.shared
    ) {
        self.locator = locator
        self.store = store
        self.settingsProvider = settingsProvider
        self.policy = policy
        self.runner = runner
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        guard let aria2URL = locator() else {
            throw TorrentEngineError.notInstalled
        }
        guard let torrentInfo = job.torrent else {
            throw TorrentEngineError.missingMetadata
        }
        guard !torrentInfo.selectedIndices.isEmpty else {
            throw TorrentEngineError.invalidSelection
        }
        guard let sourceData = store.loadSource(job.id) else {
            throw TorrentEngineError.missingSource
        }

        // Повторная проверка перед запуском: история могла быть изменена,
        // а source.torrent — подменён. Парсер детерминированно строит тот же
        // info hash и план путей.
        let metadata: TorrentMetadata
        do {
            metadata = try TorrentMetadataParser.parse(
                data: sourceData,
                sourceKind: torrentInfo.metadata.sourceKind,
                sanitizedMagnet: torrentInfo.metadata.sanitizedMagnet,
                policy: policy
            )
        } catch {
            throw TorrentEngineError.verificationFailed(error.localizedDescription)
        }
        guard metadata.infoHash == torrentInfo.metadata.infoHash else {
            throw TorrentEngineError.verificationFailed(L10n.t("info hash does not match the saved task"))
        }
        try validatePlan(torrentInfo, metadata: metadata)

        try prepareDestination(job: job, info: torrentInfo)

        let destinationDirectory = job.destinationURL.deletingLastPathComponent()
        let controlURL = destinationDirectory
            .appendingPathComponent("\(torrentInfo.output.controlName).aria2", isDirectory: false)
        let isResume = FileManager.default.fileExists(atPath: controlURL.path)
        SecureFiles.hideFromFinderIfPresent(controlURL)
        defer { SecureFiles.hideFromFinderIfPresent(controlURL) }

        guard let endpoint = Aria2RPCEndpoint.make() else {
            throw TorrentEngineError.rpcFailed(L10n.t("failed to allocate a local port"))
        }
        guard let listenPort = TorrentPortAllocator.allocateTCP(),
              let dhtPort = TorrentPortAllocator.allocateUDP() else {
            throw TorrentEngineError.startupFailed(L10n.t("failed to allocate BitTorrent port"))
        }

        let runtimeDirectory: URL
        do {
            runtimeDirectory = try store.makeRuntimeDirectory(job.id)
        } catch {
            throw TorrentEngineError.destinationUnavailable
        }
        defer { store.removeRuntimeDirectory(runtimeDirectory) }

        let configuration = try TorrentRuntimeConfiguration.create(
            directory: runtimeDirectory,
            endpoint: endpoint,
            destinationDirectory: destinationDirectory,
            listenPort: listenPort,
            dhtPort: dhtPort,
            isPrivate: metadata.isPrivate,
            settings: settingsProvider(),
            dhtFilePath: metadata.isPrivate ? nil : store.dhtFileURL.path
        )

        let selection = torrentInfo.selectedIndices.sorted()
        let arguments = Self.arguments(
            configurationPath: configuration.fileURL.path,
            torrentPath: store.sourceURL(job.id).path,
            destinationDirectory: destinationDirectory,
            gid: configuration.gid,
            selection: selection,
            plan: torrentInfo.output,
            isResume: isResume
        )

        let processState = TorrentProcessState()
        let processTask = Task { [runner] in
            defer { processState.markFinished() }
            return try await runner.run(
                executableURL: aria2URL,
                arguments: arguments,
                timeout: 7 * 24 * 60 * 60,
                environment: nil,
                onOutput: nil
            )
        }
        defer {
            processTask.cancel()
            pauseRequested.remove(job.id)
        }

        let rpc = Aria2RPCClient(endpoint: endpoint)
        do {
            try await rpc.waitUntilReady()
            SecureFiles.hideFromFinderIfPresent(controlURL)
        } catch {
            processTask.cancel()
            if let result = try? await processTask.value, result.exitCode != 0 {
                throw TorrentEngineError.startupFailed(L10n.f("exit code %lld", Int64(result.exitCode)))
            }
            throw TorrentEngineError.startupFailed(L10n.t("local RPC did not respond"))
        }

        var consecutiveRPCFailures = 0
        var lastStatus: Aria2TorrentStatus?
        var transferStarted = isResume

        do {
            while true {
                try Task.checkCancellation()
                SecureFiles.hideFromFinderIfPresent(controlURL)

                if pauseRequested.contains(job.id) {
                    await Self.stop(processTask: processTask, rpc: rpc, graceful: true)
                    throw TorrentEngineError.pausedByUser
                }

                do {
                    if let status = try await rpc.torrentStatus(gid: configuration.gid) {
                        consecutiveRPCFailures = 0
                        lastStatus = status
                        if status.completedLength > 0 || status.hasPeers {
                            transferStarted = true
                        }
                        report(
                            status,
                            info: torrentInfo,
                            transferStarted: transferStarted,
                            progress: progress
                        )

                        if status.isError {
                            await Self.stop(processTask: processTask, rpc: rpc, graceful: false)
                            throw TorrentEngineError.downloadFailed(status.errorCode)
                        }
                        if status.isComplete, !status.verifyIntegrityPending {
                            break
                        }
                    }
                } catch let error as Aria2RPCError {
                    consecutiveRPCFailures += 1
                    if processState.isFinished {
                        // Процесс мог завершиться сразу после скачивания.
                        break
                    }
                    if consecutiveRPCFailures >= 30 {
                        throw TorrentEngineError.rpcFailed(error.localizedDescription)
                    }
                }

                try await Task.sleep(nanoseconds: 500_000_000)
            }

            await Self.stop(processTask: processTask, rpc: rpc, graceful: true)
            if let lastStatus, !lastStatus.isComplete {
                // Последний RPC-снимок не подтвердил завершение: проверяем
                // файлы, но не выдаём это за успех aria2.
                _ = lastStatus
            }

            progress(DownloadEngineProgress(
                bytes: torrentInfo.selectedSize,
                totalBytes: torrentInfo.selectedSize,
                speed: nil,
                eta: 0,
                stage: .verifying,
                uploadSpeed: nil,
                peerCount: 0,
                seederCount: 0
            ))
            try verifyResult(job: job, info: torrentInfo)
        } catch is CancellationError {
            await Self.stop(processTask: processTask, rpc: rpc, graceful: true)
            throw CancellationError()
        } catch let error as TorrentEngineError {
            if case .pausedByUser = error {
                throw error
            }
            await Self.stop(processTask: processTask, rpc: rpc, graceful: false)
            throw error
        } catch {
            await Self.stop(processTask: processTask, rpc: rpc, graceful: false)
            throw error
        }
    }

    // MARK: - Destination

    private func prepareDestination(job: DownloadJob, info: TorrentJobInfo) throws {
        let parent = job.destinationURL.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.isWritableFile(atPath: parent.path) else {
            throw TorrentEngineError.destinationUnavailable
        }

        let controlURL = parent.appendingPathComponent("\(info.output.controlName).aria2", isDirectory: false)
        let controlExists = FileManager.default.fileExists(atPath: controlURL.path)
        let destinationExists = FileManager.default.fileExists(atPath: job.destinationURL.path)

        if controlExists {
            guard job.metadata["torrentResume"] == "true",
                  TorrentControlFile.infoHash(at: controlURL) == info.metadata.infoHash else {
                throw TorrentEngineError.controlConflict
            }
        }

        if destinationExists {
            let values = try? job.destinationURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true {
                throw TorrentEngineError.unsafePath(L10n.t("destination folder or file is a symbolic link"))
            }
            if !controlExists {
                if values?.isDirectory == true {
                    let contents = try? FileManager.default.contentsOfDirectory(atPath: job.destinationURL.path)
                    guard job.allowOverwrite, contents?.isEmpty == true else {
                        throw TorrentEngineError.destinationExists
                    }
                    try? FileManager.default.removeItem(at: job.destinationURL)
                } else {
                    guard job.allowOverwrite else {
                        throw TorrentEngineError.destinationExists
                    }
                    try? FileManager.default.removeItem(at: job.destinationURL)
                }
            }
        }

        try ensureNoSymlinkComponents(
            relativePaths: info.output.relativePaths.values,
            root: parent
        )

        if !controlExists, info.selectedSize > 0 {
            let values = try? parent.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            )
            if let available = values?.volumeAvailableCapacityForImportantUsage,
               available > 0,
               available < info.selectedSize + 16 * 1024 * 1024 {
                throw TorrentEngineError.insufficientSpace
            }
        }
    }

    private func ensureNoSymlinkComponents(
        relativePaths: some Sequence<String>,
        root: URL
    ) throws {
        for path in relativePaths {
            try TorrentPathPolicy.validateRelativeOutputPath(path)
            var current = root
            let components = path.split(separator: "/").map(String.init)
            for component in components {
                current.appendPathComponent(component, isDirectory: false)
                guard FileManager.default.fileExists(atPath: current.path) else { break }
                let values = try? current.resourceValues(forKeys: [.isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    throw TorrentEngineError.unsafePath(L10n.t("symbolic link inside the save path"))
                }
            }
        }
    }

    private func validatePlan(_ info: TorrentJobInfo, metadata: TorrentMetadata) throws {
        guard info.metadata.infoHash == metadata.infoHash else {
            throw TorrentEngineError.verificationFailed(L10n.t("info hash mismatch"))
        }
        guard !info.selectedIndices.isEmpty else {
            throw TorrentEngineError.invalidSelection
        }
        let known = Set(metadata.files.map(\.index))
        guard info.selectedIndices.allSatisfy({ known.contains($0) }) else {
            throw TorrentEngineError.invalidSelection
        }
        guard !info.output.relativePaths.isEmpty else {
            throw TorrentEngineError.unsafePath(L10n.t("empty output plan"))
        }
        for index in info.selectedIndices {
            guard let path = info.output.relativePaths[index] else {
                throw TorrentEngineError.unsafePath(L10n.f("missing path for file %lld", Int64(index)))
            }
            try TorrentPathPolicy.validateRelativeOutputPath(path)
            let first = path.split(separator: "/").first.map(String.init) ?? ""
            guard first == info.output.rootName else {
                throw TorrentEngineError.unsafePath(L10n.t("path escapes the torrent root"))
            }
            guard let file = metadata.file(at: index), file.length >= 0 else {
                throw TorrentEngineError.invalidSelection
            }
        }
    }

    // MARK: - Verification

    private func verifyResult(job: DownloadJob, info: TorrentJobInfo) throws {
        let parent = job.destinationURL.deletingLastPathComponent()
        var actualTotal: Int64 = 0

        for file in info.selectedFiles {
            guard let relative = info.output.relativePaths[file.index] else {
                throw TorrentEngineError.verificationFailed(L10n.f("missing path for file %lld", Int64(file.index)))
            }
            let url = parent.appendingPathComponent(relative, isDirectory: false)
            guard Self.isContained(url, in: parent) else {
                throw TorrentEngineError.unsafePath(relative)
            }
            try ensureNoSymlinkComponents(relativePaths: [relative], root: parent)

            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let attributes,
                  let type = attributes[.type] as? FileAttributeType,
                  type == .typeRegular else {
                throw TorrentEngineError.verificationFailed(L10n.f("file not found: %@", relative))
            }
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            guard size == file.length else {
                throw TorrentEngineError.verificationFailed(
                    L10n.f("size mismatch for \"%@\": expected %lld, got %lld", relative, file.length, size)
                )
            }
            let (sum, overflow) = actualTotal.addingReportingOverflow(size)
            actualTotal = overflow ? Int64.max : sum
        }

        guard actualTotal == info.selectedSize else {
            throw TorrentEngineError.verificationFailed(
                L10n.t("total size of selected files did not match")
            )
        }
    }

    nonisolated static func isContained(_ child: URL, in root: URL) -> Bool {
        let childPath = child.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return childPath == rootPath || childPath.hasPrefix(rootPath + "/")
    }

    // MARK: - Progress

    private func report(
        _ status: Aria2TorrentStatus,
        info: TorrentJobInfo,
        transferStarted: Bool,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) {
        let selected = Set(info.selectedIndices)
        let total = info.selectedSize
        let completed = min(
            total,
            max(0, status.completedLength(forSelected: selected))
        )
        let speed = status.downloadSpeed
        let eta: TimeInterval?
        if let speed, speed > 0, total > completed {
            eta = Double(total - completed) / speed
        } else if status.isComplete {
            eta = 0
        } else {
            eta = nil
        }

        let stage: DownloadStage
        if status.isComplete || status.verifyIntegrityPending {
            stage = .verifying
        } else if !transferStarted && !status.hasPeers && completed == 0 {
            stage = .waitingForPeers
        } else {
            stage = .downloading
        }

        progress(DownloadEngineProgress(
            bytes: completed,
            totalBytes: total,
            speed: speed,
            eta: eta,
            stage: stage,
            uploadSpeed: status.uploadSpeed,
            peerCount: status.connections,
            seederCount: status.seeders
        ))
    }

    // MARK: - Process control

    private static func stop(
        processTask: Task<ProcessResult, Error>,
        rpc: Aria2RPCClient,
        graceful: Bool
    ) async {
        if graceful {
            try? await rpc.saveSession()
            await rpc.shutdown(force: false)
        } else {
            await rpc.shutdown(force: true)
        }

        // Даём aria2 до 5 секунд на сохранение control-файла. После этого
        // завершаем процесс штатным SIGTERM через ProcessRunner.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    _ = try? await processTask.value
                } onCancel: {
                    processTask.cancel()
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: graceful ? 5_000_000_000 : 1_000_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
        processTask.cancel()
    }

    // MARK: - Arguments

    nonisolated static func arguments(
        configurationPath: String,
        torrentPath: String,
        destinationDirectory: URL,
        gid: String,
        selection: [Int],
        plan: TorrentOutputPlan,
        isResume: Bool
    ) -> [String] {
        var arguments: [String] = [
            "--conf-path=\(configurationPath)",
            "--stop-with-process=\(getpid())",
            "--dir=\(destinationDirectory.path)",
            "--gid=\(gid)",
            "--torrent-file=\(torrentPath)",
            "--select-file=\(selection.map(String.init).joined(separator: ","))",
            "--bt-remove-unselected-file=false",
            "--seed-time=0",
            "--seed-ratio=0",
            "--check-integrity=\(isResume ? "true" : "false")"
        ]
        for index in selection {
            guard let relative = plan.relativePaths[index] else { continue }
            arguments.append("--index-out=\(index)=\(relative)")
        }
        return arguments
    }
}

/// Потокобезопасный признак завершения процесса для опроса RPC.
private final class TorrentProcessState: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }
}

/// Приватный конфиг aria2. RPC-секрет хранится только здесь (0600) и не
/// попадает в аргументы процесса, историю или диагностику.
struct TorrentRuntimeConfiguration {
    let directoryURL: URL
    let fileURL: URL
    let gid: String

    static func create(
        directory: URL,
        endpoint: Aria2RPCEndpoint,
        destinationDirectory: URL,
        listenPort: UInt16,
        dhtPort: UInt16,
        isPrivate: Bool,
        settings: TorrentSettings,
        dhtFilePath: String? = nil
    ) throws -> TorrentRuntimeConfiguration {
        let gid = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(16)
            .lowercased()
        let session = directory.appendingPathComponent("aria2.session", isDirectory: false)
        let lines = configurationLines(
            endpoint: endpoint,
            sessionPath: session.path,
            listenPort: listenPort,
            dhtPort: dhtPort,
            isPrivate: isPrivate,
            settings: settings,
            dhtFilePath: dhtFilePath
        )
        // destinationDirectory намеренно не пишется в конфиг: путь передаётся
        // отдельным аргументом и не может разорвать строку конфига.
        _ = destinationDirectory

        let file = directory.appendingPathComponent("aria2.conf", isDirectory: false)
        do {
            try SecureFiles.createPrivateFile(
                at: file,
                contents: Data((lines.joined(separator: "\n") + "\n").utf8)
            )
        } catch {
            throw TorrentEngineError.rpcFailed(L10n.t("failed to create private config"))
        }
        return TorrentRuntimeConfiguration(directoryURL: directory, fileURL: file, gid: String(gid))
    }
    static func configurationLines(
        endpoint: Aria2RPCEndpoint,
        sessionPath: String,
        listenPort: UInt16,
        dhtPort: UInt16,
        isPrivate: Bool,
        settings: TorrentSettings,
        dhtFilePath: String? = nil
    ) -> [String] {
        var lines: [String] = [
            "enable-rpc=true",
            "rpc-listen-all=false",
            "rpc-listen-port=\(endpoint.port)",
            "rpc-secret=\(endpoint.secret)",
            "rpc-allow-origin-all=false",
            "listen-port=\(listenPort)",
            "dht-listen-port=\(dhtPort)",
            "enable-dht=\(isPrivate ? "false" : "true")",
            "enable-dht6=false",
            "enable-peer-exchange=\(isPrivate ? "false" : "true")",
            "bt-enable-lpd=false",
            "follow-torrent=false",
            "seed-time=0",
            "seed-ratio=0",
            "bt-seed-unverified=false",
            "file-allocation=none",
            "auto-save-interval=1",
            "save-session=\(sessionPath)",
            "save-session-interval=1",
            "allow-overwrite=false",
            "auto-file-renaming=false",
            "bt-max-peers=200",
            "console-log-level=warn",
            "quiet=true",
            "show-console-readout=false",
            "summary-interval=0"
        ]
        if !isPrivate {
            lines.append("dht-entry-point=router.bittorrent.com:6881")
            if let dhtFilePath, !dhtFilePath.isEmpty {
                lines.append("dht-file-path=\(dhtFilePath)")
            }
        }
        if let limit = settings.downloadLimitBytesPerSecond {
            lines.append("max-overall-download-limit=\(limit)")
        }
        if let limit = settings.uploadLimitBytesPerSecond {
            lines.append("max-overall-upload-limit=\(limit)")
        }
        return lines
    }

}
