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
    case unsafeNetworkAddress(String)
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
        case .unsafeNetworkAddress(let address):
            L10n.f("The torrent references a local or reserved address: %@.", address)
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

protocol TorrentProxyProtocol: Sendable {
    var proxyURL: String { get }
    func stop()
}

extension Aria2SafeProxy: TorrentProxyProtocol {}

protocol TorrentRPCClientProtocol: Sendable {
    func waitUntilReady(timeout: TimeInterval) async throws
    func torrentStatus(gid: String) async throws -> Aria2TorrentStatus?
    func saveSession() async throws
    func shutdown(force: Bool) async
}

extension Aria2RPCClient: TorrentRPCClientProtocol {}

/// BitTorrent-движок поверх встроенного aria2c. Очередь, история, прогресс,
/// сон и рабочие каталоги остаются в DownloadManager; движок выполняет одно
/// задание и управляет одним процессом aria2.
@MainActor
final class TorrentDownloadEngine: PausableDownloadEngine, SeedingStoppableEngine {
    typealias ProxyFactory = @Sendable (_ allowLocalForTesting: Bool) async throws -> any TorrentProxyProtocol
    typealias RPCFactory = @Sendable (Aria2RPCEndpoint) -> any TorrentRPCClientProtocol

    struct DestinationPreparation: Equatable, Sendable {
        let controlExists: Bool
        let shouldVerifyExisting: Bool

        var shouldCheckIntegrity: Bool {
            controlExists || shouldVerifyExisting
        }
    }

    private enum TorrentStopOutcome: Sendable {
        case exited(ProcessResult)
        case failed(any Error)
        case timedOut
    }

    let kind: DownloadEngineKind = .torrent

    private let locator: @MainActor () -> URL?
    private let store: TorrentSessionStore
    private let settingsProvider: @MainActor () -> TorrentSettings
    private let policy: TorrentNetworkPolicy
    private let runner: any ProcessRunning
    private let proxyFactory: ProxyFactory
    private let rpcFactory: RPCFactory
    private var pauseRequested: Set<UUID> = []
    private var stopSeedingRequested: Set<UUID> = []
    private var activeRPCClients: [UUID: any TorrentRPCClientProtocol] = [:]

    init(
        locator: @escaping @MainActor () -> URL? = { Aria2Locator.currentExecutableURL() },
        store: TorrentSessionStore = TorrentSessionStore(),
        settingsProvider: @escaping @MainActor () -> TorrentSettings = { TorrentSettings.load() },
        policy: TorrentNetworkPolicy = .appDefault,
        runner: any ProcessRunning = ProcessRunner.shared,
        proxyFactory: @escaping ProxyFactory = { allowLocalForTesting in
            try await Aria2SafeProxy.start(
                allowLoopbackForTesting: allowLocalForTesting,
                restrictToStandardPorts: false
            )
        },
        rpcFactory: @escaping RPCFactory = { endpoint in
            Aria2RPCClient(endpoint: endpoint)
        }
    ) {
        self.locator = locator
        self.store = store
        self.settingsProvider = settingsProvider
        self.policy = policy
        self.runner = runner
        self.proxyFactory = proxyFactory
        self.rpcFactory = rpcFactory
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
    }

    func stopSeeding(jobID: UUID) async {
        stopSeedingRequested.insert(jobID)
        if let rpc = activeRPCClients[jobID] {
            try? await rpc.saveSession()
            await rpc.shutdown(force: false)
        }
    }

