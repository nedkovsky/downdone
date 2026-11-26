import Darwin
import Foundation

/// Приватные сетевые переопределения для одного торрент-задания
/// (хранятся только в `<jobID>/network-overrides.json` с правами 0600,
/// никогда не попадают в `download-history.json`).
struct TorrentNetworkOverrides: Codable, Equatable, Sendable {
    var extraTrackers: [String]
    var extraWebSeeds: [String]

    init(extraTrackers: [String] = [], extraWebSeeds: [String] = []) {
        self.extraTrackers = extraTrackers
        self.extraWebSeeds = extraWebSeeds
    }

    var isEmpty: Bool { extraTrackers.isEmpty && extraWebSeeds.isEmpty }
}

/// Сводка по каталогам торрент-сессий, доступным к очистке или удалённым.
struct TorrentCleanupSummary: Sendable, Equatable {
    let directoryCount: Int
    let totalBytes: Int64

    static let empty = TorrentCleanupSummary(directoryCount: 0, totalBytes: 0)
}

/// Приватное хранилище торрент-сессий:
/// `~/Library/Application Support/DownDone/torrents/<jobID>/`
///   source.torrent         — проверенная копия метаданных (0600);
///   manifest.json          — безопасные параметры задания (0600);
///   network-overrides.json — приватные дополнительные трекеры/web seed (0600);
///   run-<uuid>/            — временный конфиг aria2 и session-файл (удаляются после
///                            завершения процесса; данные торрента здесь не лежат).
///
/// Пользовательский .torrent никогда не изменяется и не удаляется.
struct TorrentSessionStore: Sendable {
    let root: URL

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            self.root = ApplicationPaths.dataDirectory()
                .appendingPathComponent("torrents", isDirectory: true)
        }
    }

    var dhtFileURL: URL {
        root.appendingPathComponent("dht.dat", isDirectory: false)
    }

    var dht6FileURL: URL {
        root.appendingPathComponent("dht6.dat", isDirectory: false)
    }

    func jobDirectory(_ jobID: UUID) -> URL {
        root.appendingPathComponent(jobID.uuidString, isDirectory: true)
    }

    func sourceURL(_ jobID: UUID) -> URL {
        jobDirectory(jobID).appendingPathComponent("source.torrent", isDirectory: false)
    }

    func networkOverridesURL(_ jobID: UUID) -> URL {
        jobDirectory(jobID).appendingPathComponent("network-overrides.json", isDirectory: false)
    }

    func loadSource(_ jobID: UUID) -> Data? {
        try? Data(contentsOf: sourceURL(jobID), options: [.mappedIfSafe])
    }

    func hasSource(_ jobID: UUID) -> Bool {
        let url = sourceURL(jobID)
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return st.st_size > 0
    }

    func saveSource(_ jobID: UUID, data: Data) throws {
        guard data.count <= BencodeParser.maxBytes else {
            throw TorrentParseError.tooLarge
        }
        let directory = jobDirectory(jobID)
        try SecureFiles.ensurePrivateDirectory(directory)
        try SecureFiles.writePrivateAtomic(data, to: sourceURL(jobID))
    }

    func saveManifest(_ jobID: UUID, info: TorrentJobInfo) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(info)
        try SecureFiles.writePrivateAtomic(
            data,
            to: jobDirectory(jobID).appendingPathComponent("manifest.json", isDirectory: false)
        )
    }

    func loadManifest(_ jobID: UUID) -> TorrentJobInfo? {
        let url = jobDirectory(jobID).appendingPathComponent("manifest.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TorrentJobInfo.self, from: data)
    }

    func saveNetworkOverrides(_ jobID: UUID, overrides: TorrentNetworkOverrides) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(overrides)
        try SecureFiles.writePrivateAtomic(data, to: networkOverridesURL(jobID))
    }

    func loadNetworkOverrides(_ jobID: UUID) -> TorrentNetworkOverrides? {
        let url = networkOverridesURL(jobID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TorrentNetworkOverrides.self, from: data)
    }

    func copyNetworkOverrides(from sourceJobID: UUID, to targetJobID: UUID) {
        guard sourceJobID != targetJobID,
              let overrides = loadNetworkOverrides(sourceJobID),
              !overrides.isEmpty else {
            return
        }
        try? saveNetworkOverrides(targetJobID, overrides: overrides)
    }

    /// Безопасно удаляет каталог конкретного задания `<root>/<jobID>`
    /// (только прямой дочерний UUID-каталог внутри `root`, никогда не симлинк).
    @discardableResult
    func removeJobDirectory(_ jobID: UUID) -> Int64 {
        let directory = jobDirectory(jobID)
        guard isSafeDirectJobDirectory(directory, expectedName: jobID.uuidString) else {
            return 0
        }
        let bytes = Self.directorySizeIgnoringSymlinks(at: directory)
        do {
            try FileManager.default.removeItem(at: directory)
            return bytes
        } catch {
            return 0
        }
    }

    func cleanableSummary(
        protectedJobIDs: Set<UUID>,
        olderThanDays: Int? = nil,
        now: Date = Date()
    ) -> TorrentCleanupSummary {
        let eligible = eligibleJobDirectories(
            protectedJobIDs: protectedJobIDs,
            olderThanDays: olderThanDays,
            now: now
        )
        guard !eligible.isEmpty else { return .empty }
        let totalBytes = eligible.reduce(Int64(0)) { $0 + $1.bytes }
        return TorrentCleanupSummary(directoryCount: eligible.count, totalBytes: totalBytes)
    }

    @discardableResult
    func pruneCompletedDirectories(
        protectedJobIDs: Set<UUID>,
        olderThanDays: Int? = nil,
        now: Date = Date()
    ) -> TorrentCleanupSummary {
        let eligible = eligibleJobDirectories(
            protectedJobIDs: protectedJobIDs,
            olderThanDays: olderThanDays,
            now: now
        )
        guard !eligible.isEmpty else { return .empty }
        var removedCount = 0
        var freedBytes: Int64 = 0
        for item in eligible {
            if (try? FileManager.default.removeItem(at: item.url)) != nil {
                removedCount += 1
                freedBytes += item.bytes
            }
        }
        return TorrentCleanupSummary(directoryCount: removedCount, totalBytes: freedBytes)
    }

    private func eligibleJobDirectories(
        protectedJobIDs: Set<UUID>,
        olderThanDays: Int?,
        now: Date
    ) -> [(id: UUID, url: URL, bytes: Int64)] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let cutoff: Date? = if let days = olderThanDays, days > 0 {
            now.addingTimeInterval(-TimeInterval(days) * 86_400)
        } else {
            nil
        }

        var results: [(id: UUID, url: URL, bytes: Int64)] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name == "dht.dat" || name == "dht6.dat" || name.hasPrefix("metadata-") {
                continue
            }
            guard let jobID = UUID(uuidString: name) else {
                continue
            }
            if protectedJobIDs.contains(jobID) {
                continue
            }
            guard isSafeDirectJobDirectory(entry, expectedName: name) else {
                continue
            }
            if let cutoff {
                guard let newest = Self.newestModificationDate(at: entry),
                      newest < cutoff else {
                    continue
                }
            }
            let bytes = Self.directorySizeIgnoringSymlinks(at: entry)
            results.append((id: jobID, url: entry, bytes: bytes))
        }
        return results
    }

    private func isSafeDirectJobDirectory(_ url: URL, expectedName: String) -> Bool {
        let name = url.lastPathComponent
        guard name == expectedName, UUID(uuidString: name) != nil else {
            return false
        }
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedParent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedParent == resolvedRoot else {
            return false
        }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func directorySizeIgnoringSymlinks(at directory: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        var stack: [URL] = [directory]
        while let current = stack.popLast() {
            var st = stat()
            guard lstat(current.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            guard let entries = try? fm.contentsOfDirectory(
                at: current,
                includingPropertiesForKeys: nil,
                options: []
            ) else {
                continue
            }
            for entry in entries {
                var entryStat = stat()
                guard lstat(entry.path, &entryStat) == 0 else { continue }
                let fileType = entryStat.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    continue
                } else if fileType == S_IFDIR {
                    stack.append(entry)
                } else if fileType == S_IFREG {
                    total += Int64(entryStat.st_size)
                }
            }
        }
        return total
    }

    private static func newestModificationDate(at directory: URL) -> Date? {
        let fm = FileManager.default
        var newest: Date?
        var stack: [URL] = [directory]
        while let current = stack.popLast() {
            var st = stat()
            guard lstat(current.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let dirDate = modificationDate(from: st)
            if newest == nil || dirDate > newest! {
                newest = dirDate
            }
            guard let entries = try? fm.contentsOfDirectory(
                at: current,
                includingPropertiesForKeys: nil,
                options: []
            ) else {
                continue
            }
            for entry in entries {
                var entryStat = stat()
                guard lstat(entry.path, &entryStat) == 0 else { continue }
                let fileType = entryStat.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    continue
                }
                let entryDate = modificationDate(from: entryStat)
                if newest == nil || entryDate > newest! {
                    newest = entryDate
                }
                if fileType == S_IFDIR {
                    stack.append(entry)
                }
            }
        }
        return newest
    }

    private static func modificationDate(from st: stat) -> Date {
        let seconds = TimeInterval(st.st_mtimespec.tv_sec)
        let nanos = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: seconds + nanos)
    }

    /// Временный каталог на один запуск aria2. Внутри только конфиг и
    /// session-файл; после завершения удаляется.
    func makeRuntimeDirectory(_ jobID: UUID) throws -> URL {
        let directory = jobDirectory(jobID)
            .appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(directory)
        return directory
    }

    func removeRuntimeDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Удаляет только временные run-каталоги прошлых запусков. Данные
    /// незавершённых торрентов, source.torrent и manifest.json сохраняются.
    static func cleanupStaleRuntimeDirectories(root: URL? = nil) {
        let root = root ?? TorrentSessionStore().root
        guard let jobs = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in jobs where entry.lastPathComponent.hasPrefix("metadata-") {
            try? FileManager.default.removeItem(at: entry)
        }
        for job in jobs where !job.lastPathComponent.hasPrefix("metadata-") {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: job,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for entry in entries where entry.lastPathComponent.hasPrefix("run-") {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
