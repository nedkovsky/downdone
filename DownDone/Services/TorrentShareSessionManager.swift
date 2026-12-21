import AppKit
import Combine
import Darwin
import Foundation
import UniformTypeIdentifiers

enum TorrentShareError: LocalizedError, Equatable {
    case aria2NotFound
    case startupFailed(String)
    case rpcFailed(String)
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .aria2NotFound:
            L10n.t("aria2 not found. Sharing via .torrent is unavailable.")
        case .startupFailed(let detail):
            L10n.f("Failed to start aria2 seeding: %@", detail)
        case .rpcFailed(let detail):
            L10n.f("Local aria2 RPC failure: %@", detail)
        case .ioError(let detail):
            L10n.f("File system error: %@", detail)
        }
    }
}

enum TorrentShareState: Equatable, Sendable {
    case starting
    case seeding
    case completed
    case stopped
    case failed

    var isActive: Bool {
        switch self {
        case .starting, .seeding:
            true
        case .completed, .stopped, .failed:
            false
        }
    }

    var title: String {
        switch self {
        case .starting:
            L10n.t("Starting seeding…")
        case .seeding:
            L10n.t("Seeding")
        case .completed:
            L10n.t("Completed (1 copy seeded)")
        case .stopped:
            L10n.t("Stopped")
        case .failed:
            L10n.t("Error")
        }
    }
}

struct TorrentShareSessionItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let infoHash: String
    let magnetURI: String
    let torrentFileURL: URL
    let totalSize: Int64
    let fileCount: Int
    let autoStopAfterOneCopy: Bool
    let listenPort: UInt16
    let privacy: TorrentPrivacyModes
    var state: TorrentShareState
    var uploadedBytes: Int64
    var uploadSpeedBytesPerSec: Double?
    var peerCount: Int
    var isSeederConfirmed: Bool
    let createdAt: Date
    var errorMessage: String?

    var uploadProgress: Double {
        guard totalSize > 0 else { return 0 }
        return min(1.0, Double(uploadedBytes) / Double(totalSize))
    }
}

/// Менеджер локальной BitTorrent-раздачи («Torrent-файл (без сайта)»).
/// Раздаёт выбранные файлы напрямую с их исходных мест на диске (без копирования)
/// через встроенный `aria2c`, независимо от слотов `DownloadManager`, и удерживает
/// `SleepPreventer`, пока активна хотя бы одна раздача.
@MainActor
final class TorrentShareSessionManager: ObservableObject {
    @Published private(set) var sessions: [TorrentShareSessionItem] = []
    @Published private(set) var isCreating = false
    @Published var lastError: String?

    private let locator: @MainActor () -> URL?
    private let runner: any ProcessRunning
    private let sharesRoot: URL
    private let dhtFileURL: URL
    private let defaultTrackers: [String]
    private let sleepPreventer = SleepPreventer()

    private var activeHandles: [UUID: ActiveSeedHandle] = [:]

    private final class ActiveSeedHandle {
        let gid: String
        let rpc: Aria2RPCClient
        let processTask: Task<ProcessResult, Error>
        let processState: SeedProcessState
        let runtimeDirectory: URL
        var pollTask: Task<Void, Never>?

        init(
            gid: String,
            rpc: Aria2RPCClient,
            processTask: Task<ProcessResult, Error>,
            processState: SeedProcessState,
            runtimeDirectory: URL
        ) {
            self.gid = gid
            self.rpc = rpc
            self.processTask = processTask
            self.processState = processState
            self.runtimeDirectory = runtimeDirectory
        }
    }

    init(
        locator: @escaping @MainActor () -> URL? = { Aria2Locator.currentExecutableURL() },
        runner: any ProcessRunning = ProcessRunner.shared,
        sharesRoot: URL? = nil,
        dhtFileURL: URL? = nil,
        defaultTrackers: [String] = TorrentCreator.defaultTrackers
    ) {
        self.locator = locator
        self.runner = runner
        self.sharesRoot = sharesRoot
            ?? ApplicationPaths.dataDirectory().appendingPathComponent("torrent-shares", isDirectory: true)
        self.dhtFileURL = dhtFileURL ?? TorrentSessionStore().dhtFileURL
        self.defaultTrackers = defaultTrackers
    }

    var activeSessionsCount: Int {
        sessions.filter { $0.state.isActive }.count
    }

