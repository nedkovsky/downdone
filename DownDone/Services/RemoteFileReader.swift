import Darwin
import Foundation

/// Protocol abstracting account access for RemoteFileReader so standalone
/// unit tests can inject mock HTTP/local/cloud transports without GUI dependencies.
@MainActor
protocol RemoteAccountServiceProvider: AnyObject, Sendable {
    func resolveRcloneService(accountID: String, forceRefreshIfVersion: UInt64?) async throws -> (service: RcloneService, leaseVersion: UInt64?)
    func resolveOAuthAccessToken(accountID: String) async -> (token: String, providerID: ProviderID)?
}

/// Reusable reader for remote, cloud, iCloud, local, and HTTP files.
/// Designed for both Cloud Preview (Stage 4) and partial ZIP/ZIP64 extraction (Stage 5).
/// Enforces byte-transfer caps, aborts if HTTP servers ignore Range and stream a large body,
/// and avoids triggering implicit iCloud eviction downloads before user confirmation.
final class RemoteFileReader: @unchecked Sendable {
    private let accountProvider: (any RemoteAccountServiceProvider)?
    private let session: URLSession

    init(
        accountProvider: (any RemoteAccountServiceProvider)? = nil,
        session: URLSession? = nil
    ) {
        self.accountProvider = accountProvider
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

    // MARK: - Stat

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
                accountID: accountID,
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                fallbackItemID: itemID,
                knownSize: knownSize,
                knownModified: knownModified
            )

