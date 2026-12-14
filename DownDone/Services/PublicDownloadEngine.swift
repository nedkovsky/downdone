import CryptoKit
import Foundation

struct PublicProgressSnapshot: Sendable {
    let bytes: Int64
    let totalBytes: Int64?
    let wireBytes: Int64?

    init(bytes: Int64, totalBytes: Int64?, wireBytes: Int64? = nil) {
        self.bytes = bytes
        self.totalBytes = totalBytes
        self.wireBytes = wireBytes
    }
}

/// Загружает публичные файлы и папки через официальный API и HTTP.
/// Файлы пишутся потоково в скрытый partial-файл; при повторе используется Range.
struct PublicDownloadEngine: Sendable {
    let api: any YandexPublicAPIProtocol
    private let isAllowedDownloadURL: @Sendable (URL) -> Bool

    init(
        api: any YandexPublicAPIProtocol = YandexPublicAPI.shared,
        isAllowedDownloadURL: @escaping @Sendable (URL) -> Bool = PublicURLPolicy.isAllowedDownloadURL
    ) {
        self.api = api
        self.isAllowedDownloadURL = isAllowedDownloadURL
    }

    func download(
        publicKey: String,
        sourcePath: String,
        isDirectory: Bool,
        destinationURL: URL,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        expectedSHA256: String? = nil,
        expectedMD5: String? = nil,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        if isDirectory {
            try await downloadFolder(
                publicKey: publicKey,
                rootPath: sourcePath,
                destination: destinationURL,
                allowOverwrite: allowOverwrite,
                progress: progress
            )
        } else {
            try await downloadFile(
                publicKey: publicKey,
                apiPath: sourcePath,
                destination: destinationURL,
                expectedSize: expectedSize,
                allowOverwrite: allowOverwrite,
                isFolderItem: false,
                expectedSHA256: expectedSHA256,
                expectedMD5: expectedMD5,
                baseCompletedBytes: 0,
                aggregateTotal: expectedSize,
                progress: progress
            )
        }
    }