    var isSleepPrevented: Bool {
        sleepPreventer.isActive
    }

    /// Создаёт `.torrent`-файл и запускает локальную раздачу оригинальных файлов
    /// напрямую через `aria2c` без копирования данных.
    /// Если задан `saveTorrentTo`, `.torrent` сохраняется ровно по выбранному пользователем
    /// пути (и не удаляется при остановке/удалении карточки), а `aria2c` использует временную
    /// копию в `run/`.
    @discardableResult
    func createAndSeed(
        from urls: [URL],
        name: String? = nil,
        autoStopAfterOneCopy: Bool = true,
        trackers: [String]? = nil,
        pieceLength: Int? = nil,
        saveTorrentTo destinationURL: URL? = nil
    ) async throws -> TorrentShareSessionItem {
        guard let aria2URL = locator() else {
            throw TorrentShareError.aria2NotFound
        }
        guard !urls.isEmpty else {
            throw TorrentCreatorError.emptySelection
        }

        isCreating = true
        lastError = nil
        defer { isCreating = false }

        let privacy = TorrentSettings.load().privacyModes
        let created = try await TorrentCreator.create(
            from: urls,
            name: name,
            trackers: trackers ?? defaultTrackers,
            pieceLength: pieceLength,
            includeCreator: !privacy.anonymousMode
        )

        let sessionID = UUID()
        let sessionDirectory = sharesRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        let runtimeDirectory = sessionDirectory.appendingPathComponent("run", isDirectory: true)

        do {
            try SecureFiles.ensurePrivateDirectory(sessionDirectory)
            try SecureFiles.ensurePrivateDirectory(runtimeDirectory)
        } catch {
            throw TorrentShareError.ioError(error.localizedDescription)
        }

        let torrentFileName = Self.safeTorrentFilename(for: created.displayName)
        let aria2TorrentURL: URL
        let displayedTorrentURL: URL
        do {
            if let destinationURL {
                try created.torrentData.write(to: destinationURL, options: [.atomic])
                aria2TorrentURL = runtimeDirectory.appendingPathComponent("seed.torrent", isDirectory: false)
                try SecureFiles.writePrivateAtomic(created.torrentData, to: aria2TorrentURL)
                displayedTorrentURL = destinationURL
            } else {
                let internalURL = sessionDirectory.appendingPathComponent(torrentFileName, isDirectory: false)
                try SecureFiles.writePrivateAtomic(created.torrentData, to: internalURL)
                aria2TorrentURL = internalURL
                displayedTorrentURL = internalURL
            }
        } catch {
            try? FileManager.default.removeItem(at: sessionDirectory)
            throw TorrentShareError.ioError(error.localizedDescription)
        }

        guard let endpoint = Aria2RPCEndpoint.make() else {
            try? FileManager.default.removeItem(at: sessionDirectory)
            throw TorrentShareError.rpcFailed(L10n.t("failed to allocate local RPC port"))
        }
        guard let listenPort = TorrentPortAllocator.allocateTCP(),
              let dhtPort = TorrentPortAllocator.allocateUDP() else {
            try? FileManager.default.removeItem(at: sessionDirectory)
            throw TorrentShareError.startupFailed(L10n.t("failed to allocate BitTorrent ports"))
        }

        let gid = String(
            UUID().uuidString
                .replacingOccurrences(of: "-", with: "")
                .prefix(16)
                .lowercased()
        )
        // Изолированный dht.dat внутри runtimeDirectory: параллельные процессы
        // aria2c не конфликтуют при записи общего dht.dat. При наличии базового
        // dht.dat копируем его как начальный кэш узлов.
        let sessionDHTURL = runtimeDirectory.appendingPathComponent("dht.dat", isDirectory: false)
        if let seedDHTData = try? Data(contentsOf: dhtFileURL), !seedDHTData.isEmpty {
            try? SecureFiles.createPrivateFile(at: sessionDHTURL, contents: seedDHTData)
        }

        let configURL = runtimeDirectory.appendingPathComponent("aria2.conf", isDirectory: false)
        let configLines = Self.configurationLines(
            endpoint: endpoint,
            listenPort: listenPort,
            dhtPort: dhtPort,
            dhtFilePath: sessionDHTURL.path,
            autoStopAfterOneCopy: autoStopAfterOneCopy,
            privacy: privacy
        )
        do {
            try SecureFiles.createPrivateFile(
                at: configURL,
                contents: Data((configLines.joined(separator: "\n") + "\n").utf8)
            )
        } catch {
            try? FileManager.default.removeItem(at: sessionDirectory)
            throw TorrentShareError.rpcFailed(L10n.t("failed to create private aria2 config"))
        }

        let arguments = Self.arguments(
            configurationPath: configURL.path,
            torrentPath: aria2TorrentURL.path,
            rootDirectory: created.rootDirectory,
            gid: gid,
            indexOutMap: created.indexOutMap
        )

        let processState = SeedProcessState()
        let processTask = Task { [runner] in
            defer { processState.markFinished() }
            return try await runner.run(
                executableURL: aria2URL,
                arguments: arguments,
                timeout: 30 * 24 * 60 * 60,
                environment: Aria2RuntimeEnvironment.values(for: aria2URL),
                onOutput: nil
            )
        }

        let rpc = Aria2RPCClient(endpoint: endpoint)
        do {
            try await rpc.waitUntilReady(timeout: 10)
        } catch {
            processTask.cancel()
            try? FileManager.default.removeItem(at: sessionDirectory)
            let exitDetail: String
            if let result = try? await processTask.value, result.exitCode != 0 {
                exitDetail = L10n.f("exit code %lld", Int64(result.exitCode))
            } else {
                exitDetail = L10n.t("local RPC did not respond")
            }
            throw TorrentShareError.startupFailed(exitDetail)
        }

        let item = TorrentShareSessionItem(
            id: sessionID,
            displayName: created.displayName,
            infoHash: created.infoHash,
            magnetURI: created.magnetURI,
            torrentFileURL: displayedTorrentURL,
            totalSize: created.totalSize,
            fileCount: created.fileCount,
            autoStopAfterOneCopy: autoStopAfterOneCopy,
            listenPort: listenPort,
            privacy: privacy,
            state: .seeding,
            uploadedBytes: 0,
            uploadSpeedBytesPerSec: nil,
            peerCount: 0,
            isSeederConfirmed: false,
            createdAt: Date(),
            errorMessage: nil
        )
        sessions.insert(item, at: 0)

        let handle = ActiveSeedHandle(
            gid: gid,
            rpc: rpc,
            processTask: processTask,
            processState: processState,
            runtimeDirectory: runtimeDirectory
        )
        activeHandles[sessionID] = handle
        updateSleepAssertion()

        handle.pollTask = Task { [weak self] in
            await self?.pollLoop(sessionID: sessionID, handle: handle)
        }

        return item
    }