        case .http(let url, _, let headers, let allowLoopback):
            return try await statHTTP(url: url, headers: headers, allowLoopback: allowLoopback)
        }
    }

    // MARK: - Read Range

    func readRange(
        _ target: RemoteFileTarget,
        offset: Int64,
        length: Int,
        maxBytes: Int,
        allowEvictedPlaceholderRead: Bool = false
    ) async throws -> RemoteReadResult {
        try Task.checkCancellation()
        guard offset >= 0, length > 0, length <= maxBytes else {
            throw PreviewError.readLimitExceeded(Int64(maxBytes))
        }

        switch target {
        case .local(let url, _, let knownSize, let knownModified):
            let meta = try statLocalOrICloud(url: url, isICloud: false, knownSize: knownSize, knownModified: knownModified)
            let data = try readLocalPOSIXRange(url: url, offset: offset, length: length)
            return RemoteReadResult(
                data: data,
                range: offset...(offset + Int64(max(0, data.count - 1))),
                bytesTransferred: Int64(data.count),
                totalSize: meta.size,
                versionID: meta.versionID
            )

        case .iCloud(_, let rootURL, let relativePath, let knownSize, let knownModified):
            let root = try ICloudFolder.root(rootURL)
            let url = try ICloudFolder.resolve(relativePath, in: root)
            let meta = try statLocalOrICloud(url: url, isICloud: true, knownSize: knownSize, knownModified: knownModified)
            if meta.isEvictedPlaceholder && !allowEvictedPlaceholderRead {
                throw PreviewError.evictedPlaceholder(size: meta.size)
            }
            let data = try readLocalPOSIXRange(url: url, offset: offset, length: length)
            return RemoteReadResult(
                data: data,
                range: offset...(offset + Int64(max(0, data.count - 1))),
                bytesTransferred: Int64(data.count),
                totalSize: meta.size,
                versionID: meta.versionID
            )

        case .cloud(let accountID, let providerID, let remoteName, let path, let itemID, let knownSize, let knownModified):
            let meta = try await statCloud(
                accountID: accountID,
                providerID: providerID,
                remoteName: remoteName,
                path: path,
                fallbackItemID: itemID,
                knownSize: knownSize,
                knownModified: knownModified
            )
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
                versionID: meta.versionID
            )

        case .http(let url, _, let headers, let allowLoopback):
            return try await readHTTPRange(
                url: url,
                headers: headers,
                offset: offset,
                length: length,
                maxBytes: maxBytes,
                allowLoopback: allowLoopback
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
                versionID: meta.versionID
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
                versionID: meta.versionID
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
                versionID: meta.versionID
            )

        case .http(let url, _, let headers, let allowLoopback):
            return try await readHTTPFull(
                url: url,
                headers: headers,
                maxBytes: maxBytes,
                versionID: meta.versionID,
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

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .generationIdentifierKey,
            .ubiquitousItemDownloadingStatusKey
        ]
        let values = try url.resourceValues(forKeys: keys)
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Selected item is not a regular file."))
        }

        let size = values.fileSize.map(Int64.init) ?? knownSize
        let modified = values.contentModificationDate ?? knownModified
        let isEvicted: Bool
        if isICloud, let status = values.ubiquitousItemDownloadingStatus {
            isEvicted = (status == .notDownloaded)
        } else {
            isEvicted = false
        }

        var versionParts: [String] = []
        if let mod = modified {
            versionParts.append("m=\(Int64(mod.timeIntervalSince1970 * 1000))")
        }
        if let size {
            versionParts.append("s=\(size)")
        }
        if let gen = values.generationIdentifier {
            versionParts.append("g=\(String(describing: gen).prefix(32))")
        }
        let versionID = versionParts.isEmpty ? "local" : versionParts.joined(separator: ";")

        return RemoteFileMetadata(
            size: size,
            supportsRange: true,
            versionID: versionID,
            supportsProviderThumbnail: false,
            isEvictedPlaceholder: isEvicted,
            providerFileID: nil,
            mimeType: nil,
            modified: modified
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

    // MARK: - Cloud (rclone) Implementation

    private func statCloud(
        accountID: String,
        providerID: ProviderID,
        remoteName: String,
        path: String,
        fallbackItemID: String?,
        knownSize: Int64?,
        knownModified: Date?
    ) async throws -> RemoteFileMetadata {
        let backendType = Self.rcloneBackendType(for: providerID)
        let remote = RemoteConnection(name: remoteName, type: backendType)
        do {
            let statMeta = try await withRcloneService(accountID: accountID) { service in
                try await service.statFile(remote: remote, path: path)
            }
            return RemoteFileMetadata(
                size: statMeta.size ?? knownSize,
                supportsRange: true,
                versionID: statMeta.versionIdentifier,
                supportsProviderThumbnail: providerID.supportsThumbnailLookup,
                isEvictedPlaceholder: false,
                providerFileID: statMeta.id ?? fallbackItemID,
                mimeType: statMeta.mimeType,
                modified: statMeta.modified ?? knownModified
            )
        } catch let error as RcloneError where error.isAuthorizationFailure {
            throw PreviewError.authorizationRequired(error.localizedDescription)
        } catch is CancellationError {
            throw PreviewError.cancelled
        } catch {
            // Fall back to known metadata if stat failed transiently or backend lacks --stat,
            // unless it looks like an offline/network error when no size is known.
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
            return RemoteFileMetadata(
                size: knownSize,
                supportsRange: true,
                versionID: parts.isEmpty ? "cloud" : parts.joined(separator: ";"),
                supportsProviderThumbnail: providerID.supportsThumbnailLookup,
                isEvictedPlaceholder: false,
                providerFileID: fallbackItemID,
                mimeType: nil,
                modified: knownModified
            )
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

    // MARK: - Direct HTTP Implementation

    private func validatedHTTPURL(_ url: URL, allowLoopback: Bool) async throws -> URL {
        try await HTTPURLPolicy.validateForRequest(url, allowLoopbackForTesting: allowLoopback)
        return url
    }

    private func statHTTP(
        url: URL,
        headers: [String: String],
        allowLoopback: Bool
    ) async throws -> RemoteFileMetadata {
        let safeURL = try await validatedHTTPURL(url, allowLoopback: allowLoopback)
        var request = URLRequest(url: safeURL)
        request.httpMethod = "HEAD"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Invalid server response."))
        }
        guard (200...299).contains(http.statusCode) else {
            throw PreviewError.offlineOrUnavailable("HTTP \(http.statusCode)")
        }

        let contentLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
        let etag = http.value(forHTTPHeaderField: "ETag") ?? ""
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified") ?? ""
        var versionParts: [String] = []
        if !etag.isEmpty { versionParts.append("etag=\(etag)") }
        if !lastModified.isEmpty { versionParts.append("lm=\(lastModified)") }
        if let contentLength { versionParts.append("s=\(contentLength)") }

        return RemoteFileMetadata(
            size: contentLength,
            supportsRange: acceptRanges.contains("bytes"),
            versionID: versionParts.isEmpty ? "http" : versionParts.joined(separator: ";"),
            supportsProviderThumbnail: false,
            isEvictedPlaceholder: false,
            providerFileID: nil,
            mimeType: http.value(forHTTPHeaderField: "Content-Type"),
            modified: nil
        )
    }

    private func readHTTPRange(
        url: URL,
        headers: [String: String],
        offset: Int64,
        length: Int,
        maxBytes: Int,
        allowLoopback: Bool
    ) async throws -> RemoteReadResult {
        let safeURL = try await validatedHTTPURL(url, allowLoopback: allowLoopback)
        var request = URLRequest(url: safeURL)
        request.httpMethod = "GET"
        let end = offset + Int64(length) - 1
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (byteStream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PreviewError.offlineOrUnavailable(L10n.t("Invalid server response."))
        }

        if http.statusCode == 200 {
            // If the server ignored Range and returned 200 OK with a full body larger than our cap
            // or non-zero offset was requested, abort before draining the full body.
            let expected = http.expectedContentLength
            if offset > 0 || expected > Int64(maxBytes) || expected < 0 {
                throw PreviewError.rangeIgnoredFullResponse
            }
        } else if http.statusCode != 206 {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PreviewError.authorizationRequired("HTTP \(http.statusCode)")
            }
            throw PreviewError.offlineOrUnavailable("HTTP \(http.statusCode)")
        }

        var buffer = Data()
        buffer.reserveCapacity(min(length, maxBytes))
        for try await byte in byteStream {
            try Task.checkCancellation()
            if buffer.count >= maxBytes {
                if http.statusCode == 200 {
                    throw PreviewError.rangeIgnoredFullResponse
                }
                throw PreviewError.readLimitExceeded(Int64(maxBytes))
            }
            buffer.append(byte)
        }

        let totalSize = Self.parseTotalSizeFromContentRange(http.value(forHTTPHeaderField: "Content-Range"))
            ?? (http.statusCode == 200 ? Int64(buffer.count) : nil)
        let etag = http.value(forHTTPHeaderField: "ETag") ?? "http"
        let endOffset = offset + Int64(max(0, buffer.count - 1))

        return RemoteReadResult(
            data: buffer,
            range: buffer.isEmpty ? nil : offset...endOffset,
            bytesTransferred: Int64(buffer.count),
            totalSize: totalSize,
            versionID: etag
        )
    }

    private func readHTTPFull(
        url: URL,
        headers: [String: String],
        maxBytes: Int64,
        versionID: String,
        allowLoopback: Bool
    ) async throws -> RemoteReadResult {
        let safeURL = try await validatedHTTPURL(url, allowLoopback: allowLoopback)
        var request = URLRequest(url: safeURL)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (byteStream, response) = try await session.bytes(for: request)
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

        return RemoteReadResult(
            data: buffer,
            range: nil,
            bytesTransferred: Int64(buffer.count),
            totalSize: Int64(buffer.count),
            versionID: http.value(forHTTPHeaderField: "ETag") ?? versionID
        )
    }

    private static func parseTotalSizeFromContentRange(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let suffix = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        return Int64(suffix)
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
