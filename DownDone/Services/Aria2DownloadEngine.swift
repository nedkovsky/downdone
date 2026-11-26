import CryptoKit
import Foundation

enum Aria2EngineError: LocalizedError, Equatable {
    case notInstalled
    case invalidSourceURL
    case webPage
    case unsupportedResource
    case resumeUnavailable
    case partialFromDifferentURL
    case destinationExists
    case destinationUnavailable
    case sizeMismatch(expected: Int64, actual: Int64)
    case startupFailed(String)
    case processFailed(Int32)
    case downloadFailed(Int?)
    case rpcFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            L10n.t("aria2 not found. Specify the path to aria2c in Settings.")
        case .invalidSourceURL:
            L10n.t("Invalid HTTP task URL.")
        case .webPage:
            L10n.t("This is a web page. Open it in the built-in browser to download the file.")
        case .unsupportedResource:
            L10n.t("The link does not point to a file supported by aria2.")
        case .resumeUnavailable:
            L10n.t("The server does not support resuming. Partial file kept; choose another name or remove it manually.")
        case .partialFromDifferentURL:
            L10n.t("Found partial data from a different source. Choose another filename to avoid mixing downloads.")
        case .destinationExists:
            L10n.t("File already exists. Download was not started without overwrite permission.")
        case .destinationUnavailable:
            L10n.t("Destination folder does not exist or is unavailable.")
        case .sizeMismatch(let expected, let actual):
            L10n.f("Downloaded file size mismatch: expected %lld, got %lld.", expected, actual)
        case .startupFailed(let details):
            L10n.f("Failed to start aria2. %@", details)
        case .processFailed(let code):
            L10n.f("aria2 exited with an error (code %lld).", Int64(code))
        case .downloadFailed(let code):
            if let code {
                L10n.f("aria2 failed to download the file (code %lld).", Int64(code))
            } else {
                L10n.t("aria2 failed to download the file.")
            }
        case .rpcFailed(let details):
            L10n.f("Local aria2 RPC failure. %@", details)
        }
    }
}