    /// Останавливает активную раздачу, корректно завершает `aria2c` и удаляет временный конфиг.
    func stop(sessionID: UUID) async {
        guard let handle = activeHandles.removeValue(forKey: sessionID) else {
            updateSession(sessionID) { item in
                if item.state.isActive {
                    item.state = .stopped
                    item.uploadSpeedBytesPerSec = nil
                    item.peerCount = 0
                }
            }
            updateSleepAssertion()
            return
        }

        handle.pollTask?.cancel()
        await Self.stopProcess(
            processTask: handle.processTask,
            rpc: handle.rpc,
            graceful: true
        )
        try? FileManager.default.removeItem(at: handle.runtimeDirectory)

        updateSession(sessionID) { item in
            if item.state.isActive {
                item.state = .stopped
                item.uploadSpeedBytesPerSec = nil
                item.peerCount = 0
            }
        }
        updateSleepAssertion()
    }

    /// Убирает завершённую/остановленную раздачу из списка и удаляет её приватный каталог.
    @discardableResult
    func removeSession(sessionID: UUID) -> Bool {
        guard activeHandles[sessionID] == nil else { return false }
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        let removed = sessions.remove(at: index)
        let sessionDirectory = sharesRoot.appendingPathComponent(removed.id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: sessionDirectory)
        updateSleepAssertion()
        return true
    }

    /// Немедленное завершение всех раздач при выходе из приложения.
    func shutdownAll() {
        let handles = Array(activeHandles.values)
        activeHandles.removeAll()
        for handle in handles {
            handle.pollTask?.cancel()
            handle.processTask.cancel()
            try? FileManager.default.removeItem(at: handle.runtimeDirectory)
        }
        for index in sessions.indices where sessions[index].state.isActive {
            sessions[index].state = .stopped
            sessions[index].uploadSpeedBytesPerSec = nil
            sessions[index].peerCount = 0
        }
        updateSleepAssertion()
    }

