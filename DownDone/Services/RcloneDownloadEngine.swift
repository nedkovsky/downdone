import Foundation

/// Адаптер существующего rclone-скачивания.
@MainActor
final class RcloneDownloadEngine: DownloadEngine {
    typealias ServiceProvider = (String) async throws -> RcloneService
    typealias LeaseAwareServiceProvider = (String, UInt64?) async throws -> (RcloneService, UInt64?)

    let kind: DownloadEngineKind = .rclone

    private let leaseAwareServiceProvider: LeaseAwareServiceProvider

    init(serviceProvider: @escaping ServiceProvider) {
        self.leaseAwareServiceProvider = { accountID, _ in
            let service = try await serviceProvider(accountID)
            return (service, nil)
        }
    }

    init(leaseAwareServiceProvider: @escaping LeaseAwareServiceProvider) {
        self.leaseAwareServiceProvider = leaseAwareServiceProvider
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        try Task.checkCancellation()

        let destinationExists = FileManager.default.fileExists(atPath: job.destinationURL.path)
        if destinationExists && !job.allowOverwrite {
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
            if !succeeded, !job.isDirectory, !destinationExists {
                try? FileManager.default.removeItem(at: job.destinationURL)
            }
        }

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

            let arguments = Self.downloadArguments(for: job, rcEndpoint: rcEndpoint)
            let result: ProcessResult
            do {
                result = try await service.executeProcess(
                    arguments: arguments,
                    timeout: Self.downloadTimeout,
                    environment: Self.rcEnvironment(for: rcEndpoint),
                    onOutput: progressHandler
                )
            } catch {
                poller?.cancel()
                throw error
            }
            poller?.cancel()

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

    // MARK: - Command building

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
            "--inplace",
            "--multi-thread-streams", "8",
            "--multi-thread-cutoff", "100M",
            "--retries", "10",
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
}
