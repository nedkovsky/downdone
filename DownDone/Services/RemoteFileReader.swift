import Darwin
import Foundation

/// Protocol abstracting account access for RemoteFileReader so standalone
/// unit tests can inject mock HTTP/local/cloud transports without GUI dependencies.
@MainActor
protocol RemoteAccountServiceProvider: AnyObject, Sendable {
    func resolveRcloneService(accountID: String, forceRefreshIfVersion: UInt64?) async throws -> (service: RcloneService, leaseVersion: UInt64?)
    func resolveOAuthAccessToken(accountID: String) async -> (token: String, providerID: ProviderID)?
}

private struct RemoteCapabilityEntry: Sendable {
    let rangeSupport: RangeSupportState
    let tailReadSupported: Bool
    let efficiencyVerified: Bool
    let reason: String?
    let recordedAt: Date
}

/// Caches verified range capabilities per provider/account/host scope and invalidates
/// immediately whenever a server contradicts its advertised behavior.
actor RemoteCapabilityCache {
    static let shared = RemoteCapabilityCache()

    private let ttl: TimeInterval = 15 * 60
    private var entries: [String: RemoteCapabilityEntry] = [:]

    func get(key: String, now: Date = Date()) -> (rangeSupport: RangeSupportState, tailReadSupported: Bool, efficiencyVerified: Bool, reason: String?)? {
        guard let entry = entries[key] else { return nil }
        if now.timeIntervalSince(entry.recordedAt) > ttl {
            entries.removeValue(forKey: key)
            return nil
        }
        return (entry.rangeSupport, entry.tailReadSupported, entry.efficiencyVerified, entry.reason)
    }

    func set(
        key: String,
        rangeSupport: RangeSupportState,
        tailReadSupported: Bool,
        efficiencyVerified: Bool,
        reason: String?,
        now: Date = Date()
    ) {
        entries[key] = RemoteCapabilityEntry(
            rangeSupport: rangeSupport,
            tailReadSupported: tailReadSupported,
            efficiencyVerified: efficiencyVerified,
            reason: reason,
            recordedAt: now
        )
    }

    func invalidate(key: String) {
        entries.removeValue(forKey: key)
    }

    func clearAll() {
        entries.removeAll()
    }
}

/// Enforces URL policy on every HTTP redirect hop and strips Authorization when
/// redirecting to a different origin.
private final class SafeHTTPRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowLoopback: Bool

    init(allowLoopback: Bool) {
        self.allowLoopback = allowLoopback
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url else {
            completionHandler(nil)
            return
        }
        do {
            try HTTPURLPolicy.validate(nextURL, allowLoopbackForTesting: allowLoopback)
        } catch {
            completionHandler(nil)
            return
        }

        var sanitized = request
        if let originalURL = task.originalRequest?.url,
           originalURL.host?.lowercased() != nextURL.host?.lowercased()
            || originalURL.scheme?.lowercased() != nextURL.scheme?.lowercased()
            || originalURL.port != nextURL.port {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }
}

struct ParsedContentRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
    let total: Int64?

    var expectedLength: Int64 {
        end - start + 1
    }
}

/// Reusable reader for remote, cloud, iCloud, local, and HTTP files.
/// Designed for both Cloud Preview (Stage 4) and partial ZIP/ZIP64 extraction (Stage 5).
/// Enforces byte-transfer caps, aborts if HTTP servers ignore Range and stream a large body,
/// verifies strong version tokens, and avoids triggering implicit iCloud eviction downloads.
final class RemoteFileReader: @unchecked Sendable {
    private let accountProvider: (any RemoteAccountServiceProvider)?
    private let session: URLSession
    private let capabilityCache: RemoteCapabilityCache

