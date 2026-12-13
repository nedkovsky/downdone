import CryptoKit
import Foundation

struct ArchiveIndexCacheStats: Sendable, Equatable {
    let totalBytes: Int64
    let itemCount: Int
    let maxBytes: Int64
}

/// Separate 100 MiB LRU disk cache for parsed archive catalogs (Central Directory + virtual tree).
/// Keyed by provider, account, normalized archive path, strong archive version, and encoding.
actor ArchiveIndexCache {
    static let shared = ArchiveIndexCache()

    private struct ManifestEntry: Codable {
        let key: String
        let accountID: String
        let providerID: String
        let archivePath: String
        let versionID: String
        let encoding: String
        var byteCount: Int64
        var lastAccessed: Date
    }

    let rootURL: URL
    let maxBytes: Int64
    private var entries: [String: ManifestEntry] = [:]
    private var loaded = false

    init(
        rootURL: URL? = nil,
        maxBytes: Int64 = ArchiveConstants.maxIndexCacheBytes
    ) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootURL = appSupport
                .appendingPathComponent("DownDone", isDirectory: true)
                .appendingPathComponent("ArchiveIndexCache", isDirectory: true)
        }
        self.maxBytes = maxBytes
    }

    private var manifestURL: URL {
        rootURL.appendingPathComponent("manifest.json", isDirectory: false)
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([ManifestEntry].self, from: data) else {
            return
        }
        for item in decoded {
            let fileURL = rootURL.appendingPathComponent(item.key + ".json", isDirectory: false)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                entries[item.key] = item
            }
        }
    }

    private func persistManifest() {
        let list = Array(entries.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? data.write(to: manifestURL, options: .atomic)
    }

    static func cacheKey(
        providerID: String,
        accountID: String,
        archivePath: String,
        versionID: String,
        encoding: ArchiveFilenameEncoding
    ) -> String {
        let composite = "\(providerID)|\(accountID)|\(archivePath)|\(versionID)|\(encoding.rawValue)"
        let digest = SHA256.hash(data: Data(composite.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func get(
        target: RemoteFileTarget,
        versionToken: RemoteVersionToken,
        encoding: ArchiveFilenameEncoding
    ) -> ArchiveIndex? {
        guard versionToken.isStrong else { return nil }
        ensureLoaded()
        let key = Self.cacheKey(
            providerID: target.providerKey,
            accountID: target.accountKey,
            archivePath: target.normalizedPath,
            versionID: versionToken.value,
            encoding: encoding
        )
        guard var meta = entries[key] else { return nil }
        let fileURL = rootURL.appendingPathComponent(key + ".json", isDirectory: false)
        guard let data = try? Data(contentsOf: fileURL),
              let index = try? JSONDecoder().decode(ArchiveIndex.self, from: data) else {
            entries.removeValue(forKey: key)
            try? FileManager.default.removeItem(at: fileURL)
            persistManifest()
            return nil
        }
        guard index.versionToken.matches(versionToken) else {
            entries.removeValue(forKey: key)
            try? FileManager.default.removeItem(at: fileURL)
            persistManifest()
            return nil
        }
        meta.lastAccessed = Date()
        entries[key] = meta
        persistManifest()
        return index
    }

    func put(
        index: ArchiveIndex,
        target: RemoteFileTarget,
        encoding: ArchiveFilenameEncoding
    ) {
        guard index.versionToken.isStrong else { return }
        ensureLoaded()
        guard let data = try? JSONEncoder().encode(index) else { return }
        let byteCount = Int64(data.count)
        guard byteCount <= maxBytes else { return }

        let key = Self.cacheKey(
            providerID: target.providerKey,
            accountID: target.accountKey,
            archivePath: target.normalizedPath,
            versionID: index.versionToken.value,
            encoding: encoding
        )
        let fileURL = rootURL.appendingPathComponent(key + ".json", isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            entries[key] = ManifestEntry(
                key: key,
                accountID: target.accountKey,
                providerID: target.providerKey,
                archivePath: target.normalizedPath,
                versionID: index.versionToken.value,
                encoding: encoding.rawValue,
                byteCount: byteCount,
                lastAccessed: Date()
            )
            evictIfNeeded()
            persistManifest()
        } catch {
            // Cache write failures are non-fatal
        }
    }

    func invalidate(target: RemoteFileTarget) {
        ensureLoaded()
        let p = target.providerKey
        let a = target.accountKey
        let path = target.normalizedPath
        let doomed = entries.values.filter {
            $0.providerID == p && $0.accountID == a && $0.archivePath == path
        }.map(\.key)
        guard !doomed.isEmpty else { return }
        for key in doomed {
            entries.removeValue(forKey: key)
            let url = rootURL.appendingPathComponent(key + ".json", isDirectory: false)
            try? FileManager.default.removeItem(at: url)
        }
        persistManifest()
    }

    @discardableResult
    func clearAccount(accountID: String) -> Int64 {
        ensureLoaded()
        let doomed = entries.values.filter { $0.accountID == accountID }
        var freed: Int64 = 0
        for item in doomed {
            freed += item.byteCount
            entries.removeValue(forKey: item.key)
            let url = rootURL.appendingPathComponent(item.key + ".json", isDirectory: false)
            try? FileManager.default.removeItem(at: url)
        }
        if freed > 0 {
            persistManifest()
        }
        return freed
    }

    @discardableResult
    func clearAll() -> Int64 {
        ensureLoaded()
        let freed = entries.values.reduce(0) { $0 + $1.byteCount }
        for key in entries.keys {
            let url = rootURL.appendingPathComponent(key + ".json", isDirectory: false)
            try? FileManager.default.removeItem(at: url)
        }
        entries.removeAll()
        persistManifest()
        return freed
    }

    func stats() -> ArchiveIndexCacheStats {
        ensureLoaded()
        let total = entries.values.reduce(0) { $0 + $1.byteCount }
        return ArchiveIndexCacheStats(totalBytes: total, itemCount: entries.count, maxBytes: maxBytes)
    }

    private func evictIfNeeded() {
        var total = entries.values.reduce(0) { $0 + $1.byteCount }
        guard total > maxBytes else { return }
        let sorted = entries.values.sorted { $0.lastAccessed < $1.lastAccessed }
        for item in sorted {
            guard total > maxBytes else { break }
            entries.removeValue(forKey: item.key)
            let url = rootURL.appendingPathComponent(item.key + ".json", isDirectory: false)
            try? FileManager.default.removeItem(at: url)
            total -= item.byteCount
        }
    }
}
