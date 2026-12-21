import CryptoKit
import Darwin
import Foundation

/// Адаптер существующего rclone-скачивания и моста `rclone serve http` + `aria2c`
/// для многопоточной побайтовой докачки и паузы крупных одиночных файлов.
@MainActor
final class RcloneDownloadEngine: PausableDownloadEngine {
    typealias ServiceProvider = (String) async throws -> RcloneService
    typealias LeaseAwareServiceProvider = (String, UInt64?) async throws -> (RcloneService, UInt64?)

    nonisolated static let partialSuffix = ".downdone.part"
    nonisolated static let defaultResumableSingleFileThreshold: Int64 = 1024 * 1024
    nonisolated static let httpBridgeSidecarSuffix = ".downdone-rclone-http.json"

    let kind: DownloadEngineKind = .rclone

    private let leaseAwareServiceProvider: LeaseAwareServiceProvider
    private let aria2Locator: @MainActor () -> URL?
    private let resumableSingleFileThreshold: Int64
    private var pauseRequested: Set<UUID> = []
    private var pausedFolderJobIDs: Set<UUID> = []
    private var runningTasks: [UUID: Task<ProcessResult, Error>] = [:]
    private var sleepTasks: [UUID: Task<Void, Never>] = [:]
    private var activeRPCClients: [UUID: Aria2RPCClient] = [:]

    init(
        serviceProvider: @escaping ServiceProvider,
        aria2Locator: @escaping @MainActor () -> URL? = {
            Aria2Locator.currentExecutableURL()
        },
        resumableSingleFileThreshold: Int64 = defaultResumableSingleFileThreshold
    ) {
        self.aria2Locator = aria2Locator
        self.resumableSingleFileThreshold = resumableSingleFileThreshold
        self.leaseAwareServiceProvider = { accountID, _ in
            let service = try await serviceProvider(accountID)
            return (service, nil)
        }
    }

    init(
        leaseAwareServiceProvider: @escaping LeaseAwareServiceProvider,
        aria2Locator: @escaping @MainActor () -> URL? = {
            Aria2Locator.currentExecutableURL()
        },
        resumableSingleFileThreshold: Int64 = defaultResumableSingleFileThreshold
    ) {
        self.aria2Locator = aria2Locator
        self.resumableSingleFileThreshold = resumableSingleFileThreshold
        self.leaseAwareServiceProvider = leaseAwareServiceProvider
    }

    // MARK: - Eligibility & Remote Path Splitting

    nonisolated static func supportsSingleFileResume(
        for job: DownloadJob,
        aria2Available: Bool = Aria2Locator.currentExecutableURL() != nil,
        threshold: Int64 = defaultResumableSingleFileThreshold
    ) -> Bool {
        guard !job.isDirectory else { return false }
        guard !job.isUpload else { return false }
        guard !job.remoteName.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard let expected = job.expectedSize, expected > 0, expected >= threshold else { return false }
        guard aria2Available else { return false }
        return splitRemoteDirectoryAndFilename(for: job) != nil
    }

    nonisolated static func splitRemoteDirectoryAndFilename(
        for job: DownloadJob
    ) -> (parentRemoteSpec: String, fileName: String)? {
        guard !job.isDirectory else { return nil }
        guard !job.isUpload else { return nil }

        let trimmedRemote = job.remoteName.trimmingCharacters(in: .whitespaces)
        guard !trimmedRemote.isEmpty else { return nil }
        let normalizedRemote = trimmedRemote.hasSuffix(":")
            ? String(trimmedRemote.dropLast())
            : trimmedRemote
        guard !normalizedRemote.isEmpty,
              !normalizedRemote.contains(":"),
              !normalizedRemote.contains("/"),
              !normalizedRemote.contains("\\"),
              !normalizedRemote.contains("\n"),
              !normalizedRemote.contains("\r"),
              !normalizedRemote.contains("\0") else {
            return nil
        }

        let trimmedPath = job.sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmedPath.isEmpty,
              !trimmedPath.contains("\n"),
              !trimmedPath.contains("\r"),
              !trimmedPath.contains("\0") else {
            return nil
        }

        let components = trimmedPath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              let fileName = components.last,
              !fileName.isEmpty,
              !fileName.contains("/") else {
            return nil
        }

        let parentComponents = components.dropLast()
        let parentRemoteSpec = parentComponents.isEmpty
            ? "\(normalizedRemote):"
            : "\(normalizedRemote):\(parentComponents.joined(separator: "/"))"
        return (parentRemoteSpec: parentRemoteSpec, fileName: fileName)
    }

