import Darwin
import Foundation
import zlib

struct ArchiveExtractionProgress: Sendable, Equatable {
    let networkBytesReceived: Int64
    let networkBytesTotal: Int64
    let decompressedBytesWritten: Int64
    let decompressedBytesTotal: Int64
    let completedFiles: Int
    let totalFiles: Int
    let currentEntryName: String?
}

struct ArchiveExtractedFileResult: Sendable, Equatable {
    let entry: ArchiveEntry
    let destinationURL: URL
    let relativePath: String
    let bytesWritten: UInt64
    let crc32Verified: Bool
    let reusedExisting: Bool
}

struct ArchiveExtractionBatchResult: Sendable {
    let extractedFiles: [ArchiveExtractedFileResult]
    let metrics: TransferMetrics
}

/// Coordinates bounded concurrent range reads (max 3), single-flight deduplication,
/// LFH verification, streaming STORE/raw DEFLATE decompression, ZIP-bomb guards,
/// CRC32/size/version verification, and atomic destination-volume writes.
actor ArchiveRangeFetchCoordinator {
    private let reader: RemoteFileReader
    private let maxConcurrent: Int
    private var activeCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight: [String: Task<RemoteReadResult, Error>] = [:]

    init(reader: RemoteFileReader, maxConcurrent: Int = ArchiveConstants.maxConcurrentRangeRequests) {
        self.reader = reader
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func fetchRange(
        target: RemoteFileTarget,
        offset: Int64,
        length: Int,
        expectedVersion: RemoteVersionToken,
        expectedTotalSize: Int64
    ) async throws -> RemoteReadResult {
        let key = "\(offset):\(length):\(expectedVersion.value)"
        if let existing = inFlight[key] {
            return try await existing.value
        }

        await acquireSlot()
        let task = Task<RemoteReadResult, Error> {
            defer { Task { self.releaseSlot(forKey: key) } }
            return try await self.reader.readRange(
                target,
                offset: offset,
                length: length,
                maxBytes: max(length, 4096),
                allowEvictedPlaceholderRead: false,
                expectedVersion: expectedVersion,
                expectedTotalSize: expectedTotalSize,
                requireExactPartial: offset > 0
            )
        }
        inFlight[key] = task
        do {
            return try await task.value
        } catch {
            inFlight.removeValue(forKey: key)
            throw error
        }
    }

    private func acquireSlot() async {
        while activeCount >= maxConcurrent {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        activeCount += 1
    }

    private func releaseSlot(forKey key: String) {
        inFlight.removeValue(forKey: key)
        activeCount = max(0, activeCount - 1)
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

final class ArchiveExtractionEngine: @unchecked Sendable {
    private let reader: RemoteFileReader
    private let maxSingleFileBytes: UInt64
    private let chunkSize: Int

    init(
        reader: RemoteFileReader = RemoteFileReader(),
        maxSingleFileBytes: UInt64 = ArchiveConstants.maxSingleEntryExtractBytes,
        chunkSize: Int = ArchiveConstants.streamBufferBytes
    ) {
        self.reader = reader
        self.maxSingleFileBytes = maxSingleFileBytes
        self.chunkSize = max(64 * 1024, min(chunkSize, ArchiveConstants.streamBufferBytes))
    }

    func extract(
        index: ArchiveIndex,
        entries: [ArchiveEntry],
        target: RemoteFileTarget,
        destinationRoot: URL,
        allowOverwrite: Bool,
        reuseVerifiedExistingOnResume: Bool = false,
        indexCache: ArchiveIndexCache? = .shared,
        destinationVerifier: (@Sendable () async throws -> Void)? = nil,
        onProgress: (@Sendable (ArchiveExtractionProgress) -> Void)? = nil
    ) async throws -> ArchiveExtractionBatchResult {
        try Task.checkCancellation()
        if let destinationVerifier {
            try await destinationVerifier()
        }

        // Pre-flight version check before any destination writes
        do {
            let currentMeta = try await reader.stat(target)
            guard currentMeta.versionToken.matches(index.versionToken),
                  currentMeta.size == Int64(index.fileSize) else {
                if let indexCache { await indexCache.invalidate(target: target) }
                throw ArchiveError.versionMismatch(
                    expected: index.versionToken.value,
                    actual: currentMeta.versionToken.value
                )
            }
        } catch let err as ArchiveError {
            throw err
        } catch let err as PreviewError {
            if case .versionMismatch = err, let indexCache {
                await indexCache.invalidate(target: target)
            }
            throw ZIPArchiveReader.mapPreviewError(err)
        }

        let canonicalDestRoot = try SecureFiles.canonicalPath(destinationRoot.path)
        let rootURL = URL(fileURLWithPath: canonicalDestRoot, isDirectory: true)
        var rootStat = Darwin.stat()
        guard lstat(rootURL.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR,
              (rootStat.st_mode & S_IFMT) != S_IFLNK else {
            throw ArchiveError.unsafePath(destinationRoot.path)
        }

        // Validate ALL paths and entry flags BEFORE touching disk or network
        struct PlannedItem {
            let entry: ArchiveEntry
            let relativeComponents: [String]
            let destinationURL: URL
        }
        var planned: [PlannedItem] = []
        var usedLowerPaths = Set<String>()

        for entry in entries {
            try Task.checkCancellation()
            if entry.isSymlink {
                throw ArchiveError.symlinkUnsupported(entry.rawDecodedPath)
            }
            if entry.isEncrypted {
                throw ArchiveError.encryptedArchive(entry.name)
            }
            if !entry.isDirectory && !entry.isMethodSupported {
                throw ArchiveError.unsupportedCompression(method: entry.compressionMethod, entryName: entry.name)
            }
            if !entry.isDirectory && entry.uncompressedSize > maxSingleFileBytes {
                throw ArchiveError.zipBombDetected(declared: entry.uncompressedSize, actual: maxSingleFileBytes)
            }

            let rawComponents = try ArchivePathPolicy.validateRelativePath(
                rawPath: entry.rawDecodedPath,
                isDirectory: entry.isDirectory,
                isSymlink: entry.isSymlink
            )
            let uniqueComponents = entry.isDirectory
                ? rawComponents
                : ArchivePathPolicy.deduplicateCaseInsensitivePath(rawComponents, usedLowerPaths: &usedLowerPaths)
            let destURL = try ArchivePathPolicy.resolveAndVerifyNoSymlinks(
                components: uniqueComponents,
                inside: rootURL
            )
            planned.append(PlannedItem(entry: entry, relativeComponents: uniqueComponents, destinationURL: destURL))
        }

        let totalNetwork = planned.reduce(Int64(0)) { $0 + ($1.entry.isDirectory ? 0 : Int64($1.entry.compressedSize)) }
        let totalUncompressed = planned.reduce(Int64(0)) { $0 + ($1.entry.isDirectory ? 0 : Int64($1.entry.uncompressedSize)) }
        let totalFiles = planned.reduce(0) { $0 + ($1.entry.isDirectory ? 0 : 1) }

        var metrics = TransferMetrics()
        var networkReceived: Int64 = 0
        var writtenTotal: Int64 = 0
        var completedFiles = 0
        var extractedResults: [ArchiveExtractedFileResult] = []

        let zipReader = ZIPArchiveReader(reader: reader)
        let coordinator = ArchiveRangeFetchCoordinator(reader: reader, maxConcurrent: ArchiveConstants.maxConcurrentRangeRequests)

        for item in planned {
            try Task.checkCancellation()
            if let destinationVerifier {
                try await destinationVerifier()
            }
            let entry = item.entry

            if entry.isDirectory {
                try FileManager.default.createDirectory(at: item.destinationURL, withIntermediateDirectories: true)
                continue
            }

            let parentDir = item.destinationURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Resume / integrity skip check: ONLY reuse existing file if exact size & CRC32 match!
            if (reuseVerifiedExistingOnResume || !allowOverwrite),
               Self.verifyExistingFile(at: item.destinationURL, entry: entry) {
                completedFiles += 1
                writtenTotal += Int64(entry.uncompressedSize)
                extractedResults.append(
                    ArchiveExtractedFileResult(
                        entry: entry,
                        destinationURL: item.destinationURL,
                        relativePath: item.relativeComponents.joined(separator: "/"),
                        bytesWritten: entry.uncompressedSize,
                        crc32Verified: true,
                        reusedExisting: true
                    )
                )
                onProgress?(
                    ArchiveExtractionProgress(
                        networkBytesReceived: networkReceived,
                        networkBytesTotal: totalNetwork,
                        decompressedBytesWritten: writtenTotal,
                        decompressedBytesTotal: totalUncompressed,
                        completedFiles: completedFiles,
                        totalFiles: totalFiles,
                        currentEntryName: entry.name
                    )
                )
                continue
            }

            if !allowOverwrite && FileManager.default.fileExists(atPath: item.destinationURL.path) {
                // Skip conflicting file without downloading remote compressed bytes.
                continue
            }

            let tempURL = parentDir.appendingPathComponent(".downdone-part-\(UUID().uuidString).tmp", isDirectory: false)
            defer {
                try? FileManager.default.removeItem(at: tempURL)
            }

            // Re-verify parent chain has no symlinks before opening temp file
            _ = try ArchivePathPolicy.resolveAndVerifyNoSymlinks(
                components: item.relativeComponents,
                inside: rootURL
            )

            // Resolve Local File Header to obtain exact compressed payload start offset
            let dataOffset: UInt64
            if let known = entry.dataOffset {
                dataOffset = known
            } else {
                do {
                    dataOffset = try await zipReader.resolveDataOffset(
                        for: entry,
                        target: target,
                        expectedVersion: index.versionToken,
                        fileSize: index.fileSize,
                        metrics: &metrics
                    )
                } catch let err as ArchiveError {
                    if case .versionMismatch = err, let indexCache {
                        await indexCache.invalidate(target: target)
                    }
                    throw err
                }
            }

            let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard fd >= 0 else {
                throw ArchiveError.offlineOrUnavailable(String(cString: strerror(errno)))
            }
            var closedFD = false
            defer {
                if !closedFD { close(fd) }
            }

            var crc: uLong = zlib.crc32(0, nil, 0)
            var totalDecompressed: UInt64 = 0

            if entry.compressedSize == 0 {
                // 0-byte file
                guard entry.uncompressedSize == 0 else {
                    throw ArchiveError.sizeMismatch(entry: entry.name, expected: entry.uncompressedSize, actual: 0)
                }
            } else if entry.compressionMethod == 0 {
                // STORE streaming
                var cursor = dataOffset
                var remaining = entry.compressedSize
                while remaining > 0 {
                    try Task.checkCancellation()
                    let sliceLen = Int(min(remaining, UInt64(chunkSize)))
                    let slice = try await fetchVerifiedRange(
                        coordinator: coordinator,
                        target: target,
                        offset: cursor,
                        length: sliceLen,
                        expectedVersion: index.versionToken,
                        fileSize: index.fileSize,
                        indexCache: indexCache,
                        metrics: &metrics
                    )
                    networkReceived += slice.bytesTransferred
                    let chunk = slice.data
                    totalDecompressed += UInt64(chunk.count)
                    if totalDecompressed > entry.uncompressedSize || totalDecompressed > maxSingleFileBytes {
                        throw ArchiveError.zipBombDetected(declared: entry.uncompressedSize, actual: totalDecompressed)
                    }
                    crc = chunk.withUnsafeBytes { raw in
                        guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return crc }
                        return zlib.crc32(crc, ptr, uInt(raw.count))
                    }
                    try writeAllPOSIX(fd: fd, data: chunk)

                    cursor += UInt64(chunk.count)
                    remaining -= UInt64(chunk.count)

                    onProgress?(
                        ArchiveExtractionProgress(
                            networkBytesReceived: networkReceived,
                            networkBytesTotal: totalNetwork,
                            decompressedBytesWritten: writtenTotal + Int64(totalDecompressed),
                            decompressedBytesTotal: totalUncompressed,
                            completedFiles: completedFiles,
                            totalFiles: totalFiles,
                            currentEntryName: entry.name
                        )
                    )
                }
            } else {
                // Raw DEFLATE (method 8) streaming via zlib with -MAX_WBITS
                var zStream = z_stream()
                let initStatus = inflateInit2_(&zStream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                guard initStatus == Z_OK else {
                    throw ArchiveError.corruptedArchive("Unable to initialize DEFLATE decoder for \(entry.name).")
                }
                defer { inflateEnd(&zStream) }

                var cursor = dataOffset
                var remaining = entry.compressedSize
                var outBuffer = [UInt8](repeating: 0, count: min(chunkSize, 512 * 1024))
                var reachedStreamEnd = false

                while remaining > 0 && !reachedStreamEnd {
                    try Task.checkCancellation()
                    let sliceLen = Int(min(remaining, UInt64(chunkSize)))
                    let slice = try await fetchVerifiedRange(
                        coordinator: coordinator,
                        target: target,
                        offset: cursor,
                        length: sliceLen,
                        expectedVersion: index.versionToken,
                        fileSize: index.fileSize,
                        indexCache: indexCache,
                        metrics: &metrics
                    )
                    networkReceived += slice.bytesTransferred

                    let inputData = slice.data
                    cursor += UInt64(inputData.count)
                    remaining -= UInt64(inputData.count)

                    try inputData.withUnsafeBytes { rawIn in
                        guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
                        zStream.next_in = UnsafeMutablePointer(mutating: baseIn)
                        zStream.avail_in = uInt(rawIn.count)

                        while zStream.avail_in > 0 && !reachedStreamEnd {
                            try Task.checkCancellation()
                            let outCount = outBuffer.count
                            let status = outBuffer.withUnsafeMutableBytes { rawOut -> Int32 in
                                zStream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                                zStream.avail_out = uInt(outCount)
                                return inflate(&zStream, Z_NO_FLUSH)
                            }

                            let produced = outCount - Int(zStream.avail_out)
                            if produced > 0 {
                                totalDecompressed += UInt64(produced)
                                if totalDecompressed > entry.uncompressedSize || totalDecompressed > maxSingleFileBytes {
                                    throw ArchiveError.zipBombDetected(declared: entry.uncompressedSize, actual: totalDecompressed)
                                }
                                let producedData = Data(outBuffer.prefix(produced))
                                crc = producedData.withUnsafeBytes { rawChunk in
                                    guard let ptr = rawChunk.bindMemory(to: Bytef.self).baseAddress else { return crc }
                                    return zlib.crc32(crc, ptr, uInt(rawChunk.count))
                                }
                                try writeAllPOSIX(fd: fd, data: producedData)
                            }

                            if status == Z_STREAM_END {
                                reachedStreamEnd = true
                                break
                            }
                            if status != Z_OK && status != Z_BUF_ERROR {
                                throw ArchiveError.corruptedArchive("DEFLATE stream error (\(status)) for \(entry.name).")
                            }
                            if zStream.avail_out > 0 && zStream.avail_in == 0 {
                                break
                            }
                        }
                    }

                    onProgress?(
                        ArchiveExtractionProgress(
                            networkBytesReceived: networkReceived,
                            networkBytesTotal: totalNetwork,
                            decompressedBytesWritten: writtenTotal + Int64(totalDecompressed),
                            decompressedBytesTotal: totalUncompressed,
                            completedFiles: completedFiles,
                            totalFiles: totalFiles,
                            currentEntryName: entry.name
                        )
                    )
                }
            }

            guard totalDecompressed == entry.uncompressedSize else {
                throw ArchiveError.sizeMismatch(entry: entry.name, expected: entry.uncompressedSize, actual: totalDecompressed)
            }
            let actualCRC = UInt32(crc & 0xFFFF_FFFF)
            guard actualCRC == entry.crc32 else {
                throw ArchiveError.crcMismatch(entry: entry.name, expected: entry.crc32, actual: actualCRC)
            }

            close(fd)
            closedFD = true
            if let destinationVerifier {
                try await destinationVerifier()
            }

            // The last chunk or destination check can coincide with cancellation.
            try Task.checkCancellation()

            // Atomic destination publish on the same filesystem
            if FileManager.default.fileExists(atPath: item.destinationURL.path) {
                if allowOverwrite {
                    _ = try FileManager.default.replaceItemAt(item.destinationURL, withItemAt: tempURL)
                } else {
                    try FileManager.default.removeItem(at: tempURL)
                }
            } else {
                try FileManager.default.moveItem(at: tempURL, to: item.destinationURL)
            }

            completedFiles += 1
            writtenTotal += Int64(totalDecompressed)
            extractedResults.append(
                ArchiveExtractedFileResult(
                    entry: entry,
                    destinationURL: item.destinationURL,
                    relativePath: item.relativeComponents.joined(separator: "/"),
                    bytesWritten: totalDecompressed,
                    crc32Verified: true,
                    reusedExisting: false
                )
            )
            onProgress?(
                ArchiveExtractionProgress(
                    networkBytesReceived: networkReceived,
                    networkBytesTotal: totalNetwork,
                    decompressedBytesWritten: writtenTotal,
                    decompressedBytesTotal: totalUncompressed,
                    completedFiles: completedFiles,
                    totalFiles: totalFiles,
                    currentEntryName: entry.name
                )
            )
        }

        return ArchiveExtractionBatchResult(extractedFiles: extractedResults, metrics: metrics)
    }

    static func verifyExistingFile(at url: URL, entry: ArchiveEntry) -> Bool {
        var lst = Darwin.stat()
        guard lstat(url.path, &lst) == 0,
              (lst.st_mode & S_IFMT) == S_IFREG,
              UInt64(lst.st_size) == entry.uncompressedSize else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        var crc: uLong = zlib.crc32(0, nil, 0)
        while true {
            let chunk = (try? handle.read(upToCount: 512 * 1024)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            crc = chunk.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return crc }
                return zlib.crc32(crc, ptr, uInt(raw.count))
            }
        }
        return UInt32(crc & 0xFFFF_FFFF) == entry.crc32
    }

    private func fetchVerifiedRange(
        coordinator: ArchiveRangeFetchCoordinator,
        target: RemoteFileTarget,
        offset: UInt64,
        length: Int,
        expectedVersion: RemoteVersionToken,
        fileSize: UInt64,
        indexCache: ArchiveIndexCache?,
        metrics: inout TransferMetrics
    ) async throws -> RemoteReadResult {
        guard let signedOffset = Int64(exactly: offset),
              let signedTotal = Int64(exactly: fileSize) else {
            throw ArchiveError.corruptedArchive("64-bit offset exceeds Int64 range.")
        }
        metrics.requestsCount += 1
        metrics.rangeBytesRequested += Int64(length)
        do {
            let res = try await coordinator.fetchRange(
                target: target,
                offset: signedOffset,
                length: length,
                expectedVersion: expectedVersion,
                expectedTotalSize: signedTotal
            )
            metrics.bytesTransferred += res.bytesTransferred
            guard res.data.count == length else {
                throw ArchiveError.corruptedArchive("Range slice truncated (\(res.data.count) != \(length)).")
            }
            return res
        } catch let err as PreviewError {
            if case .versionMismatch = err, let indexCache {
                await indexCache.invalidate(target: target)
            }
            throw ZIPArchiveReader.mapPreviewError(err)
        }
    }

    private func writeAllPOSIX(fd: Int32, data: Data) throws {
        if data.isEmpty { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ArchiveError.offlineOrUnavailable(String(cString: strerror(errno)))
                }
                written += n
            }
        }
    }

    /// Streams a single verified archive entry directly into memory for bounded preview (25/50 MiB).
    func extractEntryData(
        index: ArchiveIndex,
        entry: ArchiveEntry,
        target: RemoteFileTarget,
        maxUncompressedBytes: UInt64,
        indexCache: ArchiveIndexCache? = .shared
    ) async throws -> (data: Data, bytesTransferred: Int64) {
        try Task.checkCancellation()
        guard !entry.isDirectory else {
            throw ArchiveError.unsupportedCompression(method: entry.compressionMethod, entryName: entry.name)
        }
        guard !entry.isSymlink else {
            throw ArchiveError.symlinkUnsupported(entry.rawDecodedPath)
        }
        guard !entry.isEncrypted else {
            throw ArchiveError.encryptedArchive(entry.name)
        }
        guard entry.isMethodSupported else {
            throw ArchiveError.unsupportedCompression(method: entry.compressionMethod, entryName: entry.name)
        }
        let allowedCap = min(maxSingleFileBytes, maxUncompressedBytes)
        guard entry.uncompressedSize <= allowedCap else {
            throw ArchiveError.zipBombDetected(declared: entry.uncompressedSize, actual: allowedCap)
        }

        // Verify archive version before reading compressed entry payload
        do {
            let currentMeta = try await reader.stat(target)
            guard currentMeta.versionToken.matches(index.versionToken),
                  currentMeta.size == Int64(index.fileSize) else {
                if let indexCache { await indexCache.invalidate(target: target) }
                throw ArchiveError.versionMismatch(
                    expected: index.versionToken.value,
                    actual: currentMeta.versionToken.value
                )
            }
        } catch let err as ArchiveError {
            throw err
        } catch let err as PreviewError {
            if case .versionMismatch = err, let indexCache {
                await indexCache.invalidate(target: target)
            }
            throw ZIPArchiveReader.mapPreviewError(err)
        }

        let zipReader = ZIPArchiveReader(reader: reader)
        let coordinator = ArchiveRangeFetchCoordinator(reader: reader, maxConcurrent: ArchiveConstants.maxConcurrentRangeRequests)
        var metrics = TransferMetrics()

        let dataOffset: UInt64
        if let known = entry.dataOffset {
            dataOffset = known
        } else {
            do {
                dataOffset = try await zipReader.resolveDataOffset(
                    for: entry,
                    target: target,
                    expectedVersion: index.versionToken,
                    fileSize: index.fileSize,
                    metrics: &metrics
                )
            } catch let err as ArchiveError {
                if case .versionMismatch = err, let indexCache {
                    await indexCache.invalidate(target: target)
                }
                throw err
            }
        }

        var output = Data()
        if let cap = Int(exactly: entry.uncompressedSize), cap <= 8 * 1024 * 1024 {
            output.reserveCapacity(cap)
        }
        var crc: uLong = zlib.crc32(0, nil, 0)
        var totalDecompressed: UInt64 = 0

        if entry.compressedSize == 0 {
            guard entry.uncompressedSize == 0 else {
                throw ArchiveError.sizeMismatch(entry: entry.name, expected: entry.uncompressedSize, actual: 0)
            }
        } else if entry.compressionMethod == 0 {
            var cursor = dataOffset
            var remaining = entry.compressedSize
            while remaining > 0 {
                try Task.checkCancellation()
                let sliceLen = Int(min(remaining, UInt64(chunkSize)))
                let slice = try await fetchVerifiedRange(
                    coordinator: coordinator,
                    target: target,
                    offset: cursor,
                    length: sliceLen,
                    expectedVersion: index.versionToken,
                    fileSize: index.fileSize,
                    indexCache: indexCache,
                    metrics: &metrics
                )
                let chunk = slice.data
                totalDecompressed += UInt64(chunk.count)
                if totalDecompressed > entry.uncompressedSize || totalDecompressed > allowedCap {
                    throw ArchiveError.zipBombDetected(declared: entry.uncompressedSize, actual: totalDecompressed)
                }
                crc = chunk.withUnsafeBytes { raw in
                    guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return crc }
                    return zlib.crc32(crc, ptr, uInt(raw.count))
                }
                output.append(chunk)
                cursor += UInt64(sliceLen)
                remaining -= UInt64(sliceLen)
            }
        } else if entry.compressionMethod == 8 {
            var zStream = z_stream()
            let initRC = inflateInit2_(&zStream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initRC == Z_OK else {
                throw ArchiveError.corruptedArchive("inflateInit2_ failed (\(initRC))")
            }
            defer { inflateEnd(&zStream) }

            var outBuffer = [UInt8](repeating: 0, count: 256 * 1024)
            var cursor = dataOffset
            var remaining = entry.compressedSize
            var reachedStreamEnd = false

            while remaining > 0 && !reachedStreamEnd {
                try Task.checkCancellation()
                let sliceLen = Int(min(remaining, UInt64(chunkSize)))
                let slice = try await fetchVerifiedRange(
                    coordinator: coordinator,
                    target: target,
                    offset: cursor,
                    length: sliceLen,
                    expectedVersion: index.versionToken,
                    fileSize: index.fileSize,
                    indexCache: indexCache,
                    metrics: &metrics
                )
                cursor += UInt64(sliceLen)
                remaining -= UInt64(sliceLen)

                let inputData = slice.data
                try inputData.withUnsafeBytes { rawIn in
                    guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
                    zStream.next_in = UnsafeMutablePointer(mutating: baseIn)
                    zStream.avail_in = uInt(rawIn.count)

                    while zStream.avail_in > 0 && !reachedStreamEnd {
                        try Task.checkCancellation()
                        let outCount = outBuffer.count
                        let status = outBuffer.withUnsafeMutableBytes { rawOut -> Int32 in
                            zStream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                            zStream.avail_out = uInt(outCount)
                            return inflate(&zStream, Z_NO_FLUSH)
                        }

                        let produced = outCount - Int(zStream.avail_out)
                        if produced > 0 {
                            totalDecompressed += UInt64(produced)
                            if totalDecompressed > entry.uncompressedSize || totalDecompressed > allowedCap {
                                throw ArchiveError.zipBombDetected(declared: entry.uncompressedSize, actual: totalDecompressed)
                            }
                            let producedData = Data(outBuffer.prefix(produced))
                            crc = producedData.withUnsafeBytes { rawChunk in
                                guard let ptr = rawChunk.bindMemory(to: Bytef.self).baseAddress else { return crc }
                                return zlib.crc32(crc, ptr, uInt(rawChunk.count))
                            }
                            output.append(producedData)
                        }

                        if status == Z_STREAM_END {
                            reachedStreamEnd = true
                            break
                        }
                        if status != Z_OK && status != Z_BUF_ERROR {
                            throw ArchiveError.corruptedArchive("DEFLATE stream error (\(status)) for \(entry.name).")
                        }
                        if zStream.avail_out > 0 && zStream.avail_in == 0 {
                            break
                        }
                    }
                }
            }
        } else {
            throw ArchiveError.unsupportedCompression(method: entry.compressionMethod, entryName: entry.name)
        }

        guard totalDecompressed == entry.uncompressedSize else {
            throw ArchiveError.sizeMismatch(entry: entry.name, expected: entry.uncompressedSize, actual: totalDecompressed)
        }
        let actualCRC = UInt32(crc & 0xFFFF_FFFF)
        guard actualCRC == entry.crc32 else {
            throw ArchiveError.crcMismatch(entry: entry.name, expected: entry.crc32, actual: actualCRC)
        }

        return (output, metrics.bytesTransferred)
    }
}