    /// Сохраняет копию `.torrent`-файла в выбранное пользователем место через `NSSavePanel`.
    @discardableResult
    func exportTorrentFile(sessionID: UUID) -> URL? {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return nil }
        let panel = NSSavePanel()
        panel.title = L10n.t("Save Torrent File")
        panel.prompt = L10n.t("Save")
        panel.nameFieldStringValue = Self.safeTorrentFilename(for: session.displayName)
        panel.canCreateDirectories = true
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return nil }

        do {
            let data = try Data(contentsOf: session.torrentFileURL)
            try data.write(to: destination, options: [.atomic])
            return destination
        } catch {
            lastError = L10n.f("Failed to save .torrent: %@", error.localizedDescription)
            return nil
        }
    }

    /// Показывает сохранённый `.torrent`-файл в Finder.
    func revealTorrentFile(sessionID: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              FileManager.default.fileExists(atPath: session.torrentFileURL.path) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([session.torrentFileURL])
    }

    /// Очищает временные `run`-каталоги (с `aria2.conf`), оставшиеся после аварийного завершения.
    nonisolated static func cleanupStaleRuntimeDirectories(root: URL? = nil) {
        let rootURL = root
            ?? ApplicationPaths.dataDirectory().appendingPathComponent("torrent-shares", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries {
            let runDir = entry.appendingPathComponent("run", isDirectory: true)
            if FileManager.default.fileExists(atPath: runDir.path) {
                try? FileManager.default.removeItem(at: runDir)
            }
        }
    }

    // MARK: - Polling loop

    private func pollLoop(sessionID: UUID, handle: ActiveSeedHandle) async {
        var consecutiveRPCFailures = 0

        while !Task.isCancelled {
            do {
                if let status = try await handle.rpc.torrentStatus(gid: handle.gid) {
                    consecutiveRPCFailures = 0

                    updateSession(sessionID) { item in
                        item.uploadedBytes = max(item.uploadedBytes, status.uploadLength)
                        item.uploadSpeedBytesPerSec = status.uploadSpeed
                        item.peerCount = status.connections
                        if status.isSeeder {
                            item.isSeederConfirmed = true
                        }
                        if item.state == .starting {
                            item.state = .seeding
                        }
                    }

                    if status.isError {
                        let message = status.errorMessage ?? L10n.f("error code %lld", Int64(status.errorCode ?? -1))
                        await finishFromPoll(
                            sessionID: sessionID,
                            handle: handle,
                            finalState: .failed,
                            errorMessage: L10n.f("aria2 reported an error: %@", message)
                        )
                        return
                    }

                    if status.isComplete {
                        let autoStop = sessions.first(where: { $0.id == sessionID })?.autoStopAfterOneCopy ?? false
                        await finishFromPoll(
                            sessionID: sessionID,
                            handle: handle,
                            finalState: autoStop ? .completed : .stopped,
                            errorMessage: nil
                        )
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                consecutiveRPCFailures += 1
                if handle.processState.isFinished {
                    let result = try? await handle.processTask.value
                    let exitCode = result?.exitCode ?? 0
                    let autoStop = sessions.first(where: { $0.id == sessionID })?.autoStopAfterOneCopy ?? false
                    if exitCode == 0 && autoStop {
                        await finishFromPoll(
                            sessionID: sessionID,
                            handle: handle,
                            finalState: .completed,
                            errorMessage: nil
                        )
                    } else if exitCode == 0 {
                        await finishFromPoll(
                            sessionID: sessionID,
                            handle: handle,
                            finalState: .stopped,
                            errorMessage: nil
                        )
                    } else {
                        await finishFromPoll(
                            sessionID: sessionID,
                            handle: handle,
                            finalState: .failed,
                            errorMessage: L10n.f("aria2 exited with code %lld.", Int64(exitCode))
                        )
                    }
                    return
                }
                if consecutiveRPCFailures >= 15 {
                    await finishFromPoll(
                        sessionID: sessionID,
                        handle: handle,
                        finalState: .failed,
                        errorMessage: L10n.t("Lost connection to the local aria2 process.")
                    )
                    return
                }
            }

            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                return
            }
        }
    }

    private func finishFromPoll(
        sessionID: UUID,
        handle: ActiveSeedHandle,
        finalState: TorrentShareState,
        errorMessage: String?
    ) async {
        guard activeHandles[sessionID] === handle, !Task.isCancelled else { return }
        activeHandles.removeValue(forKey: sessionID)
        await Self.stopProcess(
            processTask: handle.processTask,
            rpc: handle.rpc,
            graceful: finalState != .failed
        )
        try? FileManager.default.removeItem(at: handle.runtimeDirectory)

        updateSession(sessionID) { item in
            item.state = finalState
            item.uploadSpeedBytesPerSec = nil
            item.peerCount = 0
            if finalState == .completed, item.uploadedBytes < item.totalSize {
                item.uploadedBytes = item.totalSize
            }
            item.errorMessage = errorMessage
        }
        updateSleepAssertion()
    }

    // MARK: - Helpers

    private func updateSession(_ id: UUID, _ mutate: (inout TorrentShareSessionItem) -> Void) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        var copy = sessions[index]
        mutate(&copy)
        sessions[index] = copy
    }

    private func updateSleepAssertion() {
        if activeSessionsCount > 0 {
            sleepPreventer.acquire()
        } else {
            sleepPreventer.release()
        }
    }

    private static func stopProcess(
        processTask: Task<ProcessResult, Error>,
        rpc: Aria2RPCClient,
        graceful: Bool
    ) async {
        await rpc.shutdown(force: !graceful)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    _ = try? await processTask.value
                } onCancel: {
                    processTask.cancel()
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: graceful ? 3_000_000_000 : 1_000_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
        processTask.cancel()
    }

    static func safeTorrentFilename(for displayName: String) -> String {
        let base = TorrentPathPolicy.safeRootName(displayName).value
        if base.lowercased().hasSuffix(".torrent") {
            return base
        }
        return base + ".torrent"
    }

    nonisolated static func configurationLines(
        endpoint: Aria2RPCEndpoint,
        listenPort: UInt16,
        dhtPort: UInt16,
        dhtFilePath: String?,
        autoStopAfterOneCopy: Bool,
        privacy: TorrentPrivacyModes
    ) -> [String] {
        var lines: [String] = [
            "enable-rpc=true",
            "rpc-listen-all=false",
            "rpc-listen-port=\(endpoint.port)",
            "rpc-secret=\(endpoint.secret)",
            "rpc-allow-origin-all=false",
            "listen-port=\(listenPort)",
            "dht-listen-port=\(dhtPort)",
            "enable-dht=true",
            "enable-dht6=false",
            "enable-peer-exchange=true",
            "dht-entry-point=router.bittorrent.com:6881",
            "bt-enable-lpd=false",
            "follow-torrent=false",
            "allow-overwrite=false",
            "auto-file-renaming=false",
            "file-allocation=none",
            "bt-seed-unverified=true",
            "bt-max-peers=200",
            "console-log-level=warn",
            "quiet=true",
            "show-console-readout=false",
            "summary-interval=0"
        ]
        lines.append(contentsOf: privacy.aria2Options)
        if let dhtFilePath, !dhtFilePath.isEmpty {
            lines.append("dht-file-path=\(dhtFilePath)")
        }
        if autoStopAfterOneCopy {
            // При seed-ratio=1.0 НЕ задаём seed-time=0, иначе aria2 завершится
            // мгновенно (останавливается при выполнении первого из условий).
            lines.append("seed-ratio=1.0")
        } else {
            lines.append("seed-ratio=0.0")
            lines.append("seed-time=525600")
        }
        return lines
    }

    nonisolated static func arguments(
        configurationPath: String,
        torrentPath: String,
        rootDirectory: URL,
        gid: String,
        indexOutMap: [Int: String]
    ) -> [String] {
        var args: [String] = [
            "--conf-path=\(configurationPath)",
            "--stop-with-process=\(getpid())",
            "--dir=\(rootDirectory.path)",
            "--gid=\(gid)",
            "--torrent-file=\(torrentPath)",
            "--check-integrity=false"
        ]
        for index in indexOutMap.keys.sorted() {
            if let relPath = indexOutMap[index] {
                args.append("--index-out=\(index)=\(relPath)")
            }
        }
        return args
    }
}

private final class SeedProcessState: @unchecked Sendable {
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