    // MARK: - Lifecycle & Pause Control

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        sleepTasks[jobID]?.cancel()
        if activeRPCClients[jobID] == nil {
            runningTasks[jobID]?.cancel()
        }
    }

    func cancelQueued(job: DownloadJob) async {
        pauseRequested.remove(job.id)
        pausedFolderJobIDs.remove(job.id)
    }

    func cleanupRemovedJob(_ job: DownloadJob) {
        pauseRequested.remove(job.id)
        pausedFolderJobIDs.remove(job.id)
    }

    func prepareForTermination() async {
        let clients = Array(activeRPCClients.values)
        await withTaskGroup(of: Void.self) { group in
            for rpc in clients {
                group.addTask {
                    await rpc.shutdown(force: false)
                }
            }
        }
    }

    // MARK: - Download Entry Point

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            activeRPCClients.removeValue(forKey: job.id)
            sleepTasks.removeValue(forKey: job.id)?.cancel()
            runningTasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
        }

        try Task.checkCancellation()
        if pauseRequested.remove(job.id) != nil {
            if job.isDirectory {
                pausedFolderJobIDs.insert(job.id)
            }
            throw DownloadEngineError.pausedByUser
        }

        if job.isUpload {
            try await uploadViaRclone(job: job, progress: progress)
            return
        }

        if let external = job.externalDestination, !job.isDirectory || job.metadata["createEmptyFolderOnly"] == "true" {
            try await downloadToExternalDrive(job: job, binding: external, progress: progress)
            return
        }

        if let aria2URL = aria2Locator(),
           Self.supportsSingleFileResume(
               for: job,
               aria2Available: true,
               threshold: resumableSingleFileThreshold
           ),
           let remoteSplit = Self.splitRemoteDirectoryAndFilename(for: job),
           let expectedSize = job.expectedSize {
            try await downloadSingleFileViaHTTPBridge(
                job: job,
                aria2URL: aria2URL,
                remoteSplit: remoteSplit,
                expectedSize: expectedSize,
                progress: progress
            )
            return
        }

        try await downloadViaRcloneCopy(job: job, progress: progress)
    }

    // For external volumes, the child only sees an already opened output handle.
    // It can never recreate a vanished mount directory or write through a reused path.
    private func downloadToExternalDrive(
        job: DownloadJob,
        binding: ExternalDownloadDestination,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        guard let uuid = binding.uuid else { throw ExternalDestinationError.unidentified }
        guard let disk = binding.connectedDisk(in: LocalStorage.mountedDisks()),
              binding.target(on: disk, isDirectory: job.isDirectory).path == job.destinationURL.path else {
            throw ExternalDestinationError.unavailable
        }
        let root = try ExternalDownloadDirectory(disk: disk, expectedUUID: uuid)
        if job.isDirectory, job.metadata["createEmptyFolderOnly"] == "true" {
            _ = try root.directory(binding.components)
            return
        }
        guard !job.isDirectory, let fileName = binding.components.last,
              ExternalDownloadDestination.validComponent(fileName),
              Self.splitRemoteDirectoryAndFilename(for: job) != nil else {
            throw ExternalDestinationError.unsupported
        }
        let directory = try root.directory(Array(binding.components.dropLast()))
        var rejectedLease: UInt64?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let (service, lease) = try await leaseAwareServiceProvider(job.accountID, rejectedLease)
            do {
                try await streamToExternalDrive(
                    job: job, service: service, directory: directory, name: fileName, progress: progress
                )
                return
            } catch let error as RcloneError {
                if attempt == 0, let lease, error.isAuthorizationFailure {
                    rejectedLease = lease
                    continue
                }
                throw error
            }
        }
    }

    private func streamToExternalDrive(
        job: DownloadJob,
        service: RcloneService,
        directory: ExternalDownloadDirectory,
        name: String,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        let stat = try await service.executeProcess(
            arguments: ["lsjson", "--stat", job.sourceSpec], timeout: 60, outputLimit: 512 * 1024
        )
        try Self.checkExternalProcess(stat, timeout: 60)
        guard let item = try? JSONDecoder().decode(RemoteFile.self, from: stat.stdout),
              !item.isDir else { throw ExternalDestinationError.incompleteFile }
        let expectedSize = item.size >= 0 ? item.size : job.expectedSize

        let file = try directory.openPartial(jobID: job.id)
        defer {
            try? file.close()
            directory.discardPartial(jobID: job.id)
        }
        let sampling = Task {
            while !Task.isCancelled {
                progress(.init(bytes: ExternalDownloadDirectory.bytesWritten(file), totalBytes: expectedSize))
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
            }
        }
        defer { sampling.cancel() }
        let result = try await service.executeProcess(
            arguments: ["cat", job.sourceSpec, "--retries", "1", "--low-level-retries", "10"],
            timeout: Self.downloadTimeout, standardOutput: file, outputLimit: 4 * 1024 * 1024
        )
        try Self.checkExternalProcess(result, timeout: Self.downloadTimeout)
        try Task.checkCancellation()
        let count = ExternalDownloadDirectory.bytesWritten(file)
        if let expectedSize, count != expectedSize {
            throw ExternalDestinationError.incompleteFile
        }
        try await Task.detached(priority: .utility) { try file.synchronize() }.value
        try Task.checkCancellation()
        try directory.publish(file, jobID: job.id, name: name, overwrite: job.allowOverwrite)
        progress(.init(bytes: count, totalBytes: count))
    }

    private static func checkExternalProcess(_ result: ProcessResult, timeout: TimeInterval) throws {
        if result.timedOut { throw RcloneError.timedOut(seconds: Int(timeout)) }
        if result.exitCode != 0 {
            throw RcloneError.commandFailed(
                message: RcloneService.sanitizedErrorMessage(result.stderrText), exitCode: result.exitCode
            )
        }
    }

    // MARK: - Loopback rclone serve http + aria2c Bridge

    private struct HTTPBridgeDestinationState {
        let aria2StateURL: URL
        let sidecarURL: URL
        let hadPreexistingState: Bool
    }

    private enum ServeReadiness: Sendable {
        case ready
        case serveExitedEarly
        case httpStatus(Int)
        case timedOut
        case paused
        case cancelled
    }

    private func downloadSingleFileViaHTTPBridge(
        job: DownloadJob,
        aria2URL: URL,
        remoteSplit: (parentRemoteSpec: String, fileName: String),
        expectedSize: Int64,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        let prep = try Self.prepareHTTPBridgeDestination(for: job, expectedSize: expectedSize)
        Self.cleanupOrphanedPartials(for: job)
        SecureFiles.hideFromFinderIfPresent(prep.aria2StateURL)
        defer { SecureFiles.hideFromFinderIfPresent(prep.aria2StateURL) }

        var hasPartialDataOnDisk = prep.hadPreexistingState
        var failedLeaseVersion: UInt64?

        func cleanupFreshSidecarIfUnused() {
            let stateExists = FileManager.default.fileExists(atPath: prep.aria2StateURL.path)
            let destExists = FileManager.default.fileExists(atPath: job.destinationURL.path)
            if !hasPartialDataOnDisk && !stateExists && !destExists {
                try? FileManager.default.removeItem(at: prep.sidecarURL)
            }
        }

        for attempt in 0..<2 {
            try Task.checkCancellation()
            if pauseRequested.remove(job.id) != nil {
                cleanupFreshSidecarIfUnused()
                throw DownloadEngineError.pausedByUser
            }

            let (service, leaseVersion) = try await leaseAwareServiceProvider(job.accountID, failedLeaseVersion)
            try Task.checkCancellation()
            if pauseRequested.remove(job.id) != nil {
                cleanupFreshSidecarIfUnused()
                throw DownloadEngineError.pausedByUser
            }

            guard let servePort = Self.allocateLoopbackPort(),
                  let rpcEndpoint = Aria2RPCEndpoint.make() else {
                throw DownloadEngineError.rcloneFailed(L10n.t("failed to allocate a local port"))
            }

            let serveUser = Self.makeRandomCredentialToken()
            let servePass = Self.makeRandomCredentialToken()
            guard let targetURL = Self.makeServeTargetURL(port: servePort, fileName: remoteSplit.fileName) else {
                cleanupFreshSidecarIfUnused()
                if !hasPartialDataOnDisk {
                    try await downloadViaRcloneCopy(
                        job: job,
                        progress: progress,
                        initialFailedLeaseVersion: failedLeaseVersion,
                        startingAttempt: failedLeaseVersion == nil ? 0 : 1
                    )
                    return
                }
                throw DownloadEngineError.rcloneFailed(L10n.t("rclone exited with an error."))
            }

            let bridgeConfig = try HTTPBridgeRuntimeConfig.create(
                fileName: remoteSplit.fileName,
                rpcEndpoint: rpcEndpoint,
                serveUser: serveUser,
                servePass: servePass
            )
            defer { bridgeConfig.remove() }

            let serveArguments = Self.serveHTTPArguments(
                parentRemoteSpec: remoteSplit.parentRemoteSpec,
                port: servePort,
                filesFromPath: bridgeConfig.filesFromURL.path
            )
            let serveEnvironment = [
                "RCLONE_USER": serveUser,
                "RCLONE_PASS": servePass
            ]

            let serveMonitor = ServeProcessMonitor()
            let serveTask = Task<ProcessResult, Error> {
                do {
                    let result = try await service.executeProcess(
                        arguments: serveArguments,
                        timeout: Self.downloadTimeout,
                        environment: serveEnvironment,
                        onOutput: { stream, data in
                            guard stream == .stderr else { return }
                            serveMonitor.appendStderr(data)
                        }
                    )
                    serveMonitor.markFinished(result: result)
                    return result
                } catch {
                    serveMonitor.markFailed(error: error)
                    throw error
                }
            }
            runningTasks[job.id] = serveTask

            let stopServeTask: @MainActor () async -> Void = { [weak self] in
                serveTask.cancel()
                _ = try? await serveTask.value
                self?.runningTasks.removeValue(forKey: job.id)
            }

            let readiness = await waitForServeHTTPReady(
                url: targetURL,
                username: serveUser,
                password: servePass,
                serveMonitor: serveMonitor,
                jobID: job.id
            )

            switch readiness {
            case .ready:
                break

            case .cancelled:
                await stopServeTask()
                throw CancellationError()

            case .paused:
                await stopServeTask()
                pauseRequested.remove(job.id)
                cleanupFreshSidecarIfUnused()
                throw DownloadEngineError.pausedByUser

            case .serveExitedEarly, .httpStatus, .timedOut:
                if case .serveExitedEarly = readiness {
                    _ = try? await serveTask.value
                    runningTasks.removeValue(forKey: job.id)
                } else {
                    await stopServeTask()
                }

                if Task.isCancelled {
                    throw CancellationError()
                }
                if pauseRequested.remove(job.id) != nil {
                    cleanupFreshSidecarIfUnused()
                    throw DownloadEngineError.pausedByUser
                }

                let rawStderr = serveMonitor.stderrText
                let diagMessage = Self.extractErrorDiagnostics(fromStderr: rawStderr)
                let isAuthFailure = RcloneError.isAuthorizationFailureMessage(diagMessage)

                if attempt == 0,
                   let leaseVersion,
                   isAuthFailure {
                    failedLeaseVersion = leaseVersion
                    continue
                }

                if isAuthFailure {
                    let fallbackMessage = Self.formatServeErrorMessage(
                        diagMessage: diagMessage,
                        serveMonitor: serveMonitor,
                        fallbackHTTPStatus: nil
                    )
                    throw DownloadEngineError.rcloneFailed(fallbackMessage)
                }

                let stateNowExists = FileManager.default.fileExists(atPath: prep.aria2StateURL.path)
                if !hasPartialDataOnDisk && !stateNowExists {
                    try? FileManager.default.removeItem(at: prep.sidecarURL)
                    bridgeConfig.remove()
                    try await downloadViaRcloneCopy(
                        job: job,
                        progress: progress,
                        initialFailedLeaseVersion: failedLeaseVersion,
                        startingAttempt: failedLeaseVersion == nil ? 0 : 1
                    )
                    return
                }

                let httpStatus: Int? = if case .httpStatus(let code) = readiness { code } else { nil }
                let message = Self.formatServeErrorMessage(
                    diagMessage: diagMessage,
                    serveMonitor: serveMonitor,
                    fallbackHTTPStatus: httpStatus
                )
                throw DownloadEngineError.rcloneFailed(message)
            }

            if pauseRequested.remove(job.id) != nil {
                await stopServeTask()
                cleanupFreshSidecarIfUnused()
                throw DownloadEngineError.pausedByUser
            }
            if Task.isCancelled {
                await stopServeTask()
                throw CancellationError()
            }

            let rpc = Aria2RPCClient(endpoint: rpcEndpoint)
            let gid = Self.makeAria2GID()
            let aria2Arguments = Self.aria2BridgeArguments(
                job: job,
                targetURL: targetURL,
                gid: gid,
                configurationPath: bridgeConfig.aria2ConfigURL.path
            )
            let aria2Monitor = Aria2ExitMonitor()
            let aria2Task = Task<ProcessResult, Error> {
                do {
                    let result = try await ProcessRunner.shared.run(
                        executableURL: aria2URL,
                        arguments: aria2Arguments,
                        timeout: Self.downloadTimeout,
                        environment: Aria2RuntimeEnvironment.values(for: aria2URL)
                    )
                    aria2Monitor.markFinished(result: result)
                    return result
                } catch {
                    aria2Monitor.markFailed(error: error)
                    throw error
                }
            }

            do {
                try await waitUntilAria2Ready(
                    rpc: rpc,
                    aria2Monitor: aria2Monitor,
                    jobID: job.id
                )
            } catch is CancellationError {
                aria2Task.cancel()
                _ = try? await aria2Task.value
                await stopServeTask()
                throw CancellationError()
            } catch DownloadEngineError.pausedByUser {
                await Self.gracefulStopAria2(processTask: aria2Task, rpc: rpc)
                await stopServeTask()
                pauseRequested.remove(job.id)
                cleanupFreshSidecarIfUnused()
                throw DownloadEngineError.pausedByUser
            } catch {
                aria2Task.cancel()
                let aria2Result = try? await aria2Task.value
                await stopServeTask()

                let diagMessage = Self.extractErrorDiagnostics(fromStderr: serveMonitor.stderrText)
                if attempt == 0,
                   !Task.isCancelled,
                   !pauseRequested.contains(job.id),
                   let leaseVersion,
                   RcloneError.isAuthorizationFailureMessage(diagMessage) {
                    failedLeaseVersion = leaseVersion
                    continue
                }

                if pauseRequested.remove(job.id) != nil && !Task.isCancelled {
                    cleanupFreshSidecarIfUnused()
                    throw DownloadEngineError.pausedByUser
                }

                if let aria2Result, aria2Result.exitCode != 0 {
                    throw DownloadEngineError.rcloneFailed(
                        L10n.f("Failed to start aria2. %@", L10n.f("exit code %lld", Int64(aria2Result.exitCode)))
                    )
                }
                throw DownloadEngineError.rcloneFailed(
                    L10n.f("Failed to start aria2. %@", error.localizedDescription)
                )
            }

            activeRPCClients[job.id] = rpc
            SecureFiles.hideFromFinderIfPresent(prep.aria2StateURL)

            var lastSnapshot: DownloadEngineProgress?
            var consecutiveRPCFailures = 0
            var shouldRetryForAuth = false

            do {
                while true {
                    try Task.checkCancellation()
                    SecureFiles.hideFromFinderIfPresent(prep.aria2StateURL)

                    if FileManager.default.fileExists(atPath: prep.aria2StateURL.path)
                        || FileManager.default.fileExists(atPath: job.destinationURL.path) {
                        hasPartialDataOnDisk = true
                    }

                    if pauseRequested.contains(job.id) {
                        await Self.gracefulStopAria2(processTask: aria2Task, rpc: rpc)
                        activeRPCClients.removeValue(forKey: job.id)
                        pauseRequested.remove(job.id)
                        await stopServeTask()
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        let stateExists = FileManager.default.fileExists(atPath: prep.aria2StateURL.path)
                        if !stateExists, (try? Self.verifyDownloadedFile(for: job)) != nil {
                            try? FileManager.default.removeItem(at: prep.sidecarURL)
                            return
                        }
                        throw DownloadEngineError.pausedByUser
                    }

                    do {
                        if let status = try await rpc.tellStatus(gid: gid) {
                            consecutiveRPCFailures = 0
                            let snapshot = Self.makeProgressSnapshot(
                                from: status,
                                expectedSize: expectedSize
                            )
                            lastSnapshot = snapshot
                            progress(snapshot)

                            if status.isError {
                                await Self.gracefulStopAria2(processTask: aria2Task, rpc: rpc)
                                activeRPCClients.removeValue(forKey: job.id)

                                if pauseRequested.contains(job.id) && !Task.isCancelled {
                                    pauseRequested.remove(job.id)
                                    await stopServeTask()
                                    throw DownloadEngineError.pausedByUser
                                }
                                if Task.isCancelled {
                                    await stopServeTask()
                                    throw CancellationError()
                                }

                                await stopServeTask()
                                let diagMessage = Self.extractErrorDiagnostics(fromStderr: serveMonitor.stderrText)
                                if attempt == 0,
                                   let leaseVersion,
                                   RcloneError.isAuthorizationFailureMessage(diagMessage) {
                                    shouldRetryForAuth = true
                                    failedLeaseVersion = leaseVersion
                                    break
                                }

                                let failureMessage = Self.aria2OrServeFailureMessage(
                                    status: status,
                                    diagMessage: diagMessage,
                                    serveMonitor: serveMonitor
                                )
                                throw DownloadEngineError.rcloneFailed(failureMessage)
                            }

                            if status.isComplete {
                                break
                            }

                            if serveMonitor.hasExited {
                                await sleepForJob(jobID: job.id, nanoseconds: 150_000_000)
                                if pauseRequested.contains(job.id) {
                                    continue
                                }
                                if Task.isCancelled {
                                    throw CancellationError()
                                }
                                if let finalCheck = try? await rpc.tellStatus(gid: gid), finalCheck.isComplete {
                                    lastSnapshot = Self.makeProgressSnapshot(
                                        from: finalCheck,
                                        expectedSize: expectedSize
                                    )
                                    progress(lastSnapshot!)
                                    break
                                }

                                await Self.gracefulStopAria2(processTask: aria2Task, rpc: rpc)
                                activeRPCClients.removeValue(forKey: job.id)
                                await stopServeTask()

                                let diagMessage = Self.extractErrorDiagnostics(fromStderr: serveMonitor.stderrText)
                                if attempt == 0,
                                   let leaseVersion,
                                   RcloneError.isAuthorizationFailureMessage(diagMessage) {
                                    shouldRetryForAuth = true
                                    failedLeaseVersion = leaseVersion
                                    break
                                }

                                let failureMessage = Self.aria2OrServeFailureMessage(
                                    status: status,
                                    diagMessage: diagMessage,
                                    serveMonitor: serveMonitor
                                )
                                throw DownloadEngineError.rcloneFailed(failureMessage)
                            }
                        }
                    } catch let rpcError as Aria2RPCError {
                        if pauseRequested.contains(job.id) {
                            continue
                        }
                        if Task.isCancelled {
                            throw CancellationError()
                        }

                        if aria2Monitor.hasExited {
                            activeRPCClients.removeValue(forKey: job.id)
                            if aria2Monitor.processResult?.exitCode == 0,
                               !FileManager.default.fileExists(atPath: prep.aria2StateURL.path),
                               (try? Self.verifyDownloadedFile(for: job)) != nil {
                                break
                            }

                            await stopServeTask()
                            let diagMessage = Self.extractErrorDiagnostics(fromStderr: serveMonitor.stderrText)
                            if attempt == 0,
                               let leaseVersion,
                               RcloneError.isAuthorizationFailureMessage(diagMessage) {
                                shouldRetryForAuth = true
                                failedLeaseVersion = leaseVersion
                                break
                            }

                            let exitCode = aria2Monitor.processResult?.exitCode
                            let message: String
                            if !diagMessage.isEmpty {
                                message = diagMessage
                            } else if let exitCode {
                                message = L10n.f("aria2 exited with an error (code %lld).", Int64(exitCode))
                            } else {
                                message = L10n.f("Local aria2 RPC failure. %@", rpcError.localizedDescription)
                            }
                            throw DownloadEngineError.rcloneFailed(message)
                        }

                        consecutiveRPCFailures += 1
                        if consecutiveRPCFailures >= 10 {
                            await Self.gracefulStopAria2(processTask: aria2Task, rpc: rpc)
                            activeRPCClients.removeValue(forKey: job.id)
                            await stopServeTask()

                            let diagMessage = Self.extractErrorDiagnostics(fromStderr: serveMonitor.stderrText)
                            if attempt == 0,
                               let leaseVersion,
                               RcloneError.isAuthorizationFailureMessage(diagMessage) {
                                shouldRetryForAuth = true
                                failedLeaseVersion = leaseVersion
                                break
                            }

                            throw DownloadEngineError.rcloneFailed(
                                L10n.f("Local aria2 RPC failure. %@", rpcError.localizedDescription)
                            )
                        }
                    }

                    if pauseRequested.contains(job.id) {
                        continue
                    }

                    await sleepForJob(jobID: job.id, nanoseconds: 250_000_000)
                }
            } catch DownloadEngineError.pausedByUser {
                throw DownloadEngineError.pausedByUser
            } catch is CancellationError {
                aria2Task.cancel()
                _ = try? await aria2Task.value
                activeRPCClients.removeValue(forKey: job.id)
                await stopServeTask()
                throw CancellationError()
            } catch {
                await rpc.shutdown(force: true)
                aria2Task.cancel()
                _ = try? await aria2Task.value
                activeRPCClients.removeValue(forKey: job.id)
                await stopServeTask()
                throw error
            }

            if shouldRetryForAuth {
                continue
            }

            await Self.gracefulStopAria2(processTask: aria2Task, rpc: rpc)
            activeRPCClients.removeValue(forKey: job.id)
            await stopServeTask()

            if let lastSnapshot {
                progress(lastSnapshot)
            }

            guard !FileManager.default.fileExists(atPath: prep.aria2StateURL.path) else {
                throw DownloadEngineError.rcloneFailed(L10n.t("aria2 failed to download the file."))
            }
            try Self.verifyDownloadedFile(for: job)
            try? FileManager.default.removeItem(at: prep.sidecarURL)
            return
        }
    }

    // MARK: - Legacy rclone copy / copyto Path

    private func downloadViaRcloneCopy(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void,
        initialFailedLeaseVersion: UInt64? = nil,
        startingAttempt: Int = 0
    ) async throws {
        var destinationIsDirectory: ObjCBool = false
        let destinationExists = FileManager.default.fileExists(
            atPath: job.destinationURL.path,
            isDirectory: &destinationIsDirectory
        )
        let wasPausedDirectory = job.isDirectory && pausedFolderJobIDs.remove(job.id) != nil
        let canResumeDirectory = job.isDirectory
            && destinationExists
            && destinationIsDirectory.boolValue
            && (wasPausedDirectory || job.bytesDownloaded > 0)
        if destinationExists && !job.allowOverwrite && !canResumeDirectory {
            throw DownloadEngineError.rcloneFailed(
                L10n.t("File or folder already exists. Download was not started to avoid overwriting data.")
            )
        }

        var isDirectory: ObjCBool = false
        let parentExists = FileManager.default.fileExists(
            atPath: job.destinationDirectory.path,
            isDirectory: &isDirectory
        )
        guard parentExists, isDirectory.boolValue else {
            throw DownloadEngineError.rcloneFailed(
                L10n.t("Destination folder does not exist or is unavailable.")
            )
        }

        var succeeded = false
        defer {
            if !succeeded {
                Self.cleanupOrphanedPartials(for: job)
            }
        }

        var failedLeaseVersion = initialFailedLeaseVersion
        let startAttempt = min(1, max(0, startingAttempt))

        for attempt in startAttempt..<2 {
            try Task.checkCancellation()
            if pauseRequested.remove(job.id) != nil {
                if job.isDirectory {
                    pausedFolderJobIDs.insert(job.id)
                }
                throw DownloadEngineError.pausedByUser
            }

            Self.cleanupOrphanedPartials(for: job)

            let (service, leaseVersion) = try await leaseAwareServiceProvider(job.accountID, failedLeaseVersion)
            try Task.checkCancellation()
            if pauseRequested.remove(job.id) != nil {
                if job.isDirectory {
                    pausedFolderJobIDs.insert(job.id)
                }
                throw DownloadEngineError.pausedByUser
            }

            let parser = RcloneStatsParser()
            let latestSnapshot = LatestSnapshotBox()
            let progressCallback: @Sendable (RcloneProgressSnapshot) -> Void = { snapshot in
                latestSnapshot.set(snapshot)
                Task { @MainActor in
                    progress(DownloadEngineProgress(
                        bytes: snapshot.bytes,
                        totalBytes: snapshot.totalBytes,
                        speed: snapshot.speed,
                        eta: snapshot.eta
                    ))
                }
            }
            let progressHandler: ProcessOutputHandler = { stream, data in
                guard stream == .stderr else { return }
                parser.append(data, onStats: progressCallback)
            }

            let rcEndpoint = RcloneRCEndpoint.make()
            let rcClient: RcloneRCClient? = rcEndpoint.flatMap { RcloneRCClient(endpoint: $0) }
            let poller: Task<Void, Never>? = rcClient.map { client in
                Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard !Task.isCancelled else { break }
                        guard let snapshot = await client.fetchStats() else { continue }
                        progress(DownloadEngineProgress(
                            bytes: snapshot.bytes,
                            totalBytes: snapshot.totalBytes,
                            speed: snapshot.speed,
                            eta: snapshot.eta
                        ))
                    }
                }
            }

            let arguments = Self.downloadArguments(for: job, rcEndpoint: rcEndpoint)
            let environment = Self.rcEnvironment(for: rcEndpoint)
            let processTask = Task {
                try await service.executeProcess(
                    arguments: arguments,
                    timeout: Self.downloadTimeout,
                    environment: environment,
                    onOutput: progressHandler
                )
            }
            runningTasks[job.id] = processTask

            let result: ProcessResult
            do {
                result = try await withTaskCancellationHandler {
                    try await processTask.value
                } onCancel: {
                    processTask.cancel()
                }
            } catch is CancellationError {
                poller?.cancel()
                runningTasks.removeValue(forKey: job.id)
                if pauseRequested.remove(job.id) != nil && !Task.isCancelled {
                    if job.isDirectory {
                        pausedFolderJobIDs.insert(job.id)
                    }
                    throw DownloadEngineError.pausedByUser
                }
                throw CancellationError()
            } catch {
                poller?.cancel()
                runningTasks.removeValue(forKey: job.id)
                throw error
            }
            poller?.cancel()
            runningTasks.removeValue(forKey: job.id)

            parser.flush(onStats: progressCallback)
            if let snapshot = latestSnapshot.get() {
                progress(DownloadEngineProgress(
                    bytes: snapshot.bytes,
                    totalBytes: snapshot.totalBytes,
                    speed: snapshot.speed,
                    eta: snapshot.eta
                ))
            }

            if result.timedOut {
                throw DownloadEngineError.rcloneTimedOut
            }
            if result.exitCode == 0 {
                try Self.verifyDownloadedFile(for: job)
                succeeded = true
                return
            }

            let raw = result.stderrText
            let message = DownloadErrorParser.message(fromJSONLogs: raw)
                ?? RcloneService.sanitizedErrorMessage(raw)

            if attempt == 0,
               !Task.isCancelled,
               let leaseVersion,
               RcloneError.isAuthorizationFailureMessage(raw)
                || RcloneError.isAuthorizationFailureMessage(message) {
                failedLeaseVersion = leaseVersion
                continue
            }

            throw DownloadEngineError.rcloneFailed(
                message.isEmpty
                    ? L10n.f("rclone exited with an error (code %lld).", Int(result.exitCode))
                    : message
            )
        }
    }

    // MARK: - Upload Path

    /// Copies a local file or folder into the remote destination using
    /// `rclone copyto`/`copy`. `--ignore-existing` is used unless the user
    /// explicitly confirmed replacement, so existing cloud files are never
    /// silently overwritten. The source is only read; it is never moved or
    /// deleted.
    private func uploadViaRclone(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        try UploadPathPolicy.validateLocalSource(job.localUploadSourceURL, isDirectory: job.isDirectory)
        let destinationSpec = try UploadPathPolicy.uploadDestinationSpec(
            remoteName: job.remoteName,
            path: job.destinationRemotePath
        )

        var failedLeaseVersion: UInt64?
        for attempt in 0..<2 {
            try Task.checkCancellation()

            let (service, leaseVersion) = try await leaseAwareServiceProvider(job.accountID, failedLeaseVersion)
            try Task.checkCancellation()

            let parser = RcloneStatsParser()
            let latestSnapshot = LatestSnapshotBox()
            let progressCallback: @Sendable (RcloneProgressSnapshot) -> Void = { snapshot in
                latestSnapshot.set(snapshot)
                Task { @MainActor in
                    progress(DownloadEngineProgress(
                        bytes: snapshot.bytes,
                        totalBytes: snapshot.totalBytes,
                        speed: snapshot.speed,
                        eta: snapshot.eta
                    ))
                }
            }
            let progressHandler: ProcessOutputHandler = { stream, data in
                guard stream == .stderr else { return }
                parser.append(data, onStats: progressCallback)
            }

            let rcEndpoint = RcloneRCEndpoint.make()
            let rcClient: RcloneRCClient? = rcEndpoint.flatMap { RcloneRCClient(endpoint: $0) }
            let poller: Task<Void, Never>? = rcClient.map { client in
                Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard !Task.isCancelled else { break }
                        guard let snapshot = await client.fetchStats() else { continue }
                        progress(DownloadEngineProgress(
                            bytes: snapshot.bytes,
                            totalBytes: snapshot.totalBytes,
                            speed: snapshot.speed,
                            eta: snapshot.eta
                        ))
                    }
                }
            }

            let arguments = Self.uploadArguments(for: job, destinationSpec: destinationSpec, rcEndpoint: rcEndpoint)
            guard !arguments.isEmpty else {
                poller?.cancel()
                throw DownloadEngineError.rcloneFailed(UploadPathError.invalidRemotePath.localizedDescription)
            }
            let environment = Self.rcEnvironment(for: rcEndpoint)
            let processTask = Task {
                try await service.executeProcess(
                    arguments: arguments,
                    timeout: Self.downloadTimeout,
                    environment: environment,
                    onOutput: progressHandler
                )
            }
            runningTasks[job.id] = processTask

            let result: ProcessResult
            do {
                result = try await withTaskCancellationHandler {
                    try await processTask.value
                } onCancel: {
                    processTask.cancel()
                }
            } catch is CancellationError {
                poller?.cancel()
                runningTasks.removeValue(forKey: job.id)
                throw CancellationError()
            } catch {
                poller?.cancel()
                runningTasks.removeValue(forKey: job.id)
                throw error
            }
            poller?.cancel()
            runningTasks.removeValue(forKey: job.id)

            parser.flush(onStats: progressCallback)
            if let snapshot = latestSnapshot.get() {
                progress(DownloadEngineProgress(
                    bytes: snapshot.bytes,
                    totalBytes: snapshot.totalBytes,
                    speed: snapshot.speed,
                    eta: snapshot.eta
                ))
            }

            if result.timedOut {
                throw DownloadEngineError.rcloneTimedOut
            }
            if result.exitCode == 0 {
                return
            }

            let raw = result.stderrText
            let message = DownloadErrorParser.message(fromJSONLogs: raw)
                ?? RcloneService.sanitizedErrorMessage(raw)

            if attempt == 0,
               !Task.isCancelled,
               let leaseVersion,
               RcloneError.isAuthorizationFailureMessage(raw)
                || RcloneError.isAuthorizationFailureMessage(message) {
                failedLeaseVersion = leaseVersion
                continue
            }

            if Self.isUploadPermissionMessage(raw) || Self.isUploadPermissionMessage(message) {
                throw DownloadEngineError.uploadPermissionDenied
            }

            throw DownloadEngineError.rcloneFailed(
                message.isEmpty
                    ? L10n.f("rclone exited with an error (code %lld).", Int(result.exitCode))
                    : message
            )
        }
    }

    // MARK: - HTTP Bridge Helpers

    private static func prepareHTTPBridgeDestination(
        for job: DownloadJob,
        expectedSize: Int64
    ) throws -> HTTPBridgeDestinationState {
        var isDirectory: ObjCBool = false
        let parentExists = FileManager.default.fileExists(
            atPath: job.destinationDirectory.path,
            isDirectory: &isDirectory
        )
        guard parentExists, isDirectory.boolValue else {
            throw DownloadEngineError.rcloneFailed(
                L10n.t("Destination folder does not exist or is unavailable.")
            )
        }

        var destinationIsDirectory: ObjCBool = false
        var destinationExists = FileManager.default.fileExists(
            atPath: job.destinationURL.path,
            isDirectory: &destinationIsDirectory
        )
        let aria2StateURL = Self.aria2StateURL(for: job.destinationURL)
        var stateExists = FileManager.default.fileExists(atPath: aria2StateURL.path)
        let sidecarURL = Self.sidecarURL(for: job.destinationURL)
        let identity = Self.partialIdentity(for: job, expectedSize: expectedSize)

        if stateExists && !destinationExists {
            do {
                try FileManager.default.removeItem(at: aria2StateURL)
            } catch {
                throw DownloadEngineError.rcloneFailed(
                    L10n.t("Destination folder does not exist or is unavailable.")
                )
            }
            try? FileManager.default.removeItem(at: sidecarURL)
            stateExists = false
        }

        let hadPreexistingState: Bool
        if stateExists {
            let matchingSidecar: Bool = {
                guard !destinationIsDirectory.boolValue,
                      let sidecarData = try? Data(contentsOf: sidecarURL),
                      let sidecar = try? JSONDecoder().decode(PartialIdentity.self, from: sidecarData) else {
                    return false
                }
                return sidecar.identity == identity
            }()

            if !matchingSidecar {
                guard job.allowOverwrite, !destinationIsDirectory.boolValue else {
                    throw DownloadEngineError.rcloneFailed(
                        L10n.t("Found partial data from a different source. Choose another filename to avoid mixing downloads.")
                    )
                }
                do {
                    try FileManager.default.removeItem(at: job.destinationURL)
                    try FileManager.default.removeItem(at: aria2StateURL)
                    try? FileManager.default.removeItem(at: sidecarURL)
                } catch {
                    throw DownloadEngineError.rcloneFailed(
                        L10n.t("Destination folder does not exist or is unavailable.")
                    )
                }
                destinationExists = false
                stateExists = false
                hadPreexistingState = false
            } else {
                hadPreexistingState = true
            }
        } else {
            hadPreexistingState = false
            if destinationExists {
                let isOwnEmptyPartial: Bool = {
                    guard !destinationIsDirectory.boolValue,
                          let sidecarData = try? Data(contentsOf: sidecarURL),
                          let sidecar = try? JSONDecoder().decode(PartialIdentity.self, from: sidecarData),
                          sidecar.identity == identity else {
                        return false
                    }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: job.destinationURL.path)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
                    return size == 0
                }()
                guard (job.allowOverwrite && !destinationIsDirectory.boolValue) || isOwnEmptyPartial else {
                    throw DownloadEngineError.rcloneFailed(
                        L10n.t("File or folder already exists. Download was not started to avoid overwriting data.")
                    )
                }
                do {
                    try FileManager.default.removeItem(at: job.destinationURL)
                    if !isOwnEmptyPartial {
                        try? FileManager.default.removeItem(at: sidecarURL)
                    }
                } catch {
                    throw DownloadEngineError.rcloneFailed(
                        L10n.t("Destination folder does not exist or is unavailable.")
                    )
                }
            }
        }

        if !stateExists || !FileManager.default.fileExists(atPath: sidecarURL.path) {
            let data = try JSONEncoder().encode(PartialIdentity(identity: identity))
            do {
                try data.write(to: sidecarURL, options: [.atomic])
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: sidecarURL.path
                )
            } catch {
                throw DownloadEngineError.rcloneFailed(
                    L10n.t("Destination folder does not exist or is unavailable.")
                )
            }
        }

        return HTTPBridgeDestinationState(
            aria2StateURL: aria2StateURL,
            sidecarURL: sidecarURL,
            hadPreexistingState: hadPreexistingState
        )
    }

    private func waitForServeHTTPReady(
        url: URL,
        username: String,
        password: String,
        serveMonitor: ServeProcessMonitor,
        jobID: UUID,
        timeout: TimeInterval = 15
    ) async -> ServeReadiness {
        guard url.host == "127.0.0.1",
              let credentialData = "\(username):\(password)".data(using: .utf8) else {
            return .serveExitedEarly
        }
        let authorization = "Basic \(credentialData.base64EncodedString())"

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]

        let session = URLSession(
            configuration: configuration,
            delegate: BridgeNoRedirectDelegate(),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return .cancelled }
            if pauseRequested.contains(jobID) { return .paused }
            if serveMonitor.hasExited { return .serveExitedEarly }

            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            request.setValue(authorization, forHTTPHeaderField: "Authorization")

            do {
                let (_, response) = try await session.data(for: request)
                if Task.isCancelled { return .cancelled }
                if pauseRequested.contains(jobID) { return .paused }
                if let httpResponse = response as? HTTPURLResponse {
                    if (200..<300).contains(httpResponse.statusCode) {
                        return .ready
                    }
                    return .httpStatus(httpResponse.statusCode)
                }
            } catch is CancellationError {
                return pauseRequested.contains(jobID) && !Task.isCancelled ? .paused : .cancelled
            } catch {
                if Task.isCancelled { return .cancelled }
                if pauseRequested.contains(jobID) { return .paused }
                if serveMonitor.hasExited { return .serveExitedEarly }
            }

            await sleepForJob(jobID: jobID, nanoseconds: 150_000_000)
        }

        if Task.isCancelled { return .cancelled }
        if pauseRequested.contains(jobID) { return .paused }
        if serveMonitor.hasExited { return .serveExitedEarly }
        return .timedOut
    }

    private func waitUntilAria2Ready(
        rpc: Aria2RPCClient,
        aria2Monitor: Aria2ExitMonitor,
        jobID: UUID,
        timeout: TimeInterval = 10
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?

        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            if pauseRequested.contains(jobID) { throw DownloadEngineError.pausedByUser }
            if aria2Monitor.hasExited {
                throw lastError ?? Aria2RPCError.unavailable(L10n.t("local RPC did not respond"))
            }

            do {
                _ = try await rpc.version()
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if Task.isCancelled { throw CancellationError() }
                if pauseRequested.contains(jobID) { throw DownloadEngineError.pausedByUser }
                if aria2Monitor.hasExited {
                    throw error
                }
                await sleepForJob(jobID: jobID, nanoseconds: 150_000_000)
            }
        }

        throw lastError ?? Aria2RPCError.unavailable(L10n.t("timed out"))
    }

    private func sleepForJob(jobID: UUID, nanoseconds: UInt64) async {
        let sleepTask = Task<Void, Never> {
            _ = try? await Task.sleep(nanoseconds: nanoseconds)
        }
        sleepTasks[jobID] = sleepTask
        await withTaskCancellationHandler {
            await sleepTask.value
        } onCancel: {
            sleepTask.cancel()
        }
        sleepTasks.removeValue(forKey: jobID)
    }

    private static func gracefulStopAria2(
        processTask: Task<ProcessResult, Error>,
        rpc: Aria2RPCClient
    ) async {
        await rpc.shutdown(force: false)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    _ = try? await processTask.value
                } onCancel: {
                    processTask.cancel()
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
        processTask.cancel()
        _ = try? await processTask.value
    }

    private static func makeProgressSnapshot(
        from status: Aria2DownloadStatus,
        expectedSize: Int64
    ) -> DownloadEngineProgress {
        let total = status.totalLength ?? (expectedSize > 0 ? expectedSize : nil)
        let speed = status.downloadSpeed
        let eta: TimeInterval?
        if let total, let speed, speed > 0, total > status.completedLength {
            eta = Double(total - status.completedLength) / speed
        } else if status.isComplete {
            eta = 0
        } else {
            eta = nil
        }

        return DownloadEngineProgress(
            bytes: status.completedLength,
            totalBytes: total,
            speed: speed,
            eta: eta
        )
    }

    private static func aria2OrServeFailureMessage(
        status: Aria2DownloadStatus,
        diagMessage: String,
        serveMonitor: ServeProcessMonitor
    ) -> String {
        if !diagMessage.isEmpty {
            return diagMessage
        }
        if let exitCode = serveMonitor.processResult?.exitCode, exitCode != 0 {
            return L10n.f("rclone exited with an error (code %lld).", Int(exitCode))
        }
        if let code = status.errorCode {
            return L10n.f("aria2 failed to download the file (code %lld).", Int64(code))
        }
        return L10n.t("aria2 failed to download the file.")
    }

    private static func formatServeErrorMessage(
        diagMessage: String,
        serveMonitor: ServeProcessMonitor,
        fallbackHTTPStatus: Int?
    ) -> String {
        if !diagMessage.isEmpty {
            return diagMessage
        }
        if let result = serveMonitor.processResult {
            if result.timedOut {
                return L10n.t("rclone did not complete the download in time.")
            }
            if result.exitCode != 0 {
                return L10n.f("rclone exited with an error (code %lld).", Int(result.exitCode))
            }
        }
        if let fallbackHTTPStatus {
            return L10n.f("rclone exited with an error (code %lld).", fallbackHTTPStatus)
        }
        return L10n.t("rclone exited with an error.")
    }

    /// Извлекает диагностические сообщения из JSON-логов rclone (только warning/notice/error/...)
    /// и не-JSON строк stderr. Игнорирует `info`/`debug` записи, чтобы фраза
    /// `"Using --user ... as authenticated user"` из `rclone serve http` не срабатывала
    /// ложно как OAuth-ошибка авторизации.
    private static func extractErrorDiagnostics(fromStderr raw: String) -> String {
        var messages: [String] = []
        for rawLine in raw.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if let data = line.data(using: .utf8),
               let log = try? JSONDecoder().decode(ServeLogEnvelope.self, from: data) {
                guard log.stats == nil,
                      let msg = log.msg,
                      !msg.isEmpty else {
                    continue
                }
                let level = (log.level ?? "").lowercased()
                if ["error", "critical", "fatal", "notice", "warning"].contains(level) {
                    messages.append(msg)
                }
            } else {
                messages.append(line)
            }
        }
        guard !messages.isEmpty else { return "" }
        return RcloneService.sanitizedErrorMessage(messages.suffix(5).joined(separator: "\n"))
    }

    private static func aria2StateURL(for destination: URL) -> URL {
        URL(fileURLWithPath: destination.path + ".aria2")
    }

    private static func sidecarURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent)\(httpBridgeSidecarSuffix)")
    }

    private static func partialIdentity(for job: DownloadJob, expectedSize: Int64) -> String {
        let digest = SHA256.hash(data: Data("\(job.accountID)|\(job.sourceSpec)|\(expectedSize)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func makeServeTargetURL(port: UInt16, fileName: String) -> URL? {
        guard let encoded = fileName.addingPercentEncoding(withAllowedCharacters: urlPathSegmentAllowed) else {
            return nil
        }
        return URL(string: "http://127.0.0.1:\(port)/\(encoded)")
    }

    private static func makeRandomCredentialToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func makeAria2GID() -> String {
        String(
            UUID().uuidString
                .replacingOccurrences(of: "-", with: "")
                .prefix(16)
                .lowercased()
        )
    }

    private static func allocateLoopbackPort() -> UInt16? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0

        var loopback = in_addr()
        guard inet_pton(AF_INET, "127.0.0.1", &loopback) == 1 else { return nil }
        address.sin_addr = loopback

        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(descriptor, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else { return nil }

        return UInt16(bigEndian: address.sin_port)
    }

    // MARK: - Integrity & Partial Cleanup

    private static func verifyDownloadedFile(for job: DownloadJob) throws {
        guard !job.isDirectory else { return }
        let path = job.destinationURL.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw DownloadEngineError.rcloneFailed(L10n.t("rclone exited with an error."))
        }
        if let expected = job.expectedSize, expected > 0 {
            let actual = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            guard actual == expected else {
                throw DownloadEngineError.rcloneFailed(
                    L10n.f("Downloaded file size mismatch: expected %lld, got %lld.", expected, actual)
                )
            }
        }
    }

    private static func cleanupOrphanedPartials(for job: DownloadJob) {
        guard !job.isDirectory else { return }
        guard !job.isUpload else { return }
        let prefix = "\(job.destinationURL.lastPathComponent)."
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: job.destinationDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(prefix), name.hasSuffix(partialSuffix) {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    // MARK: - Command Building

    static func serveHTTPArguments(
        parentRemoteSpec: String,
        port: UInt16,
        filesFromPath: String
    ) -> [String] {
        [
            "serve",
            "http",
            parentRemoteSpec,
            "--addr", "127.0.0.1:\(port)",
            "--read-only",
            "--no-modtime",
            "--files-from-raw", filesFromPath,
            "--retries", "10",
            "--low-level-retries", "20",
            "--retries-sleep", "5s",
            "--use-json-log",
            "-v"
        ]
    }

    private static func aria2BridgeArguments(
        job: DownloadJob,
        targetURL: URL,
        gid: String,
        configurationPath: String
    ) -> [String] {
        [
            "--conf-path=\(configurationPath)",
            "--stop-with-process=\(getpid())",
            "--dir=\(job.destinationDirectory.path)",
            "--out=\(job.destinationURL.lastPathComponent)",
            "--gid=\(gid)",
            "--continue=true",
            "--split=8",
            "--max-connection-per-server=8",
            "--min-split-size=1M",
            "--max-tries=5",
            "--retry-wait=3",
            "--connect-timeout=20",
            "--timeout=60",
            "--auto-file-renaming=false",
            "--allow-overwrite=true",
            "--auto-save-interval=60",
            "--file-allocation=none",
            "--http-accept-gzip=false",
            targetURL.absoluteString
        ]
    }

    /// Аргументы передаются массивом без shell. Имена файлов не могут добавить опции:
    /// источник всегда начинается с `remote:` (или с абсолютного пути в тестах),
    /// а локальный путь назначения — с `/`.
    static func downloadArguments(
        for job: DownloadJob,
        rcEndpoint: RcloneRCEndpoint? = nil
    ) -> [String] {
        var arguments: [String]

        if job.isDirectory {
            arguments = [
                "copy",
                job.sourceSpec,
                job.destinationURL.path,
                "--create-empty-src-dirs"
            ]
        } else {
            arguments = [
                "copyto",
                job.sourceSpec,
                job.destinationURL.path
            ]
        }

        arguments.append(contentsOf: [
            "--partial-suffix", partialSuffix,
            "--multi-thread-streams", "8",
            "--multi-thread-cutoff", "100M",
            "--retries", "10",
            "--retries-sleep", "5s",
            "--low-level-retries", "20",
            "--stats", "1s",
            "--stats-one-line=false",
            "--use-json-log",
            "-v"
        ])

        if let rcEndpoint {
            arguments.append(contentsOf: [
                "--rc",
                "--rc-addr", "127.0.0.1:\(rcEndpoint.port)"
            ])
        }

        return arguments
    }

    /// Upload arguments. Source is always the local path stored in
    /// `destinationURL`; destination is the remote spec. No `sync`, `move`,
    /// or `delete` is ever used, and `--ignore-existing` protects conflicts
    /// unless replacement was explicitly confirmed.
    static func uploadArguments(
        for job: DownloadJob,
        destinationSpec: String? = nil,
        rcEndpoint: RcloneRCEndpoint? = nil
    ) -> [String] {
        guard job.isUpload else { return [] }
        let source = job.localUploadSourceURL.path
        let destination: String
        if let destinationSpec {
            destination = destinationSpec
        } else if let validated = try? UploadPathPolicy.uploadDestinationSpec(
            remoteName: job.remoteName,
            path: job.destinationRemotePath
        ) {
            destination = validated
        } else {
            return []
        }
        guard !source.isEmpty, !destination.isEmpty else { return [] }

        var arguments: [String]
        if job.isDirectory {
            arguments = [
                "copy",
                source,
                destination,
                "--create-empty-src-dirs",
                "--transfers", "4",
                "--checkers", "8"
            ]
        } else {
            arguments = [
                "copyto",
                source,
                destination
            ]
        }

        if !job.allowOverwrite {
            arguments.append("--ignore-existing")
        }

        arguments.append(contentsOf: [
            "--retries", "10",
            "--retries-sleep", "5s",
            "--low-level-retries", "20",
            "--stats", "1s",
            "--stats-one-line=false",
            "--use-json-log",
            "-v"
        ])

        if let rcEndpoint {
            arguments.append(contentsOf: [
                "--rc",
                "--rc-addr", "127.0.0.1:\(rcEndpoint.port)"
            ])
        }

        return arguments
    }

    nonisolated static func isUploadPermissionMessage(_ raw: String) -> Bool {
        let text = raw.lowercased()
        // Quota and disk-full errors are not authorization failures and must
        // not tell the user to reconnect. Check them first because providers
        // often phrase them with the word "insufficient".
        let nonPermissionMarkers = [
            "insufficient storage",
            "insufficient space",
            "insufficient disk",
            "insufficient quota",
            "quota exceeded",
            "storage quota",
            "no space left",
            "disk full",
            "not enough space",
            "out of space"
        ]
        if nonPermissionMarkers.contains(where: { text.contains($0) }) {
            return false
        }
        let markers = [
            "insufficient_permissions",
            "insufficient permissions",
            "insufficient authentication scopes",
            "insufficient_scope",
            "access_denied",
            "access denied",
            "permission denied",
            "does not have permission",
            "write access",
            "forbidden"
        ]
        if markers.contains(where: { text.contains($0) }) {
            return true
        }
        return text.range(of: #"\b403\b"#, options: .regularExpression) != nil
    }

    /// Учётные данные локального RC API передаются только через окружение процесса,
    /// чтобы они не были видны в списке аргументов (`ps`).
    static func rcEnvironment(for endpoint: RcloneRCEndpoint?) -> [String: String]? {
        guard let endpoint else { return nil }
        return [
            "RCLONE_RC_USER": endpoint.username,
            "RCLONE_RC_PASS": endpoint.password
        ]
    }

    private static let downloadTimeout: TimeInterval = 24 * 60 * 60
    private static let urlPathSegmentAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
}

// MARK: - Bridge Support Types

private struct PartialIdentity: Codable, Sendable {
    let identity: String
}

private struct ServeLogEnvelope: Decodable {
    let level: String?
    let msg: String?
    let stats: ServeStatsPresence?
}

private struct ServeStatsPresence: Decodable {}

private struct HTTPBridgeRuntimeConfig {
    let directoryURL: URL
    let filesFromURL: URL
    let aria2ConfigURL: URL

    static func create(
        fileName: String,
        rpcEndpoint: Aria2RPCEndpoint,
        serveUser: String,
        servePass: String
    ) throws -> HTTPBridgeRuntimeConfig {
        let directory = try RcloneRuntimeSession.configDirectory()
        let filesFromURL = directory.appendingPathComponent("files-from.txt", isDirectory: false)
        let aria2ConfigURL = directory.appendingPathComponent("aria2.conf", isDirectory: false)

        do {
            try SecureFiles.createPrivateFile(
                at: filesFromURL,
                contents: Data("\(fileName)\n".utf8)
            )
            let aria2Contents = """
            enable-rpc=true
            rpc-listen-all=false
            rpc-listen-port=\(rpcEndpoint.port)
            rpc-secret=\(rpcEndpoint.secret)
            rpc-allow-origin-all=false
            http-user=\(serveUser)
            http-passwd=\(servePass)
            no-proxy=127.0.0.1,localhost
            console-log-level=warn
            quiet=true
            show-console-readout=false
            summary-interval=0

            """
            try SecureFiles.createPrivateFile(
                at: aria2ConfigURL,
                contents: Data(aria2Contents.utf8)
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw DownloadEngineError.rcloneFailed(L10n.t("failed to create private config"))
        }

        return HTTPBridgeRuntimeConfig(
            directoryURL: directory,
            filesFromURL: filesFromURL,
            aria2ConfigURL: aria2ConfigURL
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

private final class ServeProcessMonitor: @unchecked Sendable {
    private static let maxStderrBytes = 64 * 1024

    private let lock = NSLock()
    private var stderrBuffer = Data()
    private var exited = false
    private var result: ProcessResult?
    private var error: Error?

    func appendStderr(_ data: Data) {
        lock.lock()
        stderrBuffer.append(data)
        if stderrBuffer.count > Self.maxStderrBytes {
            let overflow = stderrBuffer.count - Self.maxStderrBytes
            stderrBuffer.removeFirst(overflow)
        }
        lock.unlock()
    }

    func markFinished(result: ProcessResult) {
        lock.lock()
        self.exited = true
        self.result = result
        if !result.stderr.isEmpty {
            if result.stderr.count > Self.maxStderrBytes {
                self.stderrBuffer = Data(result.stderr.suffix(Self.maxStderrBytes))
            } else {
                self.stderrBuffer = result.stderr
            }
        }
        lock.unlock()
    }

    func markFailed(error: Error) {
        lock.lock()
        self.exited = true
        self.error = error
        lock.unlock()
    }

    var hasExited: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exited
    }

    var processResult: ProcessResult? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    var stderrText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: stderrBuffer, as: UTF8.self)
    }
}

private final class Aria2ExitMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false
    private var result: ProcessResult?
    private var error: Error?

    func markFinished(result: ProcessResult) {
        lock.lock()
        self.exited = true
        self.result = result
        lock.unlock()
    }

    func markFailed(error: Error) {
        lock.lock()
        self.exited = true
        self.error = error
        lock.unlock()
    }

    var hasExited: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exited
    }

    var processResult: ProcessResult? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

private final class BridgeNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
