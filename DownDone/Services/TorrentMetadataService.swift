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
    case unsafeNetworkAddress(String)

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
        case .unsafeNetworkAddress(let address):
            L10n.f("The torrent references a local or reserved address: %@.", address)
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
    let settingsProvider: @MainActor @Sendable () -> TorrentSettings

    init(
        locator: @escaping @Sendable () -> URL? = { Aria2Locator.currentExecutableURL() },
        runner: any ProcessRunning = ProcessRunner.shared,
        policy: TorrentNetworkPolicy = .appDefault,
        workingRoot: @escaping @Sendable () -> URL = {
            ApplicationPaths.dataDirectory()
                .appendingPathComponent("torrents", isDirectory: true)
        },
        settingsProvider: @escaping @MainActor @Sendable () -> TorrentSettings = {
            TorrentSettings.load()
        }
    ) {
        self.locator = locator
        self.runner = runner
        self.policy = policy
        self.workingRoot = workingRoot
        self.settingsProvider = settingsProvider
    }

    func fetch(
        magnet: TorrentMagnet,
        timeout: TimeInterval = 120
    ) async throws -> TorrentMetadataResult {
        guard let executable = locator() else {
            throw TorrentMetadataError.aria2Unavailable
        }

        if !policy.allowLocalForTesting {
            try await validateMagnetNetworkAddresses(magnet)
        }

        let settings = await settingsProvider()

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

        guard let tcpPort = TorrentPortAllocator.resolveTCP(preferred: settings.manualListenPort),
              let udpPort = TorrentPortAllocator.resolveUDP(preferred: settings.manualDHTPort) else {
            throw TorrentMetadataError.startupFailed(L10n.t("failed to allocate network port"))
        }

        let proxy: Aria2SafeProxy
        do {
            proxy = try await Aria2SafeProxy.start(
                allowLoopbackForTesting: policy.allowLocalForTesting,
                restrictToStandardPorts: false
            )
        } catch {
            throw TorrentMetadataError.startupFailed(L10n.t("secure proxy failed to start"))
        }
        defer { proxy.stop() }

        let confURL = directory.appendingPathComponent("aria2-meta.conf", isDirectory: false)
        let confLines = [
            "http-proxy=\(proxy.proxyURL)",
            "https-proxy=\(proxy.proxyURL)",
            "no-proxy="
        ]
        do {
            try SecureFiles.createPrivateFile(
                at: confURL,
                contents: Data((confLines.joined(separator: "\n") + "\n").utf8)
            )
        } catch {
            throw TorrentMetadataError.startupFailed(L10n.t("failed to create private config"))
        }

        let allowDiscovery = !settings.disablePeerDiscovery
        let arguments = Self.arguments(
            magnet: magnet.sanitizedURI,
            directory: directory.path,
            tcpPort: tcpPort,
            udpPort: udpPort,
            confPath: confURL.path,
            enableDHT: allowDiscovery,
            enableDHT6: allowDiscovery && settings.enableDHT6,
            enablePEX: allowDiscovery,
            requireCrypto: settings.requirePeerEncryption
        )

        let processTask = Task {
            try await runner.run(
                executableURL: executable,
                arguments: arguments,
                timeout: max(timeout + 15, 30),
                environment: ["NO_PROXY": "", "no_proxy": ""],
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

    private func validateMagnetNetworkAddresses(_ magnet: TorrentMagnet) async throws {
        struct Target: Sendable, Hashable {
            let url: URL
            let isWebSeed: Bool
        }
        var targets: [Target] = []
        var seen = Set<Target>()
        for raw in magnet.trackers {
            if let url = URL(string: raw) {
                let target = Target(url: url, isWebSeed: false)
                if seen.insert(target).inserted {
                    targets.append(target)
                }
            }
        }
        for raw in magnet.webSeeds {
            if let url = URL(string: raw) {
                let target = Target(url: url, isWebSeed: true)
                if seen.insert(target).inserted {
                    targets.append(target)
                }
            }
        }
        guard !targets.isEmpty else { return }

        let policy = self.policy
        try await withThrowingTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask {
                    let result: TorrentDNSValidationResult
                    if target.isWebSeed {
                        result = await policy.validateWebSeedWithDNS(target.url)
                    } else {
                        result = await policy.validateTrackerWithDNS(target.url)
                    }
                    if case .blockedPrivateAddress(let address) = result {
                        throw TorrentMetadataError.unsafeNetworkAddress(address)
                    }
                }
            }
            try await group.waitForAll()
        }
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
        udpPort: UInt16,
        confPath: String? = nil,
        enableDHT: Bool = true,
        enableDHT6: Bool = false,
        enablePEX: Bool = true,
        requireCrypto: Bool = false
    ) -> [String] {
        var args: [String] = []
        if let confPath, !confPath.isEmpty {
            args.append("--conf-path=\(confPath)")
        }
        args.append(contentsOf: [
            "--dir=\(directory)",
            "--bt-metadata-only=true",
            "--bt-save-metadata=true",
            "--bt-load-saved-metadata=false",
            "--follow-torrent=false",
            "--file-allocation=none",
            "--seed-time=0",
            "--enable-dht=\(enableDHT ? "true" : "false")",
            "--enable-dht6=\((enableDHT && enableDHT6) ? "true" : "false")",
            "--enable-peer-exchange=\(enablePEX ? "true" : "false")",
            "--bt-enable-lpd=false",
            "--listen-port=\(tcpPort)",
            "--dht-listen-port=\(udpPort)",
            "--bt-max-peers=100",
            "--max-overall-upload-limit=0",
            "--console-log-level=warn",
            "--summary-interval=0",
            "--show-console-readout=false",
            "--auto-save-interval=1",
            "--stop-with-process=\(getpid())"
        ])
        if requireCrypto {
            args.append("--bt-require-crypto=true")
            args.append("--bt-min-crypto-level=arc4")
        }
        args.append(magnet)
        return args
    }
}