/// Скачивание прямых HTTP/HTTPS-файлов через aria2.
/// Очередь, история и отмена остаются в DownloadManager; движок выполняет
/// одно задание и сообщает универсальный прогресс.
@MainActor
final class Aria2DownloadEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .aria2

    private let resolver: HTTPResolver
    private let locatorExecutable: @MainActor () -> URL?
    private let allowLoopbackForTesting: Bool
    private var pauseRequested: Set<UUID> = []
    private var sleepTasks: [UUID: Task<Void, Never>] = [:]

    init(
        resolver: HTTPResolver = HTTPResolver(),
        locatorExecutable: @escaping @MainActor () -> URL? = {
            Aria2Locator.currentExecutableURL()
        },
        allowLoopbackForTesting: Bool = HTTPURLPolicy.debugAllowsLoopbackForTesting
    ) {
        self.resolver = resolver
        self.locatorExecutable = locatorExecutable
        self.allowLoopbackForTesting = allowLoopbackForTesting
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        sleepTasks[jobID]?.cancel()
    }

    func clearPauseRequest(for jobID: UUID) {
        pauseRequested.remove(jobID)
        sleepTasks.removeValue(forKey: jobID)?.cancel()
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            sleepTasks.removeValue(forKey: job.id)?.cancel()
            pauseRequested.remove(job.id)
        }

        if pauseRequested.remove(job.id) != nil {
            throw DownloadEngineError.pausedByUser
        }

        guard let aria2URL = locatorExecutable() else {
            throw Aria2EngineError.notInstalled
        }
        guard !job.isDirectory else {
            throw Aria2EngineError.unsupportedResource
        }
        guard let sourceURL = job.transientSourceURL ?? URL(string: job.sourcePath) else {
            throw Aria2EngineError.invalidSourceURL
        }

        let info = try await resolver.analyze(sourceURL)
        guard info.kind == .file else {
            throw Aria2EngineError.webPage
        }
        try Task.checkCancellation()
        if pauseRequested.remove(job.id) != nil {
            throw DownloadEngineError.pausedByUser
        }

        try prepareDestination(for: job, info: info)

        let aria2StateURL = Self.aria2StateURL(for: job.destinationURL)
        SecureFiles.hideFromFinderIfPresent(aria2StateURL)
        defer { SecureFiles.hideFromFinderIfPresent(aria2StateURL) }

        guard let endpoint = Aria2RPCEndpoint.make() else {
            throw Aria2EngineError.rpcFailed(L10n.t("failed to allocate a local port"))
        }
        let rpc = Aria2RPCClient(endpoint: endpoint)

        let proxy: Aria2SafeProxy
        do {
            proxy = try await Aria2SafeProxy.start(
                allowLoopbackForTesting: allowLoopbackForTesting
            )
        } catch {
            throw Aria2EngineError.startupFailed(L10n.t("secure proxy failed to start"))
        }
        defer { proxy.stop() }

        if pauseRequested.remove(job.id) != nil {
            throw DownloadEngineError.pausedByUser
        }

        let configuration = try Aria2RuntimeConfiguration.create(
            endpoint: endpoint,
            proxy: proxy
        )
        defer { configuration.remove() }

        let gid = Self.makeGID()
        let arguments = Self.arguments(
            job: job,
            info: info,
            endpoint: endpoint,
            gid: gid,
            configurationPath: configuration.fileURL.path
        )

        let processTask = Task {
            try await ProcessRunner.shared.run(
                executableURL: aria2URL,
                arguments: arguments,
                timeout: 24 * 60 * 60
            )
        }
        defer { processTask.cancel() }

        do {
            try await rpc.waitUntilReady()
            SecureFiles.hideFromFinderIfPresent(aria2StateURL)
        } catch {
            processTask.cancel()
            let result = try? await processTask.value
            if let result, result.exitCode != 0 {
                throw Aria2EngineError.startupFailed(Self.startupMessage(from: result))
            }
            throw Aria2EngineError.startupFailed(Self.safeStartupError(error))
        }

        var lastSnapshot: Aria2DownloadStatus?
        var consecutiveRPCFailures = 0

        do {
            while true {
                try Task.checkCancellation()
                SecureFiles.hideFromFinderIfPresent(aria2StateURL)

                if pauseRequested.contains(job.id) {
                    await Self.gracefulStop(processTask: processTask, rpc: rpc)
                    pauseRequested.remove(job.id)
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    let stateExists = FileManager.default.fileExists(
                        atPath: Self.aria2StateURL(for: job.destinationURL).path
                    )
                    let knownSize = info.size ?? lastSnapshot?.totalLength ?? job.expectedSize ?? 0
                    if !stateExists,
                       (lastSnapshot?.isComplete == true || knownSize > 0),
                       (try? verifyResult(for: job, info: info, lastStatus: lastSnapshot)) != nil {
                        try? FileManager.default.removeItem(at: Self.sidecarURL(for: job.destinationURL))
                        return
                    }
                    throw DownloadEngineError.pausedByUser
                }

                do {
                    if let status = try await rpc.tellStatus(gid: gid) {
                        consecutiveRPCFailures = 0
                        lastSnapshot = status
                        report(status, info: info, job: job, progress: progress)

                        if status.isError {
                            await rpc.shutdown(force: true)
                            throw Aria2EngineError.downloadFailed(status.errorCode)
                        }
                        if status.isComplete {
                            break
                        }
                    }
                } catch let error as Aria2RPCError {
                    consecutiveRPCFailures += 1
                    if consecutiveRPCFailures >= 10 {
                        throw Aria2EngineError.rpcFailed(error.localizedDescription)
                    }
                }

                if pauseRequested.contains(job.id) {
                    continue
                }

                let sleepTask = Task<Void, Never> {
                    _ = try? await Task.sleep(nanoseconds: 250_000_000)
                }
                sleepTasks[job.id] = sleepTask
                await withTaskCancellationHandler {
                    await sleepTask.value
                } onCancel: {
                    sleepTask.cancel()
                }
                sleepTasks.removeValue(forKey: job.id)
            }

            await rpc.shutdown(force: false)
            processTask.cancel()
            _ = try? await processTask.value

            if let lastSnapshot {
                report(lastSnapshot, info: info, job: job, progress: progress)
            }

            try verifyResult(for: job, info: info, lastStatus: lastSnapshot)
            try? FileManager.default.removeItem(at: Self.sidecarURL(for: job.destinationURL))
        } catch DownloadEngineError.pausedByUser {
            throw DownloadEngineError.pausedByUser
        } catch is CancellationError {
            processTask.cancel()
            throw CancellationError()
        } catch {
            await rpc.shutdown(force: true)
            processTask.cancel()
            throw error
        }
    }

    private static func gracefulStop(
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
    }

    // MARK: - Destination and partial state

    private func prepareDestination(
        for job: DownloadJob,
        info: HTTPResourceInfo
    ) throws {
        var isDirectory: ObjCBool = false
        let parentExists = FileManager.default.fileExists(
            atPath: job.destinationDirectory.path,
            isDirectory: &isDirectory
        )
        guard parentExists, isDirectory.boolValue else {
            throw Aria2EngineError.destinationUnavailable
        }

        let destinationExists = FileManager.default.fileExists(atPath: job.destinationURL.path)
        let aria2StateURL = Self.aria2StateURL(for: job.destinationURL)
        let stateExists = FileManager.default.fileExists(atPath: aria2StateURL.path)
        let sidecarURL = Self.sidecarURL(for: job.destinationURL)
        let identity = Self.partialIdentity(for: job)

        if stateExists {
            guard let sidecarData = try? Data(contentsOf: sidecarURL),
                  let sidecar = try? JSONDecoder().decode(PartialIdentity.self, from: sidecarData),
                  sidecar.identity == identity else {
                throw Aria2EngineError.partialFromDifferentURL
            }
            guard info.acceptsRanges else {
                throw Aria2EngineError.resumeUnavailable
            }
        } else if destinationExists {
            let isOwnEmptyPartial: Bool = {
                guard let sidecarData = try? Data(contentsOf: sidecarURL),
                      let sidecar = try? JSONDecoder().decode(PartialIdentity.self, from: sidecarData),
                      sidecar.identity == identity else {
                    return false
                }
                let attrs = try? FileManager.default.attributesOfItem(atPath: job.destinationURL.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
                return size == 0
            }()
            guard job.allowOverwrite || isOwnEmptyPartial else {
                throw Aria2EngineError.destinationExists
            }
            do {
                try FileManager.default.removeItem(at: job.destinationURL)
            } catch {
                throw Aria2EngineError.destinationUnavailable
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
                throw Aria2EngineError.destinationUnavailable
            }
        }
    }

    private func verifyResult(
        for job: DownloadJob,
        info: HTTPResourceInfo,
        lastStatus: Aria2DownloadStatus?
    ) throws {
        let path = job.destinationURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw Aria2EngineError.processFailed(-1)
        }

        let expected = info.size ?? lastStatus?.totalLength ?? job.expectedSize
        guard let expected, expected > 0 else { return }

        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let actual = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        guard actual == expected else {
            throw Aria2EngineError.sizeMismatch(expected: expected, actual: actual)
        }
    }

    private func report(
        _ status: Aria2DownloadStatus,
        info: HTTPResourceInfo,
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) {
        let total = status.totalLength ?? info.size ?? job.expectedSize
        let speed = status.downloadSpeed
        let eta: TimeInterval?
        if let total, let speed, speed > 0, total > status.completedLength {
            eta = Double(total - status.completedLength) / speed
        } else if status.isComplete {
            eta = 0
        } else {
            eta = nil
        }

        progress(DownloadEngineProgress(
            bytes: status.completedLength,
            totalBytes: total,
            speed: speed,
            eta: eta
        ))
    }

    // MARK: - Process arguments

    private static func arguments(
        job: DownloadJob,
        info: HTTPResourceInfo,
        endpoint: Aria2RPCEndpoint,
        gid: String,
        configurationPath: String
    ) -> [String] {
        let connections = info.acceptsRanges ? 8 : 1
        return [
            "--conf-path=\(configurationPath)",
            "--stop-with-process=\(getpid())",
            "--dir=\(job.destinationDirectory.path)",
            "--out=\(job.destinationURL.lastPathComponent)",
            "--gid=\(gid)",
            "--continue=\(info.acceptsRanges ? "true" : "false")",
            "--split=\(connections)",
            "--max-connection-per-server=\(connections)",
            "--min-split-size=1M",
            "--max-tries=5",
            "--retry-wait=2",
            "--connect-timeout=20",
            "--timeout=60",
            "--auto-file-renaming=false",
            "--allow-overwrite=true",
            "--auto-save-interval=1",
            "--file-allocation=none",
            "--http-accept-gzip=false",
            info.finalURL.absoluteString
        ]
    }

    private static func makeGID() -> String {
        UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(16)
            .lowercased()
    }

    private static func aria2StateURL(for destination: URL) -> URL {
        URL(fileURLWithPath: destination.path + ".aria2")
    }

    private static func sidecarURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).downdone-http.json")
    }

    private static func partialIdentity(for job: DownloadJob) -> String {
        let source = job.sourcePath
        let size = job.expectedSize.map(String.init) ?? "unknown"
        let digest = SHA256.hash(data: Data("\(source)|\(size)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func startupMessage(from result: ProcessResult) -> String {
        if result.timedOut {
            return L10n.t("startup timeout")
        }
        return L10n.f("exit code %lld", Int64(result.exitCode))
    }

    private static func safeStartupError(_ error: Error) -> String {
        if let aria2Error = error as? Aria2RPCError {
            switch aria2Error {
            case .unavailable:
                return L10n.t("local RPC did not respond")
            case .invalidResponse:
                return L10n.t("invalid local RPC response")
            case .rpc:
                return L10n.t("local RPC reported an error")
            }
        }
        return L10n.t("local RPC did not respond")
    }
}

private struct PartialIdentity: Codable, Sendable {
    let identity: String
}

/// Временный конфиг aria2 с секретом RPC. Файл 0600 в сессии 0700,
/// удаляется после завершения процесса.
private struct Aria2RuntimeConfiguration {
    let directoryURL: URL
    let fileURL: URL

    static func create(
        endpoint: Aria2RPCEndpoint,
        proxy: Aria2SafeProxy
    ) throws -> Aria2RuntimeConfiguration {
        let directory = RcloneRuntimeSession.sessionDirectory
            .appendingPathComponent("aria2-\(UUID().uuidString)", isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(directory)

        let file = directory.appendingPathComponent("aria2.conf", isDirectory: false)
        let contents = """
        enable-rpc=true
        rpc-listen-all=false
        rpc-listen-port=\(endpoint.port)
        rpc-secret=\(endpoint.secret)
        rpc-allow-origin-all=false
        all-proxy=\(proxy.proxyURL)
        console-log-level=warn
        quiet=true
        show-console-readout=false
        summary-interval=0

        """
        do {
            try SecureFiles.createPrivateFile(at: file, contents: Data(contents.utf8))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw Aria2EngineError.rpcFailed(L10n.t("failed to create private config"))
        }
        return Aria2RuntimeConfiguration(directoryURL: directory, fileURL: file)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
