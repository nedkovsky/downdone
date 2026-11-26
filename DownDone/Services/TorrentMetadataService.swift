import Darwin
import Foundation

enum TorrentMetadataError: LocalizedError, Equatable {
    case aria2Unavailable
    case timeout
    case noSources
    case cancelled
    case hashMismatch
    case startupFailed(String)
    case processFailed(Int32)
    case invalidMetadata(String)

    var errorDescription: String? {
        switch self {
        case .aria2Unavailable:
            L10n.t("aria2 not found: fetching torrent metadata is unavailable.")
        case .timeout:
            L10n.t("Failed to fetch torrent metadata in time. There may be no available peers.")
        case .noSources:
            L10n.t("No metadata sources available. Check the magnet link, trackers, or try again later.")
        case .cancelled:
            L10n.t("Metadata fetch cancelled.")
        case .hashMismatch:
            L10n.t("Fetched metadata did not match the info hash from the magnet link.")
        case .startupFailed(let details):
            L10n.f("Failed to start aria2 to fetch metadata. %@", details)
        case .processFailed(let code):
            L10n.f("aria2 failed while fetching metadata (code %lld).", Int64(code))
        case .invalidMetadata(let details):
            L10n.f("Fetched torrent metadata was rejected: %@", details)
        }
    }
}

struct TorrentMetadataResult: Sendable, Equatable {
    let metadata: TorrentMetadata
    /// Проверенные байты .torrent для приватного сохранения.
    let torrentData: Data
}

protocol TorrentMetadataFetching: Sendable {
    func fetch(
        magnet: TorrentMagnet,
        timeout: TimeInterval
    ) async throws -> TorrentMetadataResult
}

/// Получение метаданных magnet-ссылки через aria2 в режиме
/// `bt-metadata-only`. Полезная нагрузка не скачивается. Процесс, каталог
/// и временные файлы живут только на время операции.
struct TorrentMetadataService: TorrentMetadataFetching {
    let locator: @Sendable () -> URL?
    let runner: any ProcessRunning
    let policy: TorrentNetworkPolicy
    let workingRoot: @Sendable () -> URL

    init(
        locator: @escaping @Sendable () -> URL? = { Aria2Locator.currentExecutableURL() },
        runner: any ProcessRunning = ProcessRunner.shared,
        policy: TorrentNetworkPolicy = .appDefault,
        workingRoot: @escaping @Sendable () -> URL = {
            ApplicationPaths.dataDirectory()
                .appendingPathComponent("torrents", isDirectory: true)
        }
    ) {
        self.locator = locator
        self.runner = runner
        self.policy = policy
        self.workingRoot = workingRoot
    }

    func fetch(
        magnet: TorrentMagnet,
        timeout: TimeInterval = 120
    ) async throws -> TorrentMetadataResult {
        guard let executable = locator() else {
            throw TorrentMetadataError.aria2Unavailable
        }
        let root = workingRoot()
        try? SecureFiles.ensurePrivateDirectory(root)
        let directory = root.appendingPathComponent(
            "metadata-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try SecureFiles.ensurePrivateDirectory(directory)
        } catch {
            throw TorrentMetadataError.startupFailed(L10n.t("failed to create temporary directory"))
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        guard let tcpPort = TorrentPortAllocator.allocateTCP(),
              let udpPort = TorrentPortAllocator.allocateUDP() else {
            throw TorrentMetadataError.startupFailed(L10n.t("failed to allocate network port"))
        }

        let arguments = Self.arguments(
            magnet: magnet.sanitizedURI,
            directory: directory.path,
            tcpPort: tcpPort,
            udpPort: udpPort
        )

        let processTask = Task {
            try await runner.run(
                executableURL: executable,
                arguments: arguments,
                timeout: max(timeout + 15, 30),
                environment: nil,
                onOutput: nil
            )
        }
        defer { processTask.cancel() }

        let metadataURL = directory
            .appendingPathComponent("\(magnet.infoHash).torrent", isDirectory: false)
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            try Task.checkCancellation()

            if FileManager.default.fileExists(atPath: metadataURL.path) {
                return try finishedResult(
                    metadataURL: metadataURL,
                    magnet: magnet
                )
            }

            if processTask.isCancelled {
                throw TorrentMetadataError.cancelled
            }

            try await Task.sleep(nanoseconds: 250_000_000)
        }

        processTask.cancel()
        _ = try? await processTask.value
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            return try finishedResult(metadataURL: metadataURL, magnet: magnet)
        }
        throw TorrentMetadataError.timeout
    }

    func finishedResult(
        metadataURL: URL,
        magnet: TorrentMagnet
    ) throws -> TorrentMetadataResult {
        guard let data = try? Data(contentsOf: metadataURL) else {
            throw TorrentMetadataError.invalidMetadata(L10n.t("failed to read metadata file"))
        }
        do {
            let metadata = try TorrentMetadataParser.parse(
                data: data,
                sourceKind: .magnet,
                sanitizedMagnet: magnet.historyURI,
                policy: policy
            )
            guard metadata.infoHash == magnet.infoHash else {
                throw TorrentMetadataError.hashMismatch
            }
            return TorrentMetadataResult(metadata: metadata, torrentData: data)
        } catch let error as TorrentParseError {
            throw TorrentMetadataError.invalidMetadata(error.localizedDescription)
        }
    }

    static func arguments(
        magnet: String,
        directory: String,
        tcpPort: UInt16,
        udpPort: UInt16
    ) -> [String] {
        [
            "--dir=\(directory)",
            "--bt-metadata-only=true",
            "--bt-save-metadata=true",
            "--bt-load-saved-metadata=false",
            "--follow-torrent=false",
            "--file-allocation=none",
            "--seed-time=0",
            "--enable-dht=true",
            "--enable-dht6=false",
            "--enable-peer-exchange=true",
            "--bt-enable-lpd=false",
            "--listen-port=\(tcpPort)",
            "--dht-listen-port=\(udpPort)",
            "--bt-max-peers=100",
            "--max-overall-upload-limit=0",
            "--console-log-level=warn",
            "--summary-interval=0",
            "--show-console-readout=false",
            "--auto-save-interval=1",
            "--stop-with-process=\(getpid())",
            magnet
        ]
    }
}
