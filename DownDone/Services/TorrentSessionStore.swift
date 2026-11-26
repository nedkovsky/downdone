import Foundation

/// Приватное хранилище торрент-сессий:
/// `~/Library/Application Support/DownDone/torrents/<jobID>/`
///   source.torrent — проверенная копия метаданных (0600);
///   manifest.json  — безопасные параметры задания (0600);
///   run-<uuid>/    — временный конфиг aria2 и session-файл (удаляются после
///                    завершения процесса; данные торрента здесь не лежат).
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

    func jobDirectory(_ jobID: UUID) -> URL {
        root.appendingPathComponent(jobID.uuidString, isDirectory: true)
    }

    func sourceURL(_ jobID: UUID) -> URL {
        jobDirectory(jobID).appendingPathComponent("source.torrent", isDirectory: false)
    }

    func loadSource(_ jobID: UUID) -> Data? {
        try? Data(contentsOf: sourceURL(jobID), options: [.mappedIfSafe])
    }

    func hasSource(_ jobID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: sourceURL(jobID).path)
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