    /// Direct HTTP/HTTPS download supporting strict 206 resume verification,
    /// pinned validators, separate restart staging files, and wire-byte accounting.
    func downloadDirectFile(
        directURL: URL,
        identityKey: String,
        destinationURL: URL,
        partialURLOverride: URL? = nil,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        expectedSHA256: String? = nil,
        expectedMD5: String? = nil,
        strict206Resume: Bool = false,
        pinnedValidator: String? = nil,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        guard !destinationURL.path.isEmpty else {
            throw PublicDownloadError.writeFailed(L10n.t("Destination path is missing."))
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let normalizedSHA256 = Self.normalizedHex(expectedSHA256)
        let normalizedMD5 = Self.normalizedHex(expectedMD5)
        let hasExpectedChecksum = (normalizedSHA256 != nil || normalizedMD5 != nil)
        let identity = Self.partialIdentity(
            publicKey: identityKey,
            apiPath: "",
            expectedSize: expectedSize,
            sha256: normalizedSHA256,
            md5: normalizedMD5
        )

        let partialURL = partialURLOverride ?? Self.partialURL(for: destinationURL)
        let sidecarURL = Self.sidecarURL(for: partialURL)
        var existingSidecar: PublicPartialSidecar?

        if FileManager.default.fileExists(atPath: partialURL.path) {
            if let sidecar = Self.readSidecar(at: sidecarURL),
               sidecar.identity == identity {
                existingSidecar = sidecar
            } else if strict206Resume {
                // Keep sidecar intact if strict verification pinned it; error loudly instead of silent wipe.
                throw PublicDownloadError.rangeNotSatisfiable
            } else {
                Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
            }
        } else {
            try? FileManager.default.removeItem(at: sidecarURL)
        }

        let initialSidecar = PublicPartialSidecar(
            identity: identity,
            etag: existingSidecar?.etag ?? pinnedValidator,
            lastModified: existingSidecar?.lastModified,
            originHost: directURL.host?.lowercased() ?? existingSidecar?.originHost,
            sha256: normalizedSHA256 ?? existingSidecar?.sha256
        )
        try Self.writeSidecar(initialSidecar, to: sidecarURL)
        let sidecarBox = SidecarStateBox(sidecar: initialSidecar, sidecarURL: sidecarURL)

        let hasPartialBytes = (Self.fileSize(at: partialURL) ?? 0) > 0
        let ifRange = hasPartialBytes ? (pinnedValidator ?? sidecarBox.ifRangeValidator()) : nil
        let effectiveStrict206 = strict206Resume && hasPartialBytes
        let downloader = try HTTPRangeDownloader(
            url: directURL,
            partialURL: partialURL,
            expectedFileName: destinationURL.lastPathComponent,
            expectedTotal: expectedSize,
            ifRangeValidator: ifRange,
            strict206Resume: effectiveStrict206,
            pinnedValidator: effectiveStrict206 ? (pinnedValidator ?? ifRange) : nil,
            isAllowedDownloadURL: isAllowedDownloadURL,
            onValidators: { etag, lastModified, isFullReset in
                sidecarBox.updateValidators(
                    etag: etag,
                    lastModified: lastModified,
                    isFullReset: isFullReset
                )
            },
            onProgress: { _ in }
        )
        downloader.setWireProgressHandler { fileBytes, wireBytes in
            progress(PublicProgressSnapshot(
                bytes: fileBytes,
                totalBytes: expectedSize,
                wireBytes: wireBytes
            ))
        }
        do {
            _ = try await downloader.start()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPRangeDownloadError {
            throw Self.mapHTTPError(error)
        }

        let wireBytes = downloader.wireBytesReceived
        let actualSize = Self.fileSize(at: partialURL)
        if let expectedSize {
            let actual = actualSize ?? -1
            if actual != expectedSize {
                throw PublicDownloadError.sizeMismatch(expected: expectedSize, actual: actual)
            }
        } else if (actualSize ?? 0) == 0 && !downloader.reportedZeroLength {
            Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
            throw PublicDownloadError.emptyFile
        }

        if hasExpectedChecksum {
            let matched = try Self.verifyChecksums(
                at: partialURL,
                expectedSHA256: normalizedSHA256,
                expectedMD5: normalizedMD5
            )
            guard matched else {
                Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
                throw PublicDownloadError.checksumMismatch(fileName: destinationURL.lastPathComponent)
            }
        }

        let resolvedDest = Self.resolveFinalDestination(destinationURL, allowOverwrite: allowOverwrite)
        try Self.finalize(
            partialURL: partialURL,
            sidecarURL: sidecarURL,
            destination: resolvedDest,
            allowOverwrite: allowOverwrite
        )
        if let finalSize = Self.fileSize(at: resolvedDest) {
            progress(PublicProgressSnapshot(
                bytes: finalSize,
                totalBytes: expectedSize ?? finalSize,
                wireBytes: wireBytes
            ))
        }
    }

    private static func resolveFinalDestination(_ destination: URL, allowOverwrite: Bool) -> URL {
        guard !allowOverwrite, FileManager.default.fileExists(atPath: destination.path) else {
            return destination
        }
        let dir = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension
        for idx in 1...999 {
            let name = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return destination
    }

    /// Re-keys an existing `.downdone-part.json` sidecar atomically after identity verification passes.
    static func updateSidecarIdentity(
        at sidecarURL: URL,
        identityKey: String,
        expectedSize: Int64?,
        sha256: String?,
        md5: String?,
        strongETag: String?,
        lastModified: String?,
        originHost: String?
    ) throws {
        let newIdentity = partialIdentity(
            publicKey: identityKey,
            apiPath: "",
            expectedSize: expectedSize,
            sha256: normalizedHex(sha256),
            md5: normalizedHex(md5)
        )
        let sidecar = PublicPartialSidecar(
            identity: newIdentity,
            etag: strongETag,
            lastModified: lastModified,
            originHost: originHost?.lowercased(),
            sha256: normalizedHex(sha256)
        )
        try writeSidecar(sidecar, to: sidecarURL)
    }

    // MARK: - Folder

    private func downloadFolder(
        publicKey: String,
        rootPath: String,
        destination: URL,
        allowOverwrite: Bool,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        var allocator = LocalPathAllocator()
        var directories: [String] = []
        var files: [PlannedPublicFile] = []
        var visited: Set<String> = []
        var total: Int64 = 0

        func collect(apiPath: String, relativePath: String) async throws {
            guard !visited.contains(apiPath) else { return }
            visited.insert(apiPath)

            let items = try await api.listAll(publicKey: publicKey, path: apiPath)
            for item in items {
                try Task.checkCancellation()
                let localName = allocator.allocate(parent: relativePath, name: item.name)
                if item.isDirectory {
                    directories.append(localName)
                    let childAPIPath = item.path.isEmpty
                        ? joinedAPIPath(apiPath, item.name)
                        : item.path
                    try await collect(apiPath: childAPIPath, relativePath: localName)
                } else {
                    let file = PlannedPublicFile(
                        apiPath: item.path.isEmpty ? joinedAPIPath(apiPath, item.name) : item.path,
                        relativePath: localName,
                        size: item.size,
                        sha256: item.sha256,
                        md5: item.md5
                    )
                    files.append(file)
                    total += max(0, item.size ?? 0)
                }
            }
        }

        try await collect(apiPath: normalizedAPIPath(rootPath), relativePath: "")
        try Task.checkCancellation()

        try FileManager.default.createDirectory(
            at: destination,
            withIntermediateDirectories: true
        )
        for directory in directories {
            let url = destination.appendingPathComponent(directory, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        progress(PublicProgressSnapshot(bytes: 0, totalBytes: total > 0 ? total : nil))

        var completedBytes: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let fileDestination = destination.appendingPathComponent(file.relativePath)
            try FileManager.default.createDirectory(
                at: fileDestination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            try await downloadFile(
                publicKey: publicKey,
                apiPath: file.apiPath,
                destination: fileDestination,
                expectedSize: file.size,
                allowOverwrite: allowOverwrite,
                isFolderItem: true,
                expectedSHA256: file.sha256,
                expectedMD5: file.md5,
                baseCompletedBytes: completedBytes,
                aggregateTotal: total > 0 ? total : nil,
                progress: progress
            )

            if let size = Self.fileSize(at: fileDestination) {
                completedBytes += size
            } else if let size = file.size {
                completedBytes += size
            }
            progress(PublicProgressSnapshot(
                bytes: completedBytes,
                totalBytes: total > 0 ? total : nil
            ))
        }
    }

    // MARK: - File

    private func downloadFile(
        publicKey: String,
        apiPath: String,
        destination: URL,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        isFolderItem: Bool,
        expectedSHA256: String?,
        expectedMD5: String?,
        baseCompletedBytes: Int64,
        aggregateTotal: Int64?,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        let normalizedSHA256 = Self.normalizedHex(expectedSHA256)
        let normalizedMD5 = Self.normalizedHex(expectedMD5)
        let hasExpectedChecksum = (normalizedSHA256 != nil || normalizedMD5 != nil)
        let identity = Self.partialIdentity(
            publicKey: publicKey,
            apiPath: apiPath,
            expectedSize: expectedSize,
            sha256: normalizedSHA256,
            md5: normalizedMD5
        )

        if FileManager.default.fileExists(atPath: destination.path) {
            let existingSize = Self.fileSize(at: destination)
            let sizeMatches = expectedSize == nil || existingSize == expectedSize
            if !allowOverwrite {
                if isFolderItem,
                   hasExpectedChecksum,
                   sizeMatches,
                   Self.matchesChecksums(
                       at: destination,
                       expectedSHA256: normalizedSHA256,
                       expectedMD5: normalizedMD5
                   ) {
                    if let existingSize {
                        progress(PublicProgressSnapshot(
                            bytes: baseCompletedBytes + existingSize,
                            totalBytes: aggregateTotal ?? expectedSize
                        ))
                    }
                    return
                }
                throw PublicDownloadConflict.destinationExists
            } else {
                if hasExpectedChecksum {
                    if sizeMatches,
                       Self.matchesChecksums(
                           at: destination,
                           expectedSHA256: normalizedSHA256,
                           expectedMD5: normalizedMD5
                       ) {
                        if let existingSize {
                            progress(PublicProgressSnapshot(
                                bytes: baseCompletedBytes + existingSize,
                                totalBytes: aggregateTotal ?? expectedSize
                            ))
                        }
                        return
                    }
                } else if isFolderItem,
                          let expectedSize,
                          let existingSize,
                          existingSize == expectedSize {
                    progress(PublicProgressSnapshot(
                        bytes: baseCompletedBytes + existingSize,
                        totalBytes: aggregateTotal ?? expectedSize
                    ))
                    return
                }
            }
        }

        let partialURL = Self.partialURL(for: destination)
        let sidecarURL = Self.sidecarURL(for: partialURL)
        var existingSidecar: PublicPartialSidecar?

        if FileManager.default.fileExists(atPath: partialURL.path) {
            if let sidecar = Self.readSidecar(at: sidecarURL),
               sidecar.identity == identity {
                existingSidecar = sidecar
                if let expectedSize,
                   let partialSize = Self.fileSize(at: partialURL),
                   partialSize == expectedSize {
                    if !hasExpectedChecksum || Self.matchesChecksums(
                        at: partialURL,
                        expectedSHA256: normalizedSHA256,
                        expectedMD5: normalizedMD5
                    ) {
                        try Self.finalize(
                            partialURL: partialURL,
                            sidecarURL: sidecarURL,
                            destination: destination,
                            allowOverwrite: allowOverwrite
                        )
                        progress(PublicProgressSnapshot(
                            bytes: baseCompletedBytes + expectedSize,
                            totalBytes: aggregateTotal ?? expectedSize
                        ))
                        return
                    } else {
                        Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
                        existingSidecar = nil
                    }
                }
            } else {
                Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
            }
        } else {
            try? FileManager.default.removeItem(at: sidecarURL)
        }

        let initialSidecar = PublicPartialSidecar(
            identity: identity,
            etag: existingSidecar?.etag,
            lastModified: existingSidecar?.lastModified,
            originHost: URL(string: publicKey)?.host?.lowercased() ?? existingSidecar?.originHost,
            sha256: normalizedSHA256 ?? existingSidecar?.sha256
        )
        try Self.writeSidecar(initialSidecar, to: sidecarURL)
        let sidecarBox = SidecarStateBox(sidecar: initialSidecar, sidecarURL: sidecarURL)

        let maxAttempts = 5
        var lastError: Error?

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()

            let downloadURL: URL
            do {
                downloadURL = try await api.downloadLink(publicKey: publicKey, path: apiPath)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < maxAttempts, Self.isRetryable(error) {
                    try await Self.backoff(attempt: attempt)
                    continue
                }
                throw error
            }

            do {
                let hasPartialBytes = (Self.fileSize(at: partialURL) ?? 0) > 0
                let ifRange = hasPartialBytes ? sidecarBox.ifRangeValidator() : nil
                let downloader = try HTTPRangeDownloader(
                    url: downloadURL,
                    partialURL: partialURL,
                    expectedTotal: expectedSize,
                    ifRangeValidator: ifRange,
                    isAllowedDownloadURL: isAllowedDownloadURL,
                    onValidators: { etag, lastModified, isFullReset in
                        sidecarBox.updateValidators(
                            etag: etag,
                            lastModified: lastModified,
                            isFullReset: isFullReset
                        )
                    }
                ) { fileBytes in
                    progress(PublicProgressSnapshot(
                        bytes: baseCompletedBytes + fileBytes,
                        totalBytes: aggregateTotal
                    ))
                }
                _ = try await downloader.start()

                let actualSize = Self.fileSize(at: partialURL)
                if let expectedSize {
                    let actual = actualSize ?? -1
                    if actual != expectedSize {
                        throw PublicDownloadError.sizeMismatch(expected: expectedSize, actual: actual)
                    }
                } else if (actualSize ?? 0) == 0 && !downloader.reportedZeroLength {
                    Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
                    throw PublicDownloadError.emptyFile
                }

                if hasExpectedChecksum {
                    let matched: Bool
                    do {
                        matched = try Self.verifyChecksums(
                            at: partialURL,
                            expectedSHA256: normalizedSHA256,
                            expectedMD5: normalizedMD5
                        )
                    } catch {
                        Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
                        throw error
                    }
                    guard matched else {
                        Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
                        throw PublicDownloadError.checksumMismatch(fileName: destination.lastPathComponent)
                    }
                }

                try Self.finalize(
                    partialURL: partialURL,
                    sidecarURL: sidecarURL,
                    destination: destination,
                    allowOverwrite: allowOverwrite
                )

                if let finalSize = Self.fileSize(at: destination) {
                    progress(PublicProgressSnapshot(
                        bytes: baseCompletedBytes + finalSize,
                        totalBytes: aggregateTotal ?? expectedSize
                    ))
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as HTTPRangeDownloadError {
                lastError = error
                if case .rangeNotSatisfiable = error {
                    Self.removePartialAndSidecar(partialURL: partialURL, sidecarURL: sidecarURL)
                }
                if case .httpStatus(let status) = error,
                   [401, 403, 410].contains(status) {
                    if attempt < maxAttempts {
                        // Временная ссылка CDN могла истечь: получаем новую и
                        // продолжаем с уже скачанного partial-файла.
                        continue
                    }
                    throw PublicAPIError.accessDenied(
                        L10n.t("Downloading this file is forbidden or the temporary link is unavailable.")
                    )
                }
                if attempt < maxAttempts, Self.isRetryable(error) {
                    try await Self.backoff(attempt: attempt)
                    continue
                }
                throw Self.mapHTTPError(error)
            } catch {
                lastError = error
                if attempt < maxAttempts, Self.isRetryable(error) {
                    try await Self.backoff(attempt: attempt)
                    continue
                }
                throw error
            }
        }

        throw lastError ?? PublicDownloadError.exhaustedRetries
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if let apiError = error as? PublicAPIError {
            switch apiError {
            case .rateLimited, .server, .network:
                return true
            default:
                return false
            }
        }
        if let httpError = error as? HTTPRangeDownloadError {
            switch httpError {
            case .network, .httpStatus(429), .httpStatus(500...599):
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func backoff(attempt: Int) async throws {
        let seconds = min(4.0, pow(2.0, Double(attempt - 1)) * 0.5)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func mapHTTPError(_ error: HTTPRangeDownloadError) -> Error {
        switch error {
        case .httpStatus(401), .httpStatus(403), .httpStatus(410):
            return PublicAPIError.expiredDownloadLink
        case .httpStatus(404):
            return PublicAPIError.notFound
        case .httpStatus(429):
            return PublicAPIError.rateLimited
        case .httpStatus(let status) where status >= 500:
            return PublicAPIError.server(L10n.f("Response code %lld.", status))
        case .httpStatus(let status):
            return PublicAPIError.server(L10n.f("Response code %lld.", status))
        case .redirectBlocked:
            return PublicAPIError.redirectBlocked
        case .rangeNotSatisfiable:
            return PublicDownloadError.rangeNotSatisfiable
        case .htmlResponse:
            return Aria2EngineError.webPage
        case .invalidResponse:
            return PublicAPIError.invalidResponse
        case .network(let message):
            return PublicAPIError.network(message)
        case .writeFailed(let message):
            return PublicDownloadError.writeFailed(message)
        case .cancelled:
            return CancellationError()
        case .strictValidationFailed(let strictError):
            return strictError
        }
    }

    private static func fileSize(at url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func partialURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).downdone-part")
    }

    static func sidecarURL(for partialURL: URL) -> URL {
        partialURL.appendingPathExtension("json")
    }

    static func partialIdentity(
        publicKey: String,
        apiPath: String,
        expectedSize: Int64?,
        sha256: String?,
        md5: String?
    ) -> String {
        let sizeToken = expectedSize.map(String.init) ?? "unknown"
        let hashToken = normalizedHex(sha256) ?? normalizedHex(md5) ?? ""
        let raw = "\(publicKey)|\(apiPath)|\(sizeToken)|\(hashToken)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedHex(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func readSidecar(at url: URL) -> PublicPartialSidecar? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PublicPartialSidecar.self, from: data)
    }

    fileprivate static func writeSidecar(_ sidecar: PublicPartialSidecar, to url: URL) throws {
        let data = try JSONEncoder().encode(sidecar)
        do {
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            throw PublicDownloadError.writeFailed(error.localizedDescription)
        }
    }

    private static func removePartialAndSidecar(partialURL: URL, sidecarURL: URL) {
        try? FileManager.default.removeItem(at: partialURL)
        try? FileManager.default.removeItem(at: sidecarURL)
    }

    private static func matchesChecksums(
        at url: URL,
        expectedSHA256: String?,
        expectedMD5: String?
    ) -> Bool {
        (try? verifyChecksums(at: url, expectedSHA256: expectedSHA256, expectedMD5: expectedMD5)) == true
    }

    private static func verifyChecksums(
        at url: URL,
        expectedSHA256: String?,
        expectedMD5: String?
    ) throws -> Bool {
        let targetSHA256 = normalizedHex(expectedSHA256)
        let targetMD5 = normalizedHex(expectedMD5)
        guard targetSHA256 != nil || targetMD5 != nil else { return true }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw PublicDownloadError.checksumVerificationFailed(
                L10n.t("Failed to open file to compute SHA-256.")
            )
        }
        defer { try? handle.close() }

        var sha256Hasher = targetSHA256 != nil ? SHA256() : nil
        var md5Hasher = targetMD5 != nil ? Insecure.MD5() : nil

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 256 * 1024)
            } catch {
                throw PublicDownloadError.checksumVerificationFailed(
                    L10n.t("Read error during SHA-256 verification.")
                )
            }
            guard let chunk, !chunk.isEmpty else { break }
            sha256Hasher?.update(data: chunk)
            md5Hasher?.update(data: chunk)
        }

        if let targetSHA256, let sha256Hasher {
            let actual = sha256Hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if actual != targetSHA256 {
                return false
            }
        }
        if let targetMD5, let md5Hasher {
            let actual = md5Hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if actual != targetMD5 {
                return false
            }
        }
        return true
    }

    private static func finalize(
        partialURL: URL,
        sidecarURL: URL,
        destination: URL,
        allowOverwrite: Bool
    ) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            guard allowOverwrite else {
                throw PublicDownloadConflict.destinationExists
            }
            try manager.removeItem(at: destination)
        }
        try manager.moveItem(at: partialURL, to: destination)
        try? manager.removeItem(at: sidecarURL)
    }
}

private struct PublicPartialSidecar: Codable, Sendable {
    let identity: String
    var etag: String?
    var lastModified: String?
    var originHost: String? = nil
    var sha256: String? = nil
}

private final class SidecarStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sidecar: PublicPartialSidecar
    private let sidecarURL: URL

    init(sidecar: PublicPartialSidecar, sidecarURL: URL) {
        self.sidecar = sidecar
        self.sidecarURL = sidecarURL
    }

    func ifRangeValidator() -> String? {
        lock.lock()
        let etag = sidecar.etag
        let lastModified = sidecar.lastModified
        lock.unlock()

        if let etag, !etag.isEmpty, !etag.hasPrefix("W/"), !etag.hasPrefix("w/") {
            return etag
        }
        if let lastModified, !lastModified.isEmpty {
            return lastModified
        }
        return nil
    }

    func updateValidators(etag: String?, lastModified: String?, isFullReset: Bool) {
        lock.lock()
        if isFullReset {
            sidecar.etag = etag
            sidecar.lastModified = lastModified
        } else {
            if let etag { sidecar.etag = etag }
            if let lastModified { sidecar.lastModified = lastModified }
        }
        let snapshot = sidecar
        lock.unlock()
        try? PublicDownloadEngine.writeSidecar(snapshot, to: sidecarURL)
    }
}

private struct PlannedPublicFile {
    let apiPath: String
    let relativePath: String
    let size: Int64?
    let sha256: String?
    let md5: String?
}

private struct LocalPathAllocator {
    private var usedByDirectory: [String: Set<String>] = [:]

    mutating func allocate(parent: String, name: String) -> String {
        var used = usedByDirectory[parent, default: []]
        let localName = PublicURLPolicy.uniqueLocalName(name, usedNames: &used)
        usedByDirectory[parent] = used
        return parent.isEmpty ? localName : "\(parent)/\(localName)"
    }
}

private func normalizedAPIPath(_ path: String) -> String {
    if path.isEmpty { return "/" }
    return path.hasPrefix("/") ? path : "/" + path
}

private func joinedAPIPath(_ parent: String, _ name: String) -> String {
    let base = normalizedAPIPath(parent).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return base.isEmpty ? "/\(name)" : "/\(base)/\(name)"
}

enum PublicDownloadConflict: LocalizedError {
    case destinationExists

    var errorDescription: String? {
        switch self {
        case .destinationExists:
            L10n.t("File already exists. Download was not started without overwrite permission.")
        }
    }
}

enum PublicDownloadError: LocalizedError {
    case rangeNotSatisfiable
    case writeFailed(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case checksumMismatch(fileName: String)
    case checksumVerificationFailed(String)
    case emptyFile
    case exhaustedRetries

    var errorDescription: String? {
        switch self {
        case .rangeNotSatisfiable:
            L10n.t("The server did not allow resuming the download from the current position.")
        case .writeFailed(let details):
            L10n.f("Could not write file: %@", details)
        case .sizeMismatch(let expected, let actual):
            L10n.f("Downloaded file size mismatch: expected %lld, got %lld.", expected, actual)
        case .checksumMismatch(let fileName):
            L10n.f("SHA-256 checksum mismatch for file “%@”.", fileName)
        case .checksumVerificationFailed(let details):
            L10n.f("Downloaded file verification failed. %@", details)
        case .emptyFile:
            L10n.f("Downloaded file verification failed. %@", L10n.t("the file is empty."))
        case .exhaustedRetries:
            L10n.t("Could not download the file after several attempts.")
        }
    }
}

// MARK: - HTTP Range downloader

enum HTTPRangeDownloadError: Error, Sendable {
    case cancelled
    case network(String)
    case httpStatus(Int)
    case invalidResponse
    case redirectBlocked
    case writeFailed(String)
    case rangeNotSatisfiable
    case htmlResponse(Int)
    case strictValidationFailed(StrictResumeValidationError)
}

final class HTTPRangeDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let partialURL: URL
    private let expectedFileName: String
    private let expectedTotal: Int64?
    private let ifRangeValidator: String?
    private let strict206Resume: Bool
    private let pinnedValidator: String?
    private let isAllowedDownloadURL: @Sendable (URL) -> Bool
    private let onValidators: (@Sendable (String?, String?, Bool) -> Void)?
    private let onProgress: @Sendable (Int64) -> Void
    private var onWireProgress: (@Sendable (Int64, Int64) -> Void)?

    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var fileHandle: FileHandle?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var currentOffset: Int64 = 0
    private var networkBytesWritten: Int64 = 0
    private var expectedFinalSize: Int64?
    private var explicitlyReportedZeroLength = false
    private var completedBy416 = false
    private var responseAccepted = false
    private var isAttachmentResponse = false
    private var checkedInitialBytes = false
    private var initialOffsetForAttempt: Int64 = 0
    private var failure: Error?
    private var finished = false
    private var cancelled = false
    private var redirectCount = 0
    private var lastProgressAt = Date.distantPast

    var reportedZeroLength: Bool {
        lock.lock()
        defer { lock.unlock() }
        return explicitlyReportedZeroLength
    }

    var wireBytesReceived: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return networkBytesWritten
    }

    init(
        url: URL,
        partialURL: URL,
        expectedFileName: String? = nil,
        expectedTotal: Int64?,
        ifRangeValidator: String? = nil,
        strict206Resume: Bool = false,
        pinnedValidator: String? = nil,
        isAllowedDownloadURL: @escaping @Sendable (URL) -> Bool = PublicURLPolicy.isAllowedDownloadURL,
        onValidators: (@Sendable (String?, String?, Bool) -> Void)? = nil,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) throws {
        self.url = url
        self.partialURL = partialURL
        if let expectedFileName, !expectedFileName.isEmpty {
            self.expectedFileName = expectedFileName
        } else {
            let name = partialURL.lastPathComponent
            self.expectedFileName = name.hasSuffix(".downdone.part")
                ? String(name.dropLast(".downdone.part".count))
                : name
        }
        self.expectedTotal = expectedTotal
        self.ifRangeValidator = ifRangeValidator
        self.strict206Resume = strict206Resume
        self.pinnedValidator = pinnedValidator
        self.isAllowedDownloadURL = isAllowedDownloadURL
        self.onValidators = onValidators
        self.onProgress = onProgress
        super.init()

        if !FileManager.default.fileExists(atPath: partialURL.path) {
            let created = FileManager.default.createFile(
                atPath: partialURL.path,
                contents: Data(),
                attributes: [.posixPermissions: 0o600]
            )
            guard created else {
                throw HTTPRangeDownloadError.writeFailed(L10n.t("Could not create temporary file."))
            }
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: partialURL.path
        )
    }

    func setWireProgressHandler(_ handler: @escaping @Sendable (Int64, Int64) -> Void) {
        lock.lock()
        self.onWireProgress = handler
        lock.unlock()
    }

    func start() async throws -> Int64 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64, Error>) in
                do {
                    let handle = try FileHandle(forWritingTo: partialURL)
                    let offset = try handle.seekToEnd()
                    self.fileHandle = handle
                    self.currentOffset = Int64(offset)

                    if let expectedTotal, currentOffset > expectedTotal {
                        try handle.truncate(atOffset: 0)
                        try handle.seek(toOffset: 0)
                        currentOffset = 0
                    }

                    lock.lock()
                    self.continuation = continuation
                    let alreadyCancelled = self.cancelled
                    lock.unlock()

                    if alreadyCancelled {
                        finish(with: CancellationError())
                        return
                    }

                    startTask()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            cancel()
        }
    }

    private func startTask() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("DownDone/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if currentOffset > 0 {
            request.setValue("bytes=\(currentOffset)-", forHTTPHeaderField: "Range")
            if let ifRangeValidator, !ifRangeValidator.isEmpty {
                request.setValue(ifRangeValidator, forHTTPHeaderField: "If-Range")
            }
        }

        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
        onProgress(currentOffset)
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !isCancelled else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            failure = HTTPRangeDownloadError.invalidResponse
            completionHandler(.cancel)
            return
        }

        if let finalURL = http.url, !isAllowedDownloadURL(finalURL) {
            failure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(.cancel)
            return
        }

        let rawETag = http.value(forHTTPHeaderField: "ETag")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let etag = (rawETag?.isEmpty == false) ? rawETag : nil
        let rawLastModified = http.value(forHTTPHeaderField: "Last-Modified")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lastModified = (rawLastModified?.isEmpty == false) ? rawLastModified : nil
        let contentLength = Self.parseContentLength(http.value(forHTTPHeaderField: "Content-Length"))
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        let contentEncoding = http.value(forHTTPHeaderField: "Content-Encoding")
        let disposition = ContentDisposition.parse(http.value(forHTTPHeaderField: "Content-Disposition"))
        isAttachmentResponse = disposition?.isAttachment == true
        checkedInitialBytes = false
        initialOffsetForAttempt = currentOffset

        if let encError = DownloadLinkReplacementVerifier.validateContentEncoding(contentEncoding) {
            failure = HTTPRangeDownloadError.strictValidationFailed(encError)
            completionHandler(.cancel)
            return
        }

        if (200...299).contains(http.statusCode),
           CloudLinkErrorClassifier.isHTMLContentType(contentType),
           !isAttachmentResponse,
           !CloudLinkErrorClassifier.isHTMLExpectedFile(fileName: expectedFileName) {
            failure = HTTPRangeDownloadError.htmlResponse(http.statusCode)
            completionHandler(.cancel)
            return
        }

        switch http.statusCode {
        case 200:
            if strict206Resume && currentOffset > 0 {
                failure = HTTPRangeDownloadError.strictValidationFailed(.unexpectedHTTP200OnResume)
                completionHandler(.cancel)
                return
            }
            if currentOffset > 0 {
                do {
                    try fileHandle?.truncate(atOffset: 0)
                    try fileHandle?.seek(toOffset: 0)
                    currentOffset = 0
                    onProgress(0)
                } catch {
                    failure = HTTPRangeDownloadError.writeFailed(error.localizedDescription)
                    completionHandler(.cancel)
                    return
                }
            }
            expectedFinalSize = contentLength
            lock.lock()
            explicitlyReportedZeroLength = (contentLength == 0)
            lock.unlock()
            onValidators?(etag, lastModified, true)
            responseAccepted = true
            completionHandler(.allow)

        case 206:
            do {
                let resolvedTotal = try DownloadLinkReplacementVerifier.validateResumeHTTPResponse(
                    statusCode: 206,
                    currentOffset: currentOffset,
                    contentRangeHeader: http.value(forHTTPHeaderField: "Content-Range"),
                    contentLength: contentLength,
                    contentEncoding: contentEncoding,
                    responseRawETag: rawETag,
                    responseLastModified: lastModified,
                    pinnedValidator: pinnedValidator,
                    expectedTotal: expectedTotal,
                    strict206Only: strict206Resume
                )
                expectedFinalSize = resolvedTotal
            } catch let validationError as StrictResumeValidationError {
                failure = HTTPRangeDownloadError.strictValidationFailed(validationError)
                completionHandler(.cancel)
                return
            } catch {
                failure = HTTPRangeDownloadError.invalidResponse
                completionHandler(.cancel)
                return
            }
            if expectedFinalSize == 0 {
                lock.lock()
                explicitlyReportedZeroLength = true
                lock.unlock()
            }
            if etag != nil || lastModified != nil {
                onValidators?(etag, lastModified, false)
            }
            responseAccepted = true
            completionHandler(.allow)

        case 416:
            if let expectedTotal, currentOffset == expectedTotal {
                completedBy416 = true
                expectedFinalSize = expectedTotal
                responseAccepted = true
                completionHandler(.cancel)
            } else {
                failure = HTTPRangeDownloadError.rangeNotSatisfiable
                completionHandler(.cancel)
            }

        case 401, 403, 410, 404, 429, 500...599:
            failure = HTTPRangeDownloadError.httpStatus(http.statusCode)
            completionHandler(.cancel)

        case 300...399:
            failure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(.cancel)

        default:
            failure = HTTPRangeDownloadError.httpStatus(http.statusCode)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isCancelled, failure == nil, responseAccepted else { return }
        if !checkedInitialBytes {
            checkedInitialBytes = true
            if initialOffsetForAttempt == 0,
               !isAttachmentResponse,
               !CloudLinkErrorClassifier.isHTMLExpectedFile(fileName: expectedFileName),
               CloudLinkErrorClassifier.looksLikeHTMLPayload(data) {
                failure = HTTPRangeDownloadError.htmlResponse(200)
                dataTask.cancel()
                return
            }
        }
        guard let fileHandle else {
            failure = HTTPRangeDownloadError.writeFailed(L10n.t("File is closed."))
            dataTask.cancel()
            return
        }

        do {
            try fileHandle.write(contentsOf: data)
            currentOffset += Int64(data.count)
            lock.lock()
            networkBytesWritten += Int64(data.count)
            let wireSoFar = networkBytesWritten
            let wireHandler = onWireProgress
            lock.unlock()
            let now = Date()
            if now.timeIntervalSince(lastProgressAt) >= 0.2 {
                lastProgressAt = now
                onProgress(currentOffset)
                wireHandler?(currentOffset, wireSoFar)
            }
        } catch {
            failure = HTTPRangeDownloadError.writeFailed(error.localizedDescription)
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let failure {
            finish(with: failure)
            return
        }

        if let error {
            if completedBy416 && !isCancelled && (error as? URLError)?.code == .cancelled {
                // Expected cancellation triggered by HTTP 416 when partial already reached expectedTotal.
            } else if (error as? URLError)?.code == .cancelled || isCancelled {
                finish(with: CancellationError())
                return
            } else {
                finish(with: HTTPRangeDownloadError.network(error.localizedDescription))
                return
            }
        }

        if !responseAccepted {
            finish(with: HTTPRangeDownloadError.invalidResponse)
            return
        }

        if let expectedFinal = expectedFinalSize, currentOffset != expectedFinal {
            finish(with: HTTPRangeDownloadError.network(
                L10n.f("Downloaded file size mismatch: expected %lld, got %lld.", expectedFinal, currentOffset)
            ))
            return
        }

        onProgress(currentOffset)
        lock.lock()
        let wireHandler = onWireProgress
        let finalWire = networkBytesWritten
        lock.unlock()
        wireHandler?(currentOffset, finalWire)
        finish(with: nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url,
              isAllowedDownloadURL(targetURL),
              redirectCount < 5 else {
            failure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(nil)
            return
        }
        redirectCount += 1
        completionHandler(request)
    }

    private func finish(with error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let finalOffset = currentOffset
        let handle = fileHandle
        fileHandle = nil
        lock.unlock()

        try? handle?.close()
        session?.finishTasksAndInvalidate()
        session = nil

        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: finalOffset)
        }
    }

    private static func parseContentLength(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int64(trimmed), value >= 0 else { return nil }
        return value
    }

    private static func parseContentRange(_ value: String) -> (start: Int64, end: Int64?, total: Int64?)? {
        // bytes 0-1023/12345 or bytes 0-1023/*
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let remainder = trimmed.dropFirst("bytes ".count)
        let slashParts = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }

        let rangePart = slashParts[0].trimmingCharacters(in: .whitespaces)
        let totalPart = slashParts[1].trimmingCharacters(in: .whitespaces)
        guard rangePart != "*" else { return nil }

        let dashParts = rangePart.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard dashParts.count == 2,
              let start = Int64(dashParts[0].trimmingCharacters(in: .whitespaces)),
              start >= 0,
              let end = Int64(dashParts[1].trimmingCharacters(in: .whitespaces)),
              end >= start else {
            return nil
        }

        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else {
            guard let parsedTotal = Int64(totalPart), parsedTotal > end else { return nil }
            total = parsedTotal
        }
        return (start: start, end: end, total: total)
    }
}