    init(
        accountProvider: (any RemoteAccountServiceProvider)? = nil,
        session: URLSession? = nil,
        capabilityCache: RemoteCapabilityCache = .shared
    ) {
        self.accountProvider = accountProvider
        self.capabilityCache = capabilityCache
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            config.httpCookieStorage = nil
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 120
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: - Stat & Capability Probing

    func stat(_ target: RemoteFileTarget) async throws -> RemoteFileMetadata {
        try Task.checkCancellation()
        switch target {
        case .local(let url, _, let knownSize, let knownModified):
            return try statLocalOrICloud(
                url: url,
                isICloud: false,
                knownSize: knownSize,
                knownModified: knownModified
            )

        case .iCloud(_, let rootURL, let relativePath, let knownSize, let knownModified):
            let root = try ICloudFolder.root(rootURL)
            let resolved = try ICloudFolder.resolve(relativePath, in: root)
            return try statLocalOrICloud(
                url: resolved,
                isICloud: true,
                knownSize: knownSize,
                knownModified: knownModified
            )

        case .cloud(let accountID, let providerID, let remoteName, let path, let itemID, let knownSize, let knownModified):
            return try await statCloud(
                target: target,
                accountID: accountID,
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                fallbackItemID: itemID,
                knownSize: knownSize,
                knownModified: knownModified
            )

        case .http(let url, _, let headers, let allowLoopback):
            return try await statHTTP(
                target: target,
                url: url,
                headers: headers,
                allowLoopback: allowLoopback
            )
        }
    }

    /// Explicitly verifies whether a source supports selective partial reads (exact size,
    /// confirmed HTTP 206 / random access, tail read, verified efficiency, and strong versioning).
    /// Never downloads the full archive when selective access cannot be confirmed.
    func probeArchiveCapabilities(_ target: RemoteFileTarget) async throws -> RemoteFileMetadata {
        try Task.checkCancellation()
        let meta = try await stat(target)
        let cacheKey = Self.capabilityKey(for: target)

        switch target {
        case .local:
            return meta

        case .iCloud:
            return meta

        case .http:
            if meta.capabilities.supportsSelectiveArchiveRead {
                return meta
            }
            guard let totalSize = meta.size, totalSize > 0 else {
                return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: L10n.t("Exact archive size is unknown."))
            }
            guard meta.versionToken.isStrong else {
                return withCapabilityReason(meta, rangeSupport: meta.rangeSupport, tailReadSupported: false, efficiencyVerified: false, reason: L10n.t("This source does not provide a strong file version identifier."))
            }
            if meta.rangeSupport == .unsupported {
                return meta
            }
            if let cached = await capabilityCache.get(key: cacheKey), cached.rangeSupport == .unsupported {
                return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: cached.reason)
            }

            let probeOffset = max(Int64(0), totalSize - 1)
            do {
                let probe = try await readRange(
                    target,
                    offset: probeOffset,
                    length: 1,
                    maxBytes: 4096,
                    allowEvictedPlaceholderRead: false,
                    expectedVersion: meta.versionToken,
                    expectedTotalSize: totalSize,
                    requireExactPartial: true
                )
                guard probe.data.count == 1 else {
                    await capabilityCache.set(
                        key: cacheKey,
                        rangeSupport: .unsupported,
                        tailReadSupported: false,
                        efficiencyVerified: false,
                        reason: L10n.t("The server returned an unexpected tail byte count.")
                    )
                    return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: L10n.t("The server returned an unexpected tail byte count."))
                }
                await capabilityCache.set(
                    key: cacheKey,
                    rangeSupport: .confirmed,
                    tailReadSupported: true,
                    efficiencyVerified: true,
                    reason: nil
                )
                return RemoteFileMetadata(
                    size: totalSize,
                    supportsRange: true,
                    versionID: meta.versionID,
                    supportsProviderThumbnail: false,
                    isEvictedPlaceholder: false,
                    providerFileID: meta.providerFileID,
                    mimeType: meta.mimeType,
                    modified: meta.modified,
                    rangeSupport: .confirmed,
                    versionToken: meta.versionToken,
                    tailReadSupported: true,
                    efficiencyVerified: true,
                    capabilityReason: nil
                )
            } catch let error as PreviewError {
                await capabilityCache.set(
                    key: cacheKey,
                    rangeSupport: .unsupported,
                    tailReadSupported: false,
                    efficiencyVerified: false,
                    reason: error.localizedDescription
                )
                return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: error.localizedDescription)
            }

        case .cloud(let accountID, let providerID, _, _, _, _, _):
            guard let totalSize = meta.size, totalSize > 0 else {
                return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: L10n.t("Exact archive size is unknown."))
            }
            guard meta.versionToken.isStrong else {
                return withCapabilityReason(meta, rangeSupport: meta.rangeSupport, tailReadSupported: false, efficiencyVerified: false, reason: L10n.t("This storage does not provide a strong file version identifier."))
            }
            // Direct OAuth REST transports support verified HTTP 206 byte ranges.
            // Generic/system rclone remotes cannot guarantee upstream byte-level traffic
            // fidelity without a verified direct transport, so selective extraction stays disabled.
            guard let accountProvider,
                  let auth = await accountProvider.resolveOAuthAccessToken(accountID: accountID),
                  Self.supportsDirectRangeAPI(providerID: providerID),
                  auth.providerID == providerID else {
                return withCapabilityReason(
                    meta,
                    rangeSupport: .unknown,
                    tailReadSupported: false,
                    efficiencyVerified: false,
                    reason: L10n.t("Selective archive reads are not confirmed for this rclone connection.")
                )
            }

            if let cached = await capabilityCache.get(key: cacheKey) {
                if cached.rangeSupport == .unsupported {
                    return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: cached.reason)
                }
                if cached.rangeSupport == .confirmed && cached.efficiencyVerified && cached.tailReadSupported {
                    return withCapabilityReason(meta, rangeSupport: .confirmed, tailReadSupported: true, efficiencyVerified: true, reason: nil)
                }
            }

            let probeOffset = max(Int64(0), totalSize - 1)
            do {
                let probe = try await readRange(
                    target,
                    offset: probeOffset,
                    length: 1,
                    maxBytes: 4096,
                    allowEvictedPlaceholderRead: false,
                    expectedVersion: meta.versionToken,
                    expectedTotalSize: totalSize,
                    requireExactPartial: true
                )
                guard probe.data.count == 1 else {
                    await capabilityCache.set(
                        key: cacheKey,
                        rangeSupport: .unsupported,
                        tailReadSupported: false,
                        efficiencyVerified: false,
                        reason: L10n.t("Partial read verification returned unexpected data.")
                    )
                    return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: L10n.t("Partial read verification returned unexpected data."))
                }
                await capabilityCache.set(
                    key: cacheKey,
                    rangeSupport: .confirmed,
                    tailReadSupported: true,
                    efficiencyVerified: true,
                    reason: nil
                )
                return withCapabilityReason(meta, rangeSupport: .confirmed, tailReadSupported: true, efficiencyVerified: true, reason: nil)
            } catch let error as PreviewError {
                if case .versionMismatch = error {
                    throw error
                }
                await capabilityCache.set(
                    key: cacheKey,
                    rangeSupport: .unsupported,
                    tailReadSupported: false,
                    efficiencyVerified: false,
                    reason: error.localizedDescription
                )
                return withCapabilityReason(meta, rangeSupport: .unsupported, tailReadSupported: false, efficiencyVerified: false, reason: error.localizedDescription)
            }
        }
    }

    // MARK: - Read Range

    func readRange(
        _ target: RemoteFileTarget,
        offset: Int64,
        length: Int,
        maxBytes: Int,
        allowEvictedPlaceholderRead: Bool = false,
        expectedVersion: RemoteVersionToken? = nil,
        expectedTotalSize: Int64? = nil,
        requireExactPartial: Bool = false
    ) async throws -> RemoteReadResult {
        try Task.checkCancellation()
        guard offset >= 0, length > 0, length <= maxBytes else {
            throw PreviewError.readLimitExceeded(Int64(maxBytes))
        }

        switch target {
        case .local(let url, _, let knownSize, let knownModified):
            let meta = try statLocalOrICloud(url: url, isICloud: false, knownSize: knownSize, knownModified: knownModified)
            try await validateVersionIfExpected(expectedVersion, actual: meta.versionToken, expectedTotalSize: expectedTotalSize, actualTotalSize: meta.size, capabilityKey: Self.capabilityKey(for: target))
            let data = try readLocalPOSIXRange(url: url, offset: offset, length: length)
            return RemoteReadResult(
                data: data,
                range: data.isEmpty ? nil : offset...(offset + Int64(max(0, data.count - 1))),
                bytesTransferred: Int64(data.count),
                totalSize: meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .iCloud(_, let rootURL, let relativePath, let knownSize, let knownModified):
            let root = try ICloudFolder.root(rootURL)
            let url = try ICloudFolder.resolve(relativePath, in: root)
            let meta = try statLocalOrICloud(url: url, isICloud: true, knownSize: knownSize, knownModified: knownModified)
            if meta.isEvictedPlaceholder && !allowEvictedPlaceholderRead {
                throw PreviewError.evictedPlaceholder(size: meta.size)
            }
            try await validateVersionIfExpected(expectedVersion, actual: meta.versionToken, expectedTotalSize: expectedTotalSize, actualTotalSize: meta.size, capabilityKey: Self.capabilityKey(for: target))
            let data = try readLocalPOSIXRange(url: url, offset: offset, length: length)
            return RemoteReadResult(
                data: data,
                range: data.isEmpty ? nil : offset...(offset + Int64(max(0, data.count - 1))),
                bytesTransferred: Int64(data.count),
                totalSize: meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .cloud(let accountID, let providerID, let remoteName, let path, let itemID, let knownSize, let knownModified):
            let capabilityKey = Self.capabilityKey(for: target)
            if let accountProvider,
               Self.supportsDirectRangeAPI(providerID: providerID),
               let auth = await accountProvider.resolveOAuthAccessToken(accountID: accountID),
               auth.providerID == providerID {
                do {
                    return try await readCloudDirectRange(
                        target: target,
                        accountID: accountID,
                        providerID: providerID,
                        remoteName: remoteName,
                        path: path,
                        itemID: itemID,
                        token: auth.token,
                        offset: offset,
                        length: length,
                        maxBytes: maxBytes,
                        expectedVersion: expectedVersion,
                        expectedTotalSize: expectedTotalSize,
                        requireExactPartial: requireExactPartial,
                        capabilityKey: capabilityKey
                    )
                } catch let error as PreviewError {
                    switch error {
                    case .versionMismatch, .rangeIgnoredFullResponse, .invalidContentRange, .truncatedResponse, .authorizationRequired, .cancelled:
                        throw error
                    default:
                        if requireExactPartial {
                            throw error
                        }
                    }
                }
            }

            if requireExactPartial {
                throw PreviewError.rangeUnsupported(L10n.t("This storage does not support verified partial reads."))
            }

            let meta = try await statCloud(
                target: target,
                accountID: accountID,
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                fallbackItemID: itemID,
                knownSize: knownSize,
                knownModified: knownModified
            )
            try await validateVersionIfExpected(expectedVersion, actual: meta.versionToken, expectedTotalSize: expectedTotalSize, actualTotalSize: meta.size, capabilityKey: capabilityKey)

            let backendType = Self.rcloneBackendType(for: providerID)
            let remote = RemoteConnection(name: remoteName, type: backendType)
            let data = try await withRcloneService(accountID: accountID) { service in
                try await service.readRange(
                    remote: remote,
                    path: path,
                    offset: offset,
                    length: length,
                    maxBytes: maxBytes
                )
            }
            let endOffset = offset + Int64(max(0, data.count - 1))
            return RemoteReadResult(
                data: data,
                range: data.isEmpty ? nil : offset...endOffset,
                bytesTransferred: Int64(data.count),
                totalSize: meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .http(let url, _, let headers, let allowLoopback):
            return try await readHTTPRange(
                capabilityKey: Self.capabilityKey(for: target),
                url: url,
                headers: headers,
                offset: offset,
                length: length,
                maxBytes: maxBytes,
                allowLoopback: allowLoopback,
                expectedVersion: expectedVersion,
                expectedTotalSize: expectedTotalSize,
                requireExactPartial: requireExactPartial,
                sendAuthHeaderOnlyOnSameOrigin: false
            )
        }
    }

    // MARK: - Read Full

    func readFull(
        _ target: RemoteFileTarget,
        maxBytes: Int64,
        knownMetadata: RemoteFileMetadata? = nil,
        allowEvictedPlaceholderRead: Bool = false
    ) async throws -> RemoteReadResult {
        try Task.checkCancellation()
        let meta: RemoteFileMetadata
        if let knownMetadata {
            meta = knownMetadata
        } else {
            meta = try await stat(target)
        }

        if let size = meta.size, size > maxBytes {
            throw PreviewError.fileTooLarge(size: size, limit: maxBytes)
        }
        guard let boundedCap = Int(exactly: maxBytes) else {
            throw PreviewError.readLimitExceeded(maxBytes)
        }

        switch target {
        case .local(let url, _, _, _):
            let data = try readLocalPOSIXFull(url: url, maxBytes: boundedCap)
            return RemoteReadResult(
                data: data,
                range: nil,
                bytesTransferred: Int64(data.count),
                totalSize: meta.size ?? Int64(data.count),
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .iCloud(_, let rootURL, let relativePath, _, _):
            let root = try ICloudFolder.root(rootURL)
            let url = try ICloudFolder.resolve(relativePath, in: root)
            if meta.isEvictedPlaceholder && !allowEvictedPlaceholderRead {
                throw PreviewError.evictedPlaceholder(size: meta.size)
            }
            let data = try readLocalPOSIXFull(url: url, maxBytes: boundedCap)
            return RemoteReadResult(
                data: data,
                range: nil,
                bytesTransferred: Int64(data.count),
                totalSize: meta.size ?? Int64(data.count),
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .cloud(let accountID, let providerID, let remoteName, let path, _, _, _):
            let backendType = Self.rcloneBackendType(for: providerID)
            let remote = RemoteConnection(name: remoteName, type: backendType)
            let data = try await withRcloneService(accountID: accountID) { service in
                try await service.readFull(
                    remote: remote,
                    path: path,
                    maxBytes: boundedCap
                )
            }
            return RemoteReadResult(
                data: data,
                range: nil,
                bytesTransferred: Int64(data.count),
                totalSize: meta.size ?? Int64(data.count),
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .http(let url, _, let headers, let allowLoopback):
            return try await readHTTPFull(
                url: url,
                headers: headers,
                maxBytes: maxBytes,
                versionToken: meta.versionToken,
                allowLoopback: allowLoopback
            )
        }
    }

    // MARK: - Provider Thumbnails (Tier 1)

    func fetchProviderThumbnail(
        _ target: RemoteFileTarget,
        metadata: RemoteFileMetadata? = nil,
        maxDimension: Int = PreviewConstants.maxPreviewDimension
    ) async -> Data? {
        guard case .cloud(let accountID, let providerID, _, let path, let itemID, _, _) = target,
              target.supportsProviderThumbnail,
              let accountProvider,
              let auth = await accountProvider.resolveOAuthAccessToken(accountID: accountID) else {
            return nil
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedPath.isEmpty else { return nil }

        let data: Data?
        switch providerID {
        case .yandexDisk:
            data = await fetchYandexThumbnail(path: normalizedPath, token: auth.token, maxDimension: maxDimension)
        case .googleDrive:
            let fileID = metadata?.providerFileID ?? itemID
            data = await fetchGoogleDriveThumbnail(fileID: fileID, token: auth.token, maxDimension: maxDimension)
        case .dropbox:
            data = await fetchDropboxThumbnail(path: normalizedPath, token: auth.token, maxDimension: maxDimension)
        case .oneDrive:
            data = await fetchOneDriveThumbnail(path: normalizedPath, token: auth.token)
        default:
            data = nil
        }

        guard let data,
              !data.isEmpty,
              data.count <= PreviewConstants.maxProviderThumbnailBytes,
              let sniffed = PreviewFormat.sniff(data: data),
              sniffed.kind == .image else {
            return nil
        }
        return data
    }

    // MARK: - Validation Helpers

    private static func capabilityKey(for target: RemoteFileTarget) -> String {
        switch target {
        case .cloud(let accountID, let providerID, let remoteName, _, _, _, _):
            return "cloud:\(providerID.rawValue):\(accountID):\(remoteName)"
        case .iCloud(let accountID, _, _, _, _):
            return "icloud:\(accountID)"
        case .local(let url, let accountID, _, _):
            return "local:\(accountID):\(url.standardizedFileURL.path)"
        case .http(let url, let accountID, _, _):
            let host = url.host?.lowercased() ?? "unknown"
            let port = url.port.map { ":\($0)" } ?? ""
            return "http:\(accountID):\(url.scheme?.lowercased() ?? "https")://\(host)\(port)"
        }
    }

    private static func supportsDirectRangeAPI(providerID: ProviderID) -> Bool {
        switch providerID {
        case .googleDrive, .yandexDisk, .dropbox, .oneDrive:
            return true
        default:
            return false
        }
    }

    private func validateVersionIfExpected(
        _ expected: RemoteVersionToken?,
        actual: RemoteVersionToken,
        expectedTotalSize: Int64?,
        actualTotalSize: Int64?,
        capabilityKey: String
    ) async throws {
        if let expected {
            if !expected.matches(actual) {
                await capabilityCache.invalidate(key: capabilityKey)
                throw PreviewError.versionMismatch(expected: expected.value, actual: actual.value)
            }
        }
        if let expectedTotalSize, let actualTotalSize, expectedTotalSize != actualTotalSize {
            await capabilityCache.invalidate(key: capabilityKey)
            throw PreviewError.versionMismatch(expected: "size=\(expectedTotalSize)", actual: "size=\(actualTotalSize)")
        }
    }

    private func withCapabilityReason(
        _ meta: RemoteFileMetadata,
        rangeSupport: RangeSupportState,
        tailReadSupported: Bool,
        efficiencyVerified: Bool,
        reason: String?
    ) -> RemoteFileMetadata {
        RemoteFileMetadata(
            size: meta.size,
            supportsRange: rangeSupport == .confirmed,
            versionID: meta.versionID,
            supportsProviderThumbnail: meta.supportsProviderThumbnail,
            isEvictedPlaceholder: meta.isEvictedPlaceholder,
            providerFileID: meta.providerFileID,
            mimeType: meta.mimeType,
            modified: meta.modified,
            rangeSupport: rangeSupport,
            versionToken: meta.versionToken,
            tailReadSupported: tailReadSupported,
            efficiencyVerified: efficiencyVerified,
            capabilityReason: reason
        )
    }

    // MARK: - Local / iCloud Implementation

    private func statLocalOrICloud(
        url: URL,
        isICloud: Bool,
        knownSize: Int64?,
        knownModified: Date?
    ) throws -> RemoteFileMetadata {
        let _ = try SecureFiles.canonicalPath(url.path)
        var lst = Darwin.stat()
        guard lstat(url.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Selected item is not a regular file."))
        }

        var freshURL = URL(fileURLWithPath: url.path)
        freshURL.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .ubiquitousItemDownloadingStatusKey
        ]
        let values = try freshURL.resourceValues(forKeys: keys)
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Selected item is not a regular file."))
        }

        let size = Int64(lst.st_size)
        let modSec = Int64(lst.st_mtimespec.tv_sec)
        let modNsec = Int64(lst.st_mtimespec.tv_nsec)
        let modified = values.contentModificationDate
            ?? Date(timeIntervalSince1970: TimeInterval(modSec) + TimeInterval(modNsec) / 1_000_000_000)
        let isEvicted: Bool
        if isICloud, let status = values.ubiquitousItemDownloadingStatus {
            isEvicted = (status == .notDownloaded)
        } else {
            isEvicted = false
        }

        let versionString = "m=\(modSec).\(modNsec);s=\(size);i=\(lst.st_ino)"
        let versionToken = RemoteVersionToken.localInodeMtime(versionString)
        let effectiveRange: RangeSupportState = isEvicted ? .unsupported : .confirmed
        let effectiveReason = isEvicted
            ? L10n.t("This iCloud Drive file is stored only in the cloud and requires download first.")
            : nil

        return RemoteFileMetadata(
            size: size > 0 || knownSize == nil ? size : knownSize,
            supportsRange: effectiveRange == .confirmed,
            versionID: versionString,
            supportsProviderThumbnail: false,
            isEvictedPlaceholder: isEvicted,
            providerFileID: nil,
            mimeType: nil,
            modified: modified,
            rangeSupport: effectiveRange,
            versionToken: versionToken,
            tailReadSupported: !isEvicted,
            efficiencyVerified: !isEvicted,
            capabilityReason: effectiveReason
        )
    }

    private func readLocalPOSIXRange(url: URL, offset: Int64, length: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw PreviewError.offlineOrUnavailable(String(cString: strerror(errno)))
        }
        defer { close(fd) }

        var st = Darwin.stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Selected item is not a regular file."))
        }

        guard offset < st.st_size else {
            return Data()
        }
        let available = min(Int64(length), max(0, st.st_size - offset))
        let targetCount = Int(available)
        guard targetCount > 0 else { return Data() }

        var buffer = Data(count: targetCount)
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return pread(fd, base, targetCount, off_t(offset))
        }
        guard bytesRead >= 0 else {
            throw PreviewError.offlineOrUnavailable(String(cString: strerror(errno)))
        }
        if bytesRead < targetCount {
            buffer.removeSubrange(bytesRead..<targetCount)
        }
        return buffer
    }

    private func readLocalPOSIXFull(url: URL, maxBytes: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw PreviewError.offlineOrUnavailable(String(cString: strerror(errno)))
        }
        defer { close(fd) }

        var st = Darwin.stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Selected item is not a regular file."))
        }
        if st.st_size > Int64(maxBytes) {
            throw PreviewError.fileTooLarge(size: st.st_size, limit: Int64(maxBytes))
        }

        let targetCount = Int(st.st_size)
        guard targetCount > 0 else { return Data() }
        var buffer = Data(count: targetCount)
        var totalRead = 0
        while totalRead < targetCount {
            let chunk = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress?.advanced(by: totalRead) else { return -1 }
                return pread(fd, base, targetCount - totalRead, off_t(totalRead))
            }
            if chunk < 0 {
                throw PreviewError.offlineOrUnavailable(String(cString: strerror(errno)))
            }
            if chunk == 0 { break }
            totalRead += chunk
        }
        if totalRead < targetCount {
            buffer.removeSubrange(totalRead..<targetCount)
        }
        return buffer
    }

    // MARK: - Cloud (Direct OAuth API + rclone) Implementation

    private func statCloud(
        target: RemoteFileTarget,
        accountID: String,
        providerID: ProviderID,
        remoteName: String,
        path: String,
        fallbackItemID: String?,
        knownSize: Int64?,
        knownModified: Date?
    ) async throws -> RemoteFileMetadata {
        let cacheKey = Self.capabilityKey(for: target)

        if let accountProvider,
           Self.supportsDirectRangeAPI(providerID: providerID),
           let auth = await accountProvider.resolveOAuthAccessToken(accountID: accountID),
           auth.providerID == providerID {
            if let direct = try? await statCloudDirectAPI(
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                itemID: fallbackItemID,
                token: auth.token,
                accountID: accountID,
                cacheKey: cacheKey
            ) {
                return direct
            }
        }

        let backendType = Self.rcloneBackendType(for: providerID)
        let remote = RemoteConnection(name: remoteName, type: backendType)
        do {
            let statMeta = try await withRcloneService(accountID: accountID) { service in
                try await service.statFile(remote: remote, path: path)
            }
            let versionToken = RemoteVersionToken.fromRcloneMetadata(
                hashes: statMeta.hashes,
                id: statMeta.id,
                modified: statMeta.modified,
                size: statMeta.size
            )
            // Generic rclone transports never assume supportsRange == true by default.
            let cached = await capabilityCache.get(key: cacheKey)
            let rangeState = cached?.rangeSupport ?? .unknown
            let efficiency = cached?.efficiencyVerified ?? false
            let tailSupported = cached?.tailReadSupported ?? false
            return RemoteFileMetadata(
                size: statMeta.size ?? knownSize,
                supportsRange: rangeState == .confirmed,
                versionID: versionToken.value,
                supportsProviderThumbnail: providerID.supportsThumbnailLookup,
                isEvictedPlaceholder: false,
                providerFileID: statMeta.id ?? fallbackItemID,
                mimeType: statMeta.mimeType,
                modified: statMeta.modified ?? knownModified,
                rangeSupport: rangeState,
                versionToken: versionToken,
                tailReadSupported: tailSupported,
                efficiencyVerified: efficiency,
                capabilityReason: cached?.reason
            )
        } catch let error as RcloneError where error.isAuthorizationFailure {
            throw PreviewError.authorizationRequired(error.localizedDescription)
        } catch is CancellationError {
            throw PreviewError.cancelled
        } catch {
            if knownSize == nil && knownModified == nil {
                throw PreviewError.offlineOrUnavailable(error.localizedDescription)
            }
            var parts: [String] = []
            if let knownModified {
                parts.append("m=\(Int64(knownModified.timeIntervalSince1970 * 1000))")
            }
            if let knownSize {
                parts.append("s=\(knownSize)")
            }
            let fallbackVersion = parts.isEmpty ? "cloud" : parts.joined(separator: ";")
            return RemoteFileMetadata(
                size: knownSize,
                supportsRange: false,
                versionID: fallbackVersion,
                supportsProviderThumbnail: providerID.supportsThumbnailLookup,
                isEvictedPlaceholder: false,
                providerFileID: fallbackItemID,
                mimeType: nil,
                modified: knownModified,
                rangeSupport: .unknown,
                versionToken: .weakOrFallback(fallbackVersion),
                tailReadSupported: false,
                efficiencyVerified: false,
                capabilityReason: L10n.t("Unable to verify partial-read support and file version.")
            )
        }
    }

    private func statCloudDirectAPI(
        providerID: ProviderID,
        remoteName: String,
        path: String,
        itemID: String?,
        token: String,
        accountID: String,
        cacheKey: String
    ) async throws -> RemoteFileMetadata? {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedPath.isEmpty else { return nil }
        let cached = await capabilityCache.get(key: cacheKey)
        let cachedRange = cached?.rangeSupport ?? .unknown
        let cachedTail = cached?.tailReadSupported ?? false
        let cachedEfficiency = cached?.efficiencyVerified ?? false

        switch providerID {
        case .yandexDisk:
            var components = URLComponents(string: "https://cloud-api.yandex.net/v1/disk/resources")
            components?.queryItems = [
                URLQueryItem(name: "path", value: "disk:/\(normalizedPath)"),
                URLQueryItem(name: "fields", value: "size,sha256,md5,revision,mime_type,modified")
            ]
            guard let url = components?.url else { return nil }
            var req = URLRequest(url: url)
            req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let size = (json["size"] as? NSNumber)?.int64Value
            let sha256 = json["sha256"] as? String
            let md5 = json["md5"] as? String
            let revision = (json["revision"] as? NSNumber)?.int64Value
            var parts: [String] = []
            if let sha256, !sha256.isEmpty { parts.append("sha256=\(sha256)") }
            if let md5, !md5.isEmpty { parts.append("md5=\(md5)") }
            if let revision { parts.append("rev=\(revision)") }
            if let size { parts.append("s=\(size)") }
            let tokenValue: RemoteVersionToken = parts.isEmpty
                ? .weakOrFallback("yandex")
                : .compositeStrong(parts.joined(separator: ";"))
            let modified = (json["modified"] as? String).flatMap(Self.parseISODate)
            let rangeSupport = cachedRange == .unknown ? .confirmed : cachedRange
            return RemoteFileMetadata(
                size: size,
                supportsRange: rangeSupport == .confirmed,
                versionID: tokenValue.value,
                supportsProviderThumbnail: true,
                isEvictedPlaceholder: false,
                providerFileID: itemID,
                mimeType: json["mime_type"] as? String,
                modified: modified,
                rangeSupport: rangeSupport,
                versionToken: tokenValue,
                tailReadSupported: cachedTail || rangeSupport == .confirmed,
                efficiencyVerified: cachedEfficiency,
                capabilityReason: cached?.reason
            )

        case .googleDrive:
            var resolvedID = itemID
            if resolvedID == nil || resolvedID?.isEmpty == true {
                let remote = RemoteConnection(name: remoteName, type: Self.rcloneBackendType(for: providerID))
                if let statMeta = try? await withRcloneService(accountID: accountID, operation: { service in
                    try await service.statFile(remote: remote, path: path)
                }) {
                    resolvedID = statMeta.id
                }
            }
            guard let fileID = resolvedID, !fileID.isEmpty else { return nil }
            let encoded = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(encoded)")
            components?.queryItems = [
                URLQueryItem(name: "fields", value: "id,size,md5Checksum,headRevisionId,version,mimeType,modifiedTime"),
                URLQueryItem(name: "supportsAllDrives", value: "true")
            ]
            guard let url = components?.url else { return nil }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let size = (json["size"] as? String).flatMap(Int64.init) ?? (json["size"] as? NSNumber)?.int64Value
            let md5 = json["md5Checksum"] as? String
            let headRev = json["headRevisionId"] as? String
            let version = (json["version"] as? String) ?? (json["version"] as? NSNumber)?.stringValue
            var parts: [String] = []
            if let headRev, !headRev.isEmpty { parts.append("hrev=\(headRev)") }
            if let md5, !md5.isEmpty { parts.append("md5=\(md5)") }
            if let version, !version.isEmpty { parts.append("ver=\(version)") }
            if let size { parts.append("s=\(size)") }
            let tokenValue: RemoteVersionToken = parts.isEmpty
                ? .weakOrFallback("gdrive")
                : .compositeStrong(parts.joined(separator: ";"))
            let modified = (json["modifiedTime"] as? String).flatMap(Self.parseISODate)
            let rangeSupport = cachedRange == .unknown ? .confirmed : cachedRange
            return RemoteFileMetadata(
                size: size,
                supportsRange: rangeSupport == .confirmed,
                versionID: tokenValue.value,
                supportsProviderThumbnail: true,
                isEvictedPlaceholder: false,
                providerFileID: fileID,
                mimeType: json["mimeType"] as? String,
                modified: modified,
                rangeSupport: rangeSupport,
                versionToken: tokenValue,
                tailReadSupported: cachedTail || rangeSupport == .confirmed,
                efficiencyVerified: cachedEfficiency,
                capabilityReason: cached?.reason
            )

        case .dropbox:
            guard let url = URL(string: "https://api.dropboxapi.com/2/files/get_metadata") else { return nil }
            let bodyObj: [String: Any] = ["path": "/\(normalizedPath)"]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let size = (json["size"] as? NSNumber)?.int64Value
            let rev = json["rev"] as? String
            let contentHash = json["content_hash"] as? String
            var parts: [String] = []
            if let rev, !rev.isEmpty { parts.append("rev=\(rev)") }
            if let contentHash, !contentHash.isEmpty { parts.append("dbhash=\(contentHash)") }
            if let size { parts.append("s=\(size)") }
            let tokenValue: RemoteVersionToken = parts.isEmpty
                ? .weakOrFallback("dropbox")
                : .compositeStrong(parts.joined(separator: ";"))
            let modified = (json["server_modified"] as? String).flatMap(Self.parseISODate)
            let rangeSupport = cachedRange == .unknown ? .confirmed : cachedRange
            return RemoteFileMetadata(
                size: size,
                supportsRange: rangeSupport == .confirmed,
                versionID: tokenValue.value,
                supportsProviderThumbnail: true,
                isEvictedPlaceholder: false,
                providerFileID: json["id"] as? String ?? itemID,
                mimeType: nil,
                modified: modified,
                rangeSupport: rangeSupport,
                versionToken: tokenValue,
                tailReadSupported: cachedTail || rangeSupport == .confirmed,
                efficiencyVerified: cachedEfficiency,
                capabilityReason: cached?.reason
            )

        case .oneDrive:
            let encodedSegments = normalizedPath
                .split(separator: "/", omittingEmptySubsequences: true)
                .compactMap { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) }
                .joined(separator: "/")
            guard !encodedSegments.isEmpty,
                  var components = URLComponents(string: "https://graph.microsoft.com/v1.0/me/drive/root:/\(encodedSegments)") else {
                return nil
            }
            components.queryItems = [
                URLQueryItem(name: "$select", value: "id,size,eTag,cTag,file,lastModifiedDateTime")
            ]
            guard let url = components.url else { return nil }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let size = (json["size"] as? NSNumber)?.int64Value
            let eTag = json["eTag"] as? String
            let cTag = json["cTag"] as? String
            var parts: [String] = []
            if let cTag, !cTag.isEmpty { parts.append("ctag=\(cTag)") }
            if let eTag, !eTag.isEmpty { parts.append("etag=\(eTag)") }
            if let size { parts.append("s=\(size)") }
            let tokenValue: RemoteVersionToken = parts.isEmpty
                ? .weakOrFallback("onedrive")
                : .compositeStrong(parts.joined(separator: ";"))
            let fileObj = json["file"] as? [String: Any]
            let modified = (json["lastModifiedDateTime"] as? String).flatMap(Self.parseISODate)
            let rangeSupport = cachedRange == .unknown ? .confirmed : cachedRange
            return RemoteFileMetadata(
                size: size,
                supportsRange: rangeSupport == .confirmed,
                versionID: tokenValue.value,
                supportsProviderThumbnail: true,
                isEvictedPlaceholder: false,
                providerFileID: json["id"] as? String ?? itemID,
                mimeType: fileObj?["mimeType"] as? String,
                modified: modified,
                rangeSupport: rangeSupport,
                versionToken: tokenValue,
                tailReadSupported: cachedTail || rangeSupport == .confirmed,
                efficiencyVerified: cachedEfficiency,
                capabilityReason: cached?.reason
            )

        default:
            return nil
        }
    }

    private func readCloudDirectRange(
        target: RemoteFileTarget,
        accountID: String,
        providerID: ProviderID,
        remoteName: String,
        path: String,
        itemID: String?,
        token: String,
        offset: Int64,
        length: Int,
        maxBytes: Int,
        expectedVersion: RemoteVersionToken?,
        expectedTotalSize: Int64?,
        requireExactPartial: Bool,
        capabilityKey: String
    ) async throws -> RemoteReadResult {
        let meta = try await statCloud(
            target: target,
            accountID: accountID,
            providerID: providerID,
            remoteName: remoteName,
            path: path,
            fallbackItemID: itemID,
            knownSize: nil,
            knownModified: nil
        )
        try await validateVersionIfExpected(
            expectedVersion,
            actual: meta.versionToken,
            expectedTotalSize: expectedTotalSize,
            actualTotalSize: meta.size,
            capabilityKey: capabilityKey
        )

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch providerID {
        case .googleDrive:
            guard let fileID = meta.providerFileID, !fileID.isEmpty else {
                throw PreviewError.offlineOrUnavailable("Google Drive file ID unavailable.")
            }
            let encoded = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
            guard let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(encoded)?alt=media&supportsAllDrives=true") else {
                throw PreviewError.offlineOrUnavailable("Invalid Google Drive URL.")
            }
            let result = try await readHTTPRange(
                capabilityKey: capabilityKey,
                url: url,
                headers: ["Authorization": "Bearer \(token)"],
                offset: offset,
                length: length,
                maxBytes: maxBytes,
                allowLoopback: false,
                expectedVersion: nil,
                expectedTotalSize: expectedTotalSize ?? meta.size,
                requireExactPartial: requireExactPartial,
                sendAuthHeaderOnlyOnSameOrigin: true
            )
            return RemoteReadResult(
                data: result.data,
                range: result.range,
                bytesTransferred: result.bytesTransferred,
                totalSize: result.totalSize ?? meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .yandexDisk:
            var dlComp = URLComponents(string: "https://cloud-api.yandex.net/v1/disk/resources/download")
            dlComp?.queryItems = [URLQueryItem(name: "path", value: "disk:/\(normalizedPath)")]
            guard let dlAPI = dlComp?.url else {
                throw PreviewError.offlineOrUnavailable("Invalid Yandex Disk download URL.")
            }
            var apiReq = URLRequest(url: dlAPI)
            apiReq.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
            let (apiData, apiResp) = try await session.data(for: apiReq)
            guard let http = apiResp as? HTTPURLResponse else {
                throw PreviewError.offlineOrUnavailable("Invalid Yandex Disk response.")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: apiData) as? [String: Any],
                  let href = json["href"] as? String,
                  let ephemeralURL = URL(string: href),
                  ephemeralURL.scheme?.lowercased() == "https" else {
                throw PreviewError.offlineOrUnavailable("Yandex Disk download href unavailable.")
            }
            try HTTPURLPolicy.validate(ephemeralURL, allowLoopbackForTesting: false)
            // Ephemeral signed href stays strictly in RAM for this call only.
            let result = try await readHTTPRange(
                capabilityKey: capabilityKey,
                url: ephemeralURL,
                headers: [:],
                offset: offset,
                length: length,
                maxBytes: maxBytes,
                allowLoopback: false,
                expectedVersion: nil,
                expectedTotalSize: expectedTotalSize ?? meta.size,
                requireExactPartial: requireExactPartial,
                sendAuthHeaderOnlyOnSameOrigin: true
            )
            return RemoteReadResult(
                data: result.data,
                range: result.range,
                bytesTransferred: result.bytesTransferred,
                totalSize: result.totalSize ?? meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .dropbox:
            guard let url = URL(string: "https://content.dropboxapi.com/2/files/download") else {
                throw PreviewError.offlineOrUnavailable("Invalid Dropbox URL.")
            }
            let argObj: [String: Any] = ["path": "/\(normalizedPath)"]
            guard let argData = try? JSONSerialization.data(withJSONObject: argObj),
                  let argHeader = String(data: argData, encoding: .utf8) else {
                throw PreviewError.offlineOrUnavailable("Invalid Dropbox API header.")
            }
            let result = try await readHTTPRange(
                capabilityKey: capabilityKey,
                url: url,
                headers: [
                    "Authorization": "Bearer \(token)",
                    "Dropbox-API-Arg": argHeader
                ],
                offset: offset,
                length: length,
                maxBytes: maxBytes,
                allowLoopback: false,
                expectedVersion: nil,
                expectedTotalSize: expectedTotalSize ?? meta.size,
                requireExactPartial: requireExactPartial,
                sendAuthHeaderOnlyOnSameOrigin: true
            )
            return RemoteReadResult(
                data: result.data,
                range: result.range,
                bytesTransferred: result.bytesTransferred,
                totalSize: result.totalSize ?? meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        case .oneDrive:
            let encodedSegments = normalizedPath
                .split(separator: "/", omittingEmptySubsequences: true)
                .compactMap { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) }
                .joined(separator: "/")
            guard !encodedSegments.isEmpty,
                  var components = URLComponents(string: "https://graph.microsoft.com/v1.0/me/drive/root:/\(encodedSegments)") else {
                throw PreviewError.offlineOrUnavailable("Invalid OneDrive URL.")
            }
            components.queryItems = [
                URLQueryItem(name: "$select", value: "id,size,@microsoft.graph.downloadUrl")
            ]
            guard let apiURL = components.url else {
                throw PreviewError.offlineOrUnavailable("Invalid OneDrive URL.")
            }
            var apiReq = URLRequest(url: apiURL)
            apiReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (apiData, apiResp) = try await session.data(for: apiReq)
            guard let http = apiResp as? HTTPURLResponse else {
                throw PreviewError.offlineOrUnavailable("Invalid OneDrive response.")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: apiData) as? [String: Any],
                  let downloadURLString = json["@microsoft.graph.downloadUrl"] as? String,
                  let ephemeralURL = URL(string: downloadURLString),
                  ephemeralURL.scheme?.lowercased() == "https" else {
                throw PreviewError.offlineOrUnavailable("OneDrive download URL unavailable.")
            }
            try HTTPURLPolicy.validate(ephemeralURL, allowLoopbackForTesting: false)
            // Ephemeral download URL stays strictly in RAM for this call only.
            let result = try await readHTTPRange(
                capabilityKey: capabilityKey,
                url: ephemeralURL,
                headers: [:],
                offset: offset,
                length: length,
                maxBytes: maxBytes,
                allowLoopback: false,
                expectedVersion: nil,
                expectedTotalSize: expectedTotalSize ?? meta.size,
                requireExactPartial: requireExactPartial,
                sendAuthHeaderOnlyOnSameOrigin: true
            )
            return RemoteReadResult(
                data: result.data,
                range: result.range,
                bytesTransferred: result.bytesTransferred,
                totalSize: result.totalSize ?? meta.size,
                versionID: meta.versionID,
                versionToken: meta.versionToken
            )

        default:
            throw PreviewError.rangeUnsupported(L10n.t("Direct range read is unavailable for this provider."))
        }
    }

    private func withRcloneService<T: Sendable>(
        accountID: String,
        operation: @Sendable (RcloneService) async throws -> T
    ) async throws -> T {
        guard let accountProvider else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Storage account provider is unavailable."))
        }
        let first = try await accountProvider.resolveRcloneService(
            accountID: accountID,
            forceRefreshIfVersion: nil
        )
        do {
            return try await operation(first.service)
        } catch let rcloneError as RcloneError
            where rcloneError.isAuthorizationFailure && first.leaseVersion != nil && !Task.isCancelled {
            let retry = try await accountProvider.resolveRcloneService(
                accountID: accountID,
                forceRefreshIfVersion: first.leaseVersion
            )
            return try await operation(retry.service)
        }
    }

    private static func rcloneBackendType(for providerID: ProviderID) -> String {
        if let profile = CloudProviderProfile.all.first(where: { $0.providerID == providerID }) {
            return profile.backendType
        }
        return providerID == .yandexDisk ? "yandex" : providerID.rawValue
    }

    private static func parseISODate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: raw) { return d }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    // MARK: - Direct HTTP Implementation

    private func validatedHTTPURL(_ url: URL, allowLoopback: Bool) async throws -> URL {
        try await HTTPURLPolicy.validateForRequest(url, allowLoopbackForTesting: allowLoopback)
        return url
    }

    private func statHTTP(
        target: RemoteFileTarget,
        url: URL,
        headers: [String: String],
        allowLoopback: Bool
    ) async throws -> RemoteFileMetadata {
        let safeURL = try await validatedHTTPURL(url, allowLoopback: allowLoopback)
        var request = URLRequest(url: safeURL)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let delegate = SafeHTTPRedirectDelegate(allowLoopback: allowLoopback)
        let (_, response) = try await session.data(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Invalid server response."))
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
        }
        guard (200...299).contains(http.statusCode) else {
            throw PreviewError.offlineOrUnavailable("HTTP \(http.statusCode)")
        }

        let contentLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
        let contentEncoding = (http.value(forHTTPHeaderField: "Content-Encoding") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let etag = http.value(forHTTPHeaderField: "ETag")
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified")
        let versionToken = RemoteVersionToken.fromHTTPHeaders(
            etag: etag,
            lastModified: lastModified,
            size: contentLength
        )

        let cacheKey = Self.capabilityKey(for: target)
        let cached = await capabilityCache.get(key: cacheKey)
        let nonIdentityEncoding = !contentEncoding.isEmpty && contentEncoding != "identity"

        let rangeSupport: RangeSupportState
        let tailSupported: Bool
        let efficiencyVerified: Bool
        let reason: String?

        if nonIdentityEncoding {
            rangeSupport = .unsupported
            tailSupported = false
            efficiencyVerified = false
            reason = L10n.t("Compressed HTTP transfer encoding is incompatible with partial archive reads.")
        } else if acceptRanges.contains("none") {
            rangeSupport = .unsupported
            tailSupported = false
            efficiencyVerified = false
            reason = L10n.t("The server reported that byte ranges are not supported.")
        } else if let cached {
            rangeSupport = cached.rangeSupport
            tailSupported = cached.tailReadSupported
            efficiencyVerified = cached.efficiencyVerified
            reason = cached.reason
        } else if acceptRanges.contains("bytes") {
            rangeSupport = .confirmed
            tailSupported = true
            efficiencyVerified = false
            reason = nil
        } else {
            rangeSupport = .unknown
            tailSupported = false
            efficiencyVerified = false
            reason = nil
        }

        return RemoteFileMetadata(
            size: contentLength,
            supportsRange: rangeSupport == .confirmed,
            versionID: versionToken.value,
            supportsProviderThumbnail: false,
            isEvictedPlaceholder: false,
            providerFileID: nil,
            mimeType: http.value(forHTTPHeaderField: "Content-Type"),
            modified: nil,
            rangeSupport: rangeSupport,
            versionToken: versionToken,
            tailReadSupported: tailSupported,
            efficiencyVerified: efficiencyVerified,
            capabilityReason: reason
        )
    }

    private func readHTTPRange(
        capabilityKey: String,
        url: URL,
        headers: [String: String],
        offset: Int64,
        length: Int,
        maxBytes: Int,
        allowLoopback: Bool,
        expectedVersion: RemoteVersionToken?,
        expectedTotalSize: Int64?,
        requireExactPartial: Bool,
        sendAuthHeaderOnlyOnSameOrigin: Bool
    ) async throws -> RemoteReadResult {
        _ = sendAuthHeaderOnlyOnSameOrigin
        let safeURL = try await validatedHTTPURL(url, allowLoopback: allowLoopback)
        var request = URLRequest(url: safeURL)
        request.httpMethod = "GET"
        let end = offset + Int64(length) - 1
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let expectedVersion, expectedVersion.kind == .strongETag {
            let rawETag = expectedVersion.value.hasPrefix("etag=")
                ? String(expectedVersion.value.dropFirst(5))
                : expectedVersion.value
            if !RemoteVersionToken.isWeakETag(rawETag) {
                request.setValue(rawETag, forHTTPHeaderField: "If-Match")
            }
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let delegate = SafeHTTPRedirectDelegate(allowLoopback: allowLoopback)
        let (byteStream, response) = try await session.bytes(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Invalid server response."))
        }

        let contentEncoding = (http.value(forHTTPHeaderField: "Content-Encoding") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !contentEncoding.isEmpty && contentEncoding != "identity" {
            await capabilityCache.set(
                key: capabilityKey,
                rangeSupport: .unsupported,
                tailReadSupported: false,
                efficiencyVerified: false,
                reason: L10n.t("Compressed HTTP transfer encoding is incompatible with partial archive reads.")
            )
            throw PreviewError.rangeUnsupported(L10n.t("Compressed HTTP transfer encoding is incompatible with partial archive reads."))
        }

        if http.statusCode == 412 {
            await capabilityCache.invalidate(key: capabilityKey)
            let actualETag = http.value(forHTTPHeaderField: "ETag") ?? "changed"
            throw PreviewError.versionMismatch(expected: expectedVersion?.value ?? "", actual: actualETag)
        }
        if http.statusCode == 416 {
            await capabilityCache.invalidate(key: capabilityKey)
            throw PreviewError.invalidContentRange(http.value(forHTTPHeaderField: "Content-Range") ?? "HTTP 416")
        }

        if http.statusCode == 200 {
            let expected = http.expectedContentLength
            if requireExactPartial || offset > 0 || expected > Int64(maxBytes) || expected < 0 {
                await capabilityCache.set(
                    key: capabilityKey,
                    rangeSupport: .unsupported,
                    tailReadSupported: false,
                    efficiencyVerified: false,
                    reason: L10n.t("The server ignored the range request and tried to send the full file.")
                )
                throw PreviewError.rangeIgnoredFullResponse
            }
        } else if http.statusCode != 206 {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            throw PreviewError.offlineOrUnavailable("HTTP \(http.statusCode)")
        }

        var parsedRange: ParsedContentRange?
        if http.statusCode == 206 {
            let contentRangeHeader = http.value(forHTTPHeaderField: "Content-Range")
            guard let header = contentRangeHeader,
                  let range = Self.parseContentRange(header),
                  range.start == offset else {
                await capabilityCache.set(
                    key: capabilityKey,
                    rangeSupport: .unsupported,
                    tailReadSupported: false,
                    efficiencyVerified: false,
                    reason: L10n.t("The server returned an invalid byte range header.")
                )
                throw PreviewError.invalidContentRange(contentRangeHeader ?? "")
            }
            let maxValidEnd = offset + Int64(length) - 1
            if range.end > maxValidEnd || range.expectedLength > Int64(maxBytes) {
                await capabilityCache.set(
                    key: capabilityKey,
                    rangeSupport: .unsupported,
                    tailReadSupported: false,
                    efficiencyVerified: false,
                    reason: L10n.t("The server returned an invalid byte range header.")
                )
                throw PreviewError.invalidContentRange(header)
            }
            if let expectedTotalSize, let actualTotal = range.total, actualTotal != expectedTotalSize {
                await capabilityCache.invalidate(key: capabilityKey)
                throw PreviewError.versionMismatch(expected: "s=\(expectedTotalSize)", actual: "s=\(actualTotal)")
            }
            parsedRange = range
        }

        let responseETag = http.value(forHTTPHeaderField: "ETag")
        let responseLastMod = http.value(forHTTPHeaderField: "Last-Modified")
        let responseTotal = parsedRange?.total ?? (http.statusCode == 200 ? (http.expectedContentLength >= 0 ? http.expectedContentLength : nil) : nil)
        let actualVersionToken = RemoteVersionToken.fromHTTPHeaders(
            etag: responseETag,
            lastModified: responseLastMod,
            size: responseTotal
        )

        if let expectedVersion, expectedVersion.isStrong {
            if !expectedVersion.matches(actualVersionToken) {
                await capabilityCache.invalidate(key: capabilityKey)
                throw PreviewError.versionMismatch(expected: expectedVersion.value, actual: actualVersionToken.value)
            }
        }

        var buffer = Data()
        buffer.reserveCapacity(min(length, maxBytes))
        do {
            for try await byte in byteStream {
                try Task.checkCancellation()
                if buffer.count >= maxBytes {
                    if http.statusCode == 200 {
                        await capabilityCache.set(
                            key: capabilityKey,
                            rangeSupport: .unsupported,
                            tailReadSupported: false,
                            efficiencyVerified: false,
                            reason: L10n.t("The server ignored the range request and tried to send the full file.")
                        )
                        throw PreviewError.rangeIgnoredFullResponse
                    }
                    throw PreviewError.readLimitExceeded(Int64(maxBytes))
                }
                buffer.append(byte)
            }
        } catch let error as PreviewError {
            throw error
        } catch is CancellationError {
            throw PreviewError.cancelled
        } catch let urlError as URLError
            where (urlError.code == .networkConnectionLost || urlError.code == .cannotLoadFromNetwork)
                && parsedRange != nil {
            let expectedCount = Int(parsedRange!.expectedLength)
            if buffer.count < expectedCount {
                await capabilityCache.invalidate(key: capabilityKey)
                throw PreviewError.truncatedResponse(expected: expectedCount, actual: buffer.count)
            }
            throw PreviewError.offlineOrUnavailable(urlError.localizedDescription)
        } catch {
            if let parsedRange {
                let expectedCount = Int(parsedRange.expectedLength)
                if !buffer.isEmpty && buffer.count < expectedCount {
                    await capabilityCache.invalidate(key: capabilityKey)
                    throw PreviewError.truncatedResponse(expected: expectedCount, actual: buffer.count)
                }
            }
            throw PreviewError.offlineOrUnavailable(error.localizedDescription)
        }

        if let parsedRange {
            let expectedCount = Int(parsedRange.expectedLength)
            if buffer.count < expectedCount {
                await capabilityCache.invalidate(key: capabilityKey)
                throw PreviewError.truncatedResponse(expected: expectedCount, actual: buffer.count)
            }
        } else if requireExactPartial && buffer.count < length {
            await capabilityCache.invalidate(key: capabilityKey)
            throw PreviewError.truncatedResponse(expected: length, actual: buffer.count)
        }

        let endOffset = offset + Int64(max(0, buffer.count - 1))

        return RemoteReadResult(
            data: buffer,
            range: buffer.isEmpty ? nil : offset...endOffset,
            bytesTransferred: Int64(buffer.count),
            totalSize: responseTotal ?? (http.statusCode == 200 ? Int64(buffer.count) : nil),
            versionID: actualVersionToken.value,
            versionToken: actualVersionToken
        )
    }

    private func readHTTPFull(
        url: URL,
        headers: [String: String],
        maxBytes: Int64,
        versionToken: RemoteVersionToken,
        allowLoopback: Bool
    ) async throws -> RemoteReadResult {
        let safeURL = try await validatedHTTPURL(url, allowLoopback: allowLoopback)
        var request = URLRequest(url: safeURL)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let delegate = SafeHTTPRedirectDelegate(allowLoopback: allowLoopback)
        let (byteStream, response) = try await session.bytes(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Invalid server response."))
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            throw PreviewError.offlineOrUnavailable("HTTP \(http.statusCode)")
        }

        if http.expectedContentLength > maxBytes {
            throw PreviewError.fileTooLarge(size: http.expectedContentLength, limit: maxBytes)
        }

        var buffer = Data()
        for try await byte in byteStream {
            try Task.checkCancellation()
            if Int64(buffer.count) >= maxBytes {
                throw PreviewError.fileTooLarge(size: Int64(buffer.count) + 1, limit: maxBytes)
            }
            buffer.append(byte)
        }

        let actualToken = RemoteVersionToken.fromHTTPHeaders(
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            size: Int64(buffer.count)
        )
        let resolvedToken = actualToken.isStrong ? actualToken : versionToken
        return RemoteReadResult(
            data: buffer,
            range: nil,
            bytesTransferred: Int64(buffer.count),
            totalSize: Int64(buffer.count),
            versionID: resolvedToken.value,
            versionToken: resolvedToken
        )
    }

    static func parseContentRange(_ header: String?) -> ParsedContentRange? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let remainder = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard let slash = remainder.lastIndex(of: "/") else { return nil }
        let rangePart = remainder[..<slash].trimmingCharacters(in: .whitespaces)
        let totalPart = remainder[remainder.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard let dash = rangePart.firstIndex(of: "-") else { return nil }
        let startStr = rangePart[..<dash].trimmingCharacters(in: .whitespaces)
        let endStr = rangePart[rangePart.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        guard let start = Int64(startStr),
              let end = Int64(endStr),
              start >= 0,
              end >= start else {
            return nil
        }
        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else {
            guard let parsedTotal = Int64(totalPart), parsedTotal > end else {
                return nil
            }
            total = parsedTotal
        }
        return ParsedContentRange(start: start, end: end, total: total)
    }

    private static func parseTotalSizeFromContentRange(_ header: String?) -> Int64? {
        parseContentRange(header)?.total
    }

    // MARK: - Provider Thumbnail Requests

    private func fetchYandexThumbnail(path: String, token: String, maxDimension: Int) async -> Data? {
        var components = URLComponents(string: "https://cloud-api.yandex.net/v1/disk/resources")
        let sizeParam = maxDimension >= 1200 ? "XXL" : "XL"
        components?.queryItems = [
            URLQueryItem(name: "path", value: "disk:/\(path)"),
            URLQueryItem(name: "fields", value: "preview,sizes"),
            URLQueryItem(name: "preview_size", value: sizeParam),
            URLQueryItem(name: "preview_crop", value: "false")
        ]
        guard let apiURL = components?.url else { return nil }

        var request = URLRequest(url: apiURL)
        request.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")

        guard let (jsonData, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }

        let previewString = Self.pickYandexPreviewURL(from: json)
        guard let previewString,
              let previewURL = URL(string: previewString),
              previewURL.scheme?.lowercased() == "https",
              (try? HTTPURLPolicy.validate(previewURL)) != nil else {
            return nil
        }

        var downloadRequest = URLRequest(url: previewURL)
        downloadRequest.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        guard let (imageData, imgResponse) = try? await session.data(for: downloadRequest),
              let imgHTTP = imgResponse as? HTTPURLResponse,
              (200...299).contains(imgHTTP.statusCode) else {
            return nil
        }
        return imageData
    }

    private static func pickYandexPreviewURL(from json: [String: Any]) -> String? {
        if let sizes = json["sizes"] as? [[String: Any]] {
            let preferredOrder = ["XXXL", "XXL", "XL", "L", "M"]
            for desired in preferredOrder {
                if let match = sizes.first(where: { ($0["name"] as? String) == desired }),
                   let url = match["url"] as? String {
                    return url
                }
            }
        }
        return json["preview"] as? String
    }

    private func fetchGoogleDriveThumbnail(fileID: String?, token: String, maxDimension: Int) async -> Data? {
        guard let fileID, !fileID.isEmpty else { return nil }
        let encodedID = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(encodedID)")
        components?.queryItems = [
            URLQueryItem(name: "fields", value: "thumbnailLink,hasThumbnail"),
            URLQueryItem(name: "supportsAllDrives", value: "true")
        ]
        guard let apiURL = components?.url else { return nil }

        var request = URLRequest(url: apiURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        guard let (jsonData, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              var link = json["thumbnailLink"] as? String else {
            return nil
        }

        if let range = link.range(of: #"=s\d+$"#, options: .regularExpression) {
            let targetSize = min(maxDimension, 1600)
            link.replaceSubrange(range, with: "=s\(targetSize)")
        }

        guard let thumbURL = URL(string: link),
              thumbURL.scheme?.lowercased() == "https",
              (try? HTTPURLPolicy.validate(thumbURL)) != nil else {
            return nil
        }

        var imgRequest = URLRequest(url: thumbURL)
        if thumbURL.host?.lowercased().hasSuffix("googleapis.com") == true {
            imgRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (imageData, imgResponse) = try? await session.data(for: imgRequest),
              let imgHTTP = imgResponse as? HTTPURLResponse,
              (200...299).contains(imgHTTP.statusCode) else {
            return nil
        }
        return imageData
    }

    private func fetchDropboxThumbnail(path: String, token: String, maxDimension: Int) async -> Data? {
        guard let url = URL(string: "https://content.dropboxapi.com/2/files/get_thumbnail_v2") else {
            return nil
        }
        let sizeTag = maxDimension >= 1200 ? "w2048h1536" : "w960h640"
        let argObject: [String: Any] = [
            "resource": [".tag": "path", "path": "/\(path)"],
            "format": [".tag": "jpeg"],
            "size": [".tag": sizeTag],
            "mode": [".tag": "fitone_bestfit"]
        ]
        guard let argData = try? JSONSerialization.data(withJSONObject: argObject),
              let argHeader = String(data: argData, encoding: .utf8) else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(argHeader, forHTTPHeaderField: "Dropbox-API-Arg")

        guard let (imageData, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return imageData
    }

    private func fetchOneDriveThumbnail(path: String, token: String) async -> Data? {
        let encodedSegments = path
            .split(separator: "/", omittingEmptySubsequences: true)
            .compactMap { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) }
            .joined(separator: "/")
        guard !encodedSegments.isEmpty,
              let url = URL(string: "https://graph.microsoft.com/v1.0/me/drive/root:/\(encodedSegments):/thumbnails/0/large/content") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        guard let (imageData, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return imageData
    }
}

private extension ProviderID {
    var supportsThumbnailLookup: Bool {
        switch self {
        case .yandexDisk, .googleDrive, .dropbox, .oneDrive:
            return true
        default:
            return false
        }
    }
}