    func prepareForTermination() async {
        let clients = Array(activeRPCClients.values)
        guard !clients.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for rpc in clients {
                group.addTask {
                    try? await rpc.saveSession()
                    await rpc.shutdown(force: false)
                }
            }
        }
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            pauseRequested.remove(job.id)
            stopSeedingRequested.remove(job.id)
            activeRPCClients.removeValue(forKey: job.id)
        }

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

        // Загружаем и валидируем приватные сетевые переопределения (только для
        // публичных торрентов). Выполняем pre-flight DNS-проверку трекеров и web seed.
        let overrides = metadata.isPrivate ? nil : store.loadNetworkOverrides(job.id)
        var extraTrackers: [String] = []
        var extraWebSeeds: [String] = []
        if let overrides {
            for raw in overrides.extraTrackers {
                let tracker = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tracker.isEmpty else { continue }
                guard !tracker.contains(","), !tracker.contains("\r"), !tracker.contains("\n"),
                      policy.validateTracker(tracker) else {
                    throw TorrentEngineError.unsafeNetworkAddress(tracker)
                }
                if !extraTrackers.contains(tracker) {
                    extraTrackers.append(tracker)
                }
            }
            for raw in overrides.extraWebSeeds {
                let seed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !seed.isEmpty else { continue }
                guard !seed.contains("\r"), !seed.contains("\n"),
                      policy.validateWebSeed(seed) else {
                    throw TorrentEngineError.unsafeNetworkAddress(seed)
                }
                if !extraWebSeeds.contains(seed) {
                    extraWebSeeds.append(seed)
                }
            }
        }

        if !policy.allowLocalForTesting {
            let extracted = Self.extractNetworkURLs(from: sourceData)
            try await Self.validateNetworkURLsWithDNS(
                trackers: extracted.trackers + extraTrackers,
                webSeeds: extracted.webSeeds + extraWebSeeds,
                policy: policy
            )
        }

        let preparation = try prepareDestination(job: job, info: torrentInfo)

        let destinationDirectory = job.destinationURL.deletingLastPathComponent()
        let controlURL = destinationDirectory
            .appendingPathComponent("\(torrentInfo.output.controlName).aria2", isDirectory: false)
        let isResume = preparation.shouldCheckIntegrity
        SecureFiles.hideFromFinderIfPresent(controlURL)
        defer { SecureFiles.hideFromFinderIfPresent(controlURL) }

        let settings = settingsProvider()

        guard let endpoint = Aria2RPCEndpoint.make() else {
            throw TorrentEngineError.rpcFailed(L10n.t("failed to allocate a local port"))
        }
        guard let listenPort = TorrentPortAllocator.resolveTCP(preferred: settings.manualListenPort),
              let dhtPort = TorrentPortAllocator.resolveUDP(preferred: settings.manualDHTPort) else {
            throw TorrentEngineError.startupFailed(L10n.t("failed to allocate BitTorrent port"))
        }

        let proxy: any TorrentProxyProtocol
        do {
            proxy = try await proxyFactory(policy.allowLocalForTesting)
        } catch {
            throw TorrentEngineError.startupFailed(L10n.t("secure proxy failed to start"))
        }
        defer { proxy.stop() }

        let runtimeDirectory: URL
        do {
            runtimeDirectory = try store.makeRuntimeDirectory(job.id)
        } catch {
            throw TorrentEngineError.destinationUnavailable
        }
        defer { store.removeRuntimeDirectory(runtimeDirectory) }

        var effectiveTorrentPath = store.sourceURL(job.id).path
        if !metadata.isPrivate,
           !extraWebSeeds.isEmpty,
           let augmentedData = Self.injectingExtraWebSeeds(extraWebSeeds, into: sourceData) {
            let runtimeTorrentURL = runtimeDirectory.appendingPathComponent("runtime.torrent", isDirectory: false)
            do {
                try SecureFiles.createPrivateFile(at: runtimeTorrentURL, contents: augmentedData)
                effectiveTorrentPath = runtimeTorrentURL.path
            } catch {
                throw TorrentEngineError.rpcFailed(L10n.t("failed to create private config"))
            }
        }

        let p2pSettings = P2PConnectivitySettings.load()
        var effectiveSettings = settings
        if p2pSettings.enableIpv6 {
            effectiveSettings.enableDHT6 = true
        }
        let allowDiscovery = !metadata.isPrivate && !effectiveSettings.disablePeerDiscovery
        let configuration = try TorrentRuntimeConfiguration.create(
            directory: runtimeDirectory,
            endpoint: endpoint,
            destinationDirectory: destinationDirectory,
            listenPort: listenPort,
            dhtPort: dhtPort,
            isPrivate: metadata.isPrivate,
            settings: effectiveSettings,
            dhtFilePath: allowDiscovery ? store.dhtFileURL.path : nil,
            dht6FilePath: (allowDiscovery && effectiveSettings.enableDHT6) ? store.dht6FileURL.path : nil,
            proxyURL: proxy.proxyURL,
            extraTrackers: extraTrackers
        )

        let portLeaseHolder = TorrentPortLeaseHolder()
        let portMappingTask: Task<Void, Never>? = p2pSettings.enablePortMapping ? Task {
            var acquired: [RouterPortMappingLease] = []
            if let tcpLease = await RouterPortMapper.map(port: listenPort, protocolKind: .tcp) {
                acquired.append(tcpLease)
            }
            if allowDiscovery, let udpLease = await RouterPortMapper.map(port: dhtPort, protocolKind: .udp) {
                acquired.append(udpLease)
            }
            await portLeaseHolder.storeOrRelease(acquired)
        } : nil
        defer {
            portMappingTask?.cancel()
            Task.detached(priority: .utility) {
                await portLeaseHolder.releaseAll()
            }
        }

        let selection = torrentInfo.selectedIndices.sorted()
        let arguments = Self.arguments(
            configurationPath: configuration.fileURL.path,
            torrentPath: effectiveTorrentPath,
            destinationDirectory: destinationDirectory,
            gid: configuration.gid,
            selection: selection,
            plan: torrentInfo.output,
            isResume: isResume,
            settings: settings
        )

        let processState = TorrentProcessState()
        let processTask = Task { [runner] in
            defer { processState.markFinished() }
            return try await runner.run(
                executableURL: aria2URL,
                arguments: arguments,
                timeout: 7 * 24 * 60 * 60,
                environment: Aria2RuntimeEnvironment.merging(["NO_PROXY": "", "no_proxy": ""], for: aria2URL),
                onOutput: nil
            )
        }
        defer {
            processTask.cancel()
        }

        let rpc = rpcFactory(endpoint)
        activeRPCClients[job.id] = rpc
        do {
            try await rpc.waitUntilReady(timeout: 10)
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
        var enteredSeeding = false
        var downloadCompleted = false
        var stopOutcome: TorrentStopOutcome?

        do {
            while true {
                if enteredSeeding, stopSeedingRequested.contains(job.id) {
                    downloadCompleted = true
                    stopOutcome = await Self.stop(
                        processTask: processTask,
                        rpc: rpc,
                        graceful: true,
                        processFinished: processState.isFinished
                    )
                    break
                }
                try Task.checkCancellation()
                SecureFiles.hideFromFinderIfPresent(controlURL)

                if pauseRequested.contains(job.id) {
                    if enteredSeeding {
                        pauseRequested.remove(job.id)
                    } else {
                        _ = await Self.stop(
                            processTask: processTask,
                            rpc: rpc,
                            graceful: true,
                            processFinished: processState.isFinished
                        )
                        throw TorrentEngineError.pausedByUser
                    }
                }

                do {
                    if let status = try await rpc.torrentStatus(gid: configuration.gid) {
                        consecutiveRPCFailures = 0
                        lastStatus = status
                        if status.completedLength > 0 || status.hasPeers {
                            transferStarted = true
                        }
                        if status.isSeeder, settings.seedAfterDownload {
                            enteredSeeding = true
                            downloadCompleted = true
                            let total = torrentInfo.selectedSize
                            let ratio: Double? = total > 0
                                ? Double(status.uploadLength) / Double(total)
                                : nil
                            progress(DownloadEngineProgress(
                                bytes: total,
                                totalBytes: total,
                                speed: 0,
                                eta: nil,
                                stage: .seeding,
                                uploadSpeed: status.uploadSpeed,
                                peerCount: status.connections,
                                seederCount: status.seeders,
                                uploadedBytes: status.uploadLength,
                                seedRatio: ratio,
                                torrentPrivacy: settings.privacyModes
                            ))
                            if stopSeedingRequested.contains(job.id) {
                                stopOutcome = await Self.stop(
                                    processTask: processTask,
                                    rpc: rpc,
                                    graceful: true,
                                    processFinished: processState.isFinished
                                )
                                break
                            }
                        } else {
                            report(
                                status,
                                info: torrentInfo,
                                transferStarted: transferStarted,
                                privacy: settings.privacyModes,
                                progress: progress
                            )
                        }

                        if status.isError {
                            _ = await Self.stop(
                                processTask: processTask,
                                rpc: rpc,
                                graceful: false,
                                processFinished: processState.isFinished
                            )
                            throw TorrentEngineError.downloadFailed(status.errorCode)
                        }
                        if status.isComplete, !status.verifyIntegrityPending {
                            downloadCompleted = true
                            break
                        }
                    }
                } catch let error as Aria2RPCError {
                    consecutiveRPCFailures += 1
                    if enteredSeeding && stopSeedingRequested.contains(job.id) {
                        downloadCompleted = true
                        break
                    }
                    if processState.isFinished {
                        // Процесс мог завершиться сразу после скачивания, ошибки или остановки раздачи.
                        break
                    }
                    if consecutiveRPCFailures >= 30 {
                        throw TorrentEngineError.rpcFailed(error.localizedDescription)
                    }
                }

                try await Task.sleep(nanoseconds: 500_000_000)
            }

            let finalOutcome: TorrentStopOutcome
            if let stopOutcome {
                finalOutcome = stopOutcome
            } else {
                finalOutcome = await Self.stop(
                    processTask: processTask,
                    rpc: rpc,
                    graceful: true,
                    processFinished: processState.isFinished
                )
            }

            let processResult: ProcessResult?
            let processError: (any Error)?
            switch finalOutcome {
            case .exited(let result):
                processResult = result
                processError = nil
            case .failed(let error):
                processResult = nil
                processError = error
            case .timedOut:
                processResult = nil
                processError = nil
            }

            if !downloadCompleted {
                if lastStatus?.isError == true {
                    throw TorrentEngineError.downloadFailed(lastStatus?.errorCode)
                }
                if let result = processResult, result.exitCode != 0 {
                    throw TorrentEngineError.processFailed(result.exitCode)
                }
                if processError != nil {
                    throw TorrentEngineError.downloadFailed(lastStatus?.errorCode)
                }
                let controlStillExists = FileManager.default.fileExists(atPath: controlURL.path)
                let cleanFastExit = processState.isFinished
                    && processResult?.exitCode == 0
                    && lastStatus?.isError != true
                    && !controlStillExists
                if !cleanFastExit {
                    throw TorrentEngineError.downloadFailed(lastStatus?.errorCode)
                }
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
            _ = await Self.stop(
                processTask: processTask,
                rpc: rpc,
                graceful: true,
                processFinished: processState.isFinished
            )
            if enteredSeeding && stopSeedingRequested.contains(job.id) {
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
                return
            }
            throw CancellationError()
        } catch let error as TorrentEngineError {
            if case .pausedByUser = error {
                throw error
            }
            _ = await Self.stop(
                processTask: processTask,
                rpc: rpc,
                graceful: false,
                processFinished: processState.isFinished
            )
            throw error
        } catch {
            _ = await Self.stop(
                processTask: processTask,
                rpc: rpc,
                graceful: false,
                processFinished: processState.isFinished
            )
            throw error
        }
    }

    // MARK: - Destination

    @discardableResult
    func prepareDestination(job: DownloadJob, info: TorrentJobInfo) throws -> DestinationPreparation {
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
        let isTorrentResume = job.metadata["torrentResume"] == "true"

        if controlExists {
            guard isTorrentResume,
                  TorrentControlFile.infoHash(at: controlURL) == info.metadata.infoHash else {
                throw TorrentEngineError.controlConflict
            }
        }

        var shouldVerifyExisting = false
        if destinationExists {
            let values = try? job.destinationURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true {
                throw TorrentEngineError.unsafePath(L10n.t("destination folder or file is a symbolic link"))
            }
            if !controlExists {
                let actualIsDirectory = values?.isDirectory == true
                if isTorrentResume, actualIsDirectory == info.output.isDirectory {
                    // Seeding-reboot (aria2 deleted .aria2 upon completion) or <1s crash
                    // before first .aria2 flush: keep existing files and force piece verification.
                    shouldVerifyExisting = true
                } else if actualIsDirectory {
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

        if !controlExists && !shouldVerifyExisting, info.selectedSize > 0 {
            let values = try? parent.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            )
            if let available = values?.volumeAvailableCapacityForImportantUsage,
               available > 0,
               available < info.selectedSize + 16 * 1024 * 1024 {
                throw TorrentEngineError.insufficientSpace
            }
        }

        return DestinationPreparation(
            controlExists: controlExists,
            shouldVerifyExisting: shouldVerifyExisting
        )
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
        if Set(info.selectedIndices).count == info.metadata.files.count {
            let controlURL = parent.appendingPathComponent("\(info.output.controlName).aria2", isDirectory: false)
            if FileManager.default.fileExists(atPath: controlURL.path) {
                throw TorrentEngineError.verificationFailed(
                    L10n.t("An incomplete aria2 session for this torrent was found in this folder.")
                )
            }
        }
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
        privacy: TorrentPrivacyModes,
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
            seederCount: status.seeders,
            torrentPrivacy: privacy
        ))
    }

    // MARK: - Process control

    @discardableResult
    private static func stop(
        processTask: Task<ProcessResult, Error>,
        rpc: any TorrentRPCClientProtocol,
        graceful: Bool,
        processFinished: Bool = false
    ) async -> TorrentStopOutcome {
        if !processFinished {
            if graceful {
                try? await rpc.saveSession()
                await rpc.shutdown(force: false)
            } else {
                await rpc.shutdown(force: true)
            }
        }

        // Даём aria2 до 5 секунд на сохранение control-файла. После этого
        // завершаем процесс штатным SIGTERM через ProcessRunner.
        let outcome = await withTaskGroup(of: TorrentStopOutcome.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    do {
                        return .exited(try await processTask.value)
                    } catch {
                        return .failed(error)
                    }
                } onCancel: {
                    processTask.cancel()
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: graceful ? 5_000_000_000 : 1_000_000_000)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        processTask.cancel()
        return outcome
    }

    // MARK: - Arguments & Seeding

    nonisolated static func seedingConfigurationLines(for settings: TorrentSettings) -> [String] {
        guard settings.seedAfterDownload else {
            return ["seed-time=0", "seed-ratio=0"]
        }
        var lines: [String] = []
        if settings.seedRatioLimit > 0 {
            lines.append("seed-ratio=\(formattedSeedRatio(settings.seedRatioLimit))")
        } else {
            lines.append("seed-ratio=0.0")
        }
        if settings.seedTimeMinutes > 0 {
            lines.append("seed-time=\(settings.seedTimeMinutes)")
        }
        return lines
    }

    nonisolated static func seedingCLIArguments(for settings: TorrentSettings) -> [String] {
        seedingConfigurationLines(for: settings).map { "--\($0)" }
    }

    nonisolated private static func formattedSeedRatio(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    nonisolated static func arguments(
        configurationPath: String,
        torrentPath: String,
        destinationDirectory: URL,
        gid: String,
        selection: [Int],
        plan: TorrentOutputPlan,
        isResume: Bool,
        settings: TorrentSettings = TorrentSettings()
    ) -> [String] {
        var arguments: [String] = [
            "--conf-path=\(configurationPath)",
            "--stop-with-process=\(getpid())",
            "--dir=\(destinationDirectory.path)",
            "--gid=\(gid)",
            "--torrent-file=\(torrentPath)",
            "--select-file=\(selection.map(String.init).joined(separator: ","))",
            "--bt-remove-unselected-file=false"
        ]
        arguments.append(contentsOf: seedingCLIArguments(for: settings))
        arguments.append("--check-integrity=\(isResume ? "true" : "false")")
        for index in selection {
            guard let relative = plan.relativePaths[index] else { continue }
            arguments.append("--index-out=\(index)=\(relative)")
        }
        return arguments
    }

    // MARK: - Network Pre-Flight & Extra Web Seeds

    nonisolated static func extractNetworkURLs(
        from torrentData: Data
    ) -> (trackers: [String], webSeeds: [String]) {
        guard let parsed = try? BencodeParser.parse(torrentData),
              let root = parsed.value.dictionaryValue else {
            return ([], [])
        }

        var trackers: [String] = []
        var seenTrackers = Set<String>()
        func addTracker(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let scheme = URL(string: trimmed)?.scheme?.lowercased(),
               scheme == "ws" || scheme == "wss" {
                return
            }
            if TorrentNetworkPolicy.isBenignRetrackerURL(trimmed) {
                return
            }
            if seenTrackers.insert(trimmed).inserted {
                trackers.append(trimmed)
            }
        }

        if let announce = root["announce"]?.stringValue {
            addTracker(announce)
        }
        if let announceList = root["announce-list"]?.listValue {
            for tier in announceList {
                for item in tier.listValue ?? [] {
                    if let value = item.stringValue {
                        addTracker(value)
                    }
                }
            }
        }

        var webSeeds: [String] = []
        var seenSeeds = Set<String>()
        func addSeed(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if seenSeeds.insert(trimmed).inserted {
                webSeeds.append(trimmed)
            }
        }

        if let urlList = root["url-list"] {
            if let single = urlList.stringValue {
                addSeed(single)
            } else if let list = urlList.listValue {
                for item in list {
                    if let value = item.stringValue {
                        addSeed(value)
                    }
                }
            }
        }
        if let httpSeeds = root["httpseeds"]?.listValue {
            for item in httpSeeds {
                if let value = item.stringValue {
                    addSeed(value)
                }
            }
        }

        return (trackers, webSeeds)
    }

    nonisolated static func validateNetworkURLsWithDNS(
        trackers: [String],
        webSeeds: [String],
        policy: TorrentNetworkPolicy,
        resolver: TorrentNetworkPolicy.HostResolver? = nil
    ) async throws {
        guard !policy.allowLocalForTesting else { return }

        struct Target: Sendable, Hashable {
            let url: URL
            let isWebSeed: Bool
        }

        var targets: [Target] = []
        var seen = Set<Target>()
        for raw in trackers {
            if let url = URL(string: raw) {
                let target = Target(url: url, isWebSeed: false)
                if seen.insert(target).inserted {
                    targets.append(target)
                }
            }
        }
        for raw in webSeeds {
            if let url = URL(string: raw) {
                let target = Target(url: url, isWebSeed: true)
                if seen.insert(target).inserted {
                    targets.append(target)
                }
            }
        }

        guard !targets.isEmpty else { return }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask {
                    let result: TorrentDNSValidationResult
                    if target.isWebSeed {
                        result = await policy.validateWebSeedWithDNS(target.url, resolver: resolver)
                    } else {
                        result = await policy.validateTrackerWithDNS(target.url, resolver: resolver)
                    }
                    if case .blockedPrivateAddress(let address) = result {
                        throw TorrentEngineError.unsafeNetworkAddress(address)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// Возвращает копию `.torrent` с добавленными web seed в корневой `"url-list"`,
    /// не изменяя байты словаря `"info"` (гарантируется сохранение `infoHash`).
    nonisolated static func injectingExtraWebSeeds(
        _ webSeeds: [String],
        into torrentData: Data
    ) -> Data? {
        let cleaned = webSeeds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        guard let parsed = try? BencodeParser.parse(torrentData),
              var root = parsed.value.dictionaryValue,
              let rawInfoBytes = parsed.infoBytes else {
            return nil
        }
        if (root["info"]?["private"]?.integerValue ?? 0) != 0 {
            return nil
        }

        var existing: [String] = []
        var seen = Set<String>()
        if let urlList = root["url-list"] {
            if let single = urlList.stringValue, !single.isEmpty {
                if seen.insert(single).inserted {
                    existing.append(single)
                }
            } else if let list = urlList.listValue {
                for item in list {
                    if let value = item.stringValue, !value.isEmpty, seen.insert(value).inserted {
                        existing.append(value)
                    }
                }
            }
        }

        var added = false
        for seed in cleaned {
            if seen.insert(seed).inserted {
                existing.append(seed)
                added = true
            }
        }
        guard added else { return nil }

        root["url-list"] = .list(existing.map(TorrentBencode.string))

        var output = Data()
        output.append(UInt8(ascii: "d"))
        let sortedKeys = root.keys.sorted { lhs, rhs in
            lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
        for key in sortedKeys {
            guard let entry = root[key] else { continue }
            let keyBytes = Data(key.utf8)
            output.append(contentsOf: String(keyBytes.count).utf8)
            output.append(UInt8(ascii: ":"))
            output.append(keyBytes)
            if key == "info" {
                output.append(rawInfoBytes)
            } else {
                output.append(TorrentBencode.encode(entry))
            }
        }
        output.append(UInt8(ascii: "e"))

        guard let reparsed = try? BencodeParser.parse(output),
              let newInfoBytes = reparsed.infoBytes,
              TorrentHash.infoHash(of: newInfoBytes) == TorrentHash.infoHash(of: rawInfoBytes) else {
            return nil
        }
        return output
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
        dhtFilePath: String? = nil,
        dht6FilePath: String? = nil,
        proxyURL: String? = nil,
        extraTrackers: [String] = []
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
            dhtFilePath: dhtFilePath,
            dht6FilePath: dht6FilePath,
            proxyURL: proxyURL,
            extraTrackers: extraTrackers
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
        dhtFilePath: String? = nil,
        dht6FilePath: String? = nil,
        proxyURL: String? = nil,
        extraTrackers: [String] = []
    ) -> [String] {
        let allowDiscovery = !isPrivate && !settings.disablePeerDiscovery
        let enableDHT6 = allowDiscovery && settings.enableDHT6

        var lines: [String] = [
            "enable-rpc=true",
            "rpc-listen-all=false",
            "rpc-listen-port=\(endpoint.port)",
            "rpc-secret=\(endpoint.secret)",
            "rpc-allow-origin-all=false",
            "listen-port=\(listenPort)",
            "dht-listen-port=\(dhtPort)",
            "enable-dht=\(allowDiscovery ? "true" : "false")",
            "enable-dht6=\(enableDHT6 ? "true" : "false")",
            "enable-peer-exchange=\(allowDiscovery ? "true" : "false")",
            "bt-enable-lpd=false",
            "follow-torrent=false"
        ]
        lines.append(contentsOf: TorrentDownloadEngine.seedingConfigurationLines(for: settings))
        lines.append(contentsOf: [
            "bt-seed-unverified=false",
            "file-allocation=none",
            "auto-save-interval=60",
            "save-session=\(sessionPath)",
            "save-session-interval=1",
            "allow-overwrite=false",
            "auto-file-renaming=false",
            "bt-max-peers=200",
            "console-log-level=warn",
            "quiet=true",
            "show-console-readout=false",
            "summary-interval=0"
        ])
        if allowDiscovery {
            lines.append("dht-entry-point=router.bittorrent.com:6881")
            if let dhtFilePath, !dhtFilePath.isEmpty {
                lines.append("dht-file-path=\(dhtFilePath)")
            }
            if enableDHT6 {
                lines.append("dht-entry-point6=router.bittorrent.com:6881")
                if let dht6FilePath, !dht6FilePath.isEmpty {
                    lines.append("dht-file-path6=\(dht6FilePath)")
                }
            }
        }
        lines.append(contentsOf: settings.privacyModes.aria2Options)
        if let proxyURL, !proxyURL.isEmpty {
            lines.append("http-proxy=\(proxyURL)")
            lines.append("https-proxy=\(proxyURL)")
            lines.append("no-proxy=")
        }
        if !isPrivate, !extraTrackers.isEmpty {
            lines.append("bt-tracker=\(extraTrackers.joined(separator: ","))")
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

private actor TorrentPortLeaseHolder {
    private var leases: [RouterPortMappingLease] = []
    private var released = false

    func storeOrRelease(_ incoming: [RouterPortMappingLease]) async {
        if released {
            for lease in incoming {
                await lease.release()
            }
            return
        }
        leases.append(contentsOf: incoming)
    }

    func releaseAll() async {
        released = true
        let pending = leases
        leases.removeAll()
        for lease in pending {
            await lease.release()
        }
    }
}
