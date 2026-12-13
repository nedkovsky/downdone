import CryptoKit
import Foundation

struct PreviewCacheStats: Sendable, Equatable {
    let totalBytes: Int64
    let entryCount: Int
    let maxBytes: Int64
}

enum PreviewCacheVariant: String, Codable, Sendable, Equatable {
    case thumbnail
    case screen
    case pdf
}

struct PreviewCachedPayload: Sendable {
    let data: Data
    let width: Int?
    let height: Int?
    let mimeType: String
    let sourceTier: PreviewSourceTier
    let originalSize: Int64?
    let bytesTransferred: Int64
    let pageCount: Int?
}

/// Account-isolated, version-keyed LRU disk cache for Cloud Preview assets.
/// Stores rendered preview payloads under `~/Library/Caches/DownDone/PreviewCache`.
/// Never caches OAuth tokens, authorization headers, or temporary signed URLs.
actor PreviewCache {
    static let shared = PreviewCache()

    private struct CacheEntry: Codable {
        let key: String
        let accountHash: String
        let relativeFilePath: String
        let byteCount: Int64
        var lastAccessedAt: Date
        let width: Int?
        let height: Int?
        let mimeType: String
        let sourceTier: PreviewSourceTier
        let originalSize: Int64?
        let bytesTransferred: Int64
        let pageCount: Int?
    }

    private struct CacheIndex: Codable {
        var version: Int = 1
        var entries: [String: CacheEntry] = [:]
    }

    let rootURL: URL
    let maxBytes: Int64
    private var index: CacheIndex?

    init(
        rootURL: URL? = nil,
        maxBytes: Int64 = PreviewConstants.maxDiskCacheBytes
    ) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootURL = caches
                .appendingPathComponent("DownDone", isDirectory: true)
                .appendingPathComponent("PreviewCache", isDirectory: true)
        }
        self.maxBytes = max(1024, maxBytes)
    }

    // MARK: - Key Derivation

    static func cacheKey(
        providerID: String,
        accountID: String,
        path: String,
        versionID: String,
        variant: PreviewCacheVariant
    ) -> String {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let material = "\(providerID)\0\(accountID)\0\(normalizedPath)\0\(versionID)\0\(variant.rawValue)"
        return sha256Hex(material)
    }

    static func accountHash(for accountID: String) -> String {
        sha256Hex(accountID)
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Operations

    func get(
        providerID: String,
        accountID: String,
        path: String,
        versionID: String,
        variant: PreviewCacheVariant
    ) -> PreviewCachedPayload? {
        var state = loadIndex()
        let key = Self.cacheKey(
            providerID: providerID,
            accountID: accountID,
            path: path,
            versionID: versionID,
            variant: variant
        )
        guard var entry = state.entries[key] else {
            return nil
        }

        let fileURL = rootURL.appendingPathComponent(entry.relativeFilePath)
        guard let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
              Int64(data.count) == entry.byteCount else {
            state.entries.removeValue(forKey: key)
            try? FileManager.default.removeItem(at: fileURL)
            persistIndex(state)
            return nil
        }

        entry.lastAccessedAt = Date()
        state.entries[key] = entry
        persistIndex(state)

        return PreviewCachedPayload(
            data: data,
            width: entry.width,
            height: entry.height,
            mimeType: entry.mimeType,
            sourceTier: entry.sourceTier,
            originalSize: entry.originalSize,
            bytesTransferred: entry.bytesTransferred,
            pageCount: entry.pageCount
        )
    }

    func put(
        data: Data,
        providerID: String,
        accountID: String,
        path: String,
        versionID: String,
        variant: PreviewCacheVariant,
        width: Int? = nil,
        height: Int? = nil,
        mimeType: String,
        sourceTier: PreviewSourceTier,
        originalSize: Int64? = nil,
        bytesTransferred: Int64 = 0,
        pageCount: Int? = nil
    ) {
        let byteCount = Int64(data.count)
        guard byteCount > 0, byteCount <= maxBytes else { return }

        ensureRootDirectory()
        var state = loadIndex()

        let key = Self.cacheKey(
            providerID: providerID,
            accountID: accountID,
            path: path,
            versionID: versionID,
            variant: variant
        )
        let accHash = Self.accountHash(for: accountID)
        let accountDir = rootURL.appendingPathComponent(accHash, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: accountDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let relativePath = "\(accHash)/\(key).bin"
        let fileURL = rootURL.appendingPathComponent(relativePath)

        do {
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            return
        }

        state.entries[key] = CacheEntry(
            key: key,
            accountHash: accHash,
            relativeFilePath: relativePath,
            byteCount: byteCount,
            lastAccessedAt: Date(),
            width: width,
            height: height,
            mimeType: mimeType,
            sourceTier: sourceTier,
            originalSize: originalSize,
            bytesTransferred: bytesTransferred,
            pageCount: pageCount
        )

        evictIfNeeded(&state)
        persistIndex(state)
    }

    func stats() -> PreviewCacheStats {
        var state = loadIndex()
        let cleaned = pruneMissingFiles(&state)
        if cleaned {
            persistIndex(state)
        }
        let total = state.entries.values.reduce(into: Int64(0)) { $0 += $1.byteCount }
        return PreviewCacheStats(
            totalBytes: total,
            entryCount: state.entries.count,
            maxBytes: maxBytes
        )
    }

    @discardableResult
    func clearAccount(accountID: String) -> Int64 {
        var state = loadIndex()
        let accHash = Self.accountHash(for: accountID)
        var freed: Int64 = 0

        let keysToRemove = state.entries.compactMap { key, entry in
            entry.accountHash == accHash ? key : nil
        }
        for key in keysToRemove {
            if let removed = state.entries.removeValue(forKey: key) {
                freed += removed.byteCount
                let fileURL = rootURL.appendingPathComponent(removed.relativeFilePath)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }

        let accountDir = rootURL.appendingPathComponent(accHash, isDirectory: true)
        try? FileManager.default.removeItem(at: accountDir)
        persistIndex(state)
        return freed
    }

    @discardableResult
    func clearAll() -> Int64 {
        let state = loadIndex()
        let freed = state.entries.values.reduce(into: Int64(0)) { $0 += $1.byteCount }

        if FileManager.default.fileExists(atPath: rootURL.path) {
            if let children = try? FileManager.default.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: nil
            ) {
                for child in children {
                    try? FileManager.default.removeItem(at: child)
                }
            }
        }

        let empty = CacheIndex()
        persistIndex(empty)
        return freed
    }

    // MARK: - Private Helpers

    private var indexURL: URL {
        rootURL.appendingPathComponent("index.json")
    }

    private func ensureRootDirectory() {
        try? FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private func loadIndex() -> CacheIndex {
        if let index {
            return index
        }
        ensureRootDirectory()
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(CacheIndex.self, from: data) else {
            let empty = CacheIndex()
            self.index = empty
            return empty
        }
        self.index = decoded
        return decoded
    }

    private func persistIndex(_ newState: CacheIndex) {
        self.index = newState
        ensureRootDirectory()
        guard let data = try? JSONEncoder().encode(newState) else { return }
        try? data.write(to: indexURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
    }

    private func evictIfNeeded(_ state: inout CacheIndex) {
        var total = state.entries.values.reduce(into: Int64(0)) { $0 += $1.byteCount }
        guard total > maxBytes else { return }

        let ordered = state.entries.values.sorted { $0.lastAccessedAt < $1.lastAccessedAt }
        for candidate in ordered {
            guard total > maxBytes else { break }
            state.entries.removeValue(forKey: candidate.key)
            let fileURL = rootURL.appendingPathComponent(candidate.relativeFilePath)
            try? FileManager.default.removeItem(at: fileURL)
            total -= candidate.byteCount
        }
    }

    private func pruneMissingFiles(_ state: inout CacheIndex) -> Bool {
        var changed = false
        let fileManager = FileManager.default
        for (key, entry) in state.entries {
            let fileURL = rootURL.appendingPathComponent(entry.relativeFilePath)
            if !fileManager.fileExists(atPath: fileURL.path) {
                state.entries.removeValue(forKey: key)
                changed = true
            }
        }
        return changed
    }
}
