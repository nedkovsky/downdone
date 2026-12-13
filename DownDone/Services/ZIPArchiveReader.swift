import Foundation

/// Range-based ZIP and ZIP64 archive reader implementing PKWARE APPNOTE.TXT.
/// Reads only the archive tail, ZIP64 Locator/EOCD (when outside tail), Central Directory,
/// and per-entry Local File Headers as needed — never downloads the full archive.
final class ZIPArchiveReader: ArchiveReader, @unchecked Sendable {
    let format: ArchiveFormat = .zip
    private let reader: RemoteFileReader

    init(reader: RemoteFileReader = RemoteFileReader()) {
        self.reader = reader
    }

    func openIndex(
        target: RemoteFileTarget,
        archiveName: String,
        encoding: ArchiveFilenameEncoding = .auto,
        cache: ArchiveIndexCache? = .shared,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> ArchiveOpenResult {
        try Task.checkCancellation()

        let meta: RemoteFileMetadata
        do {
            meta = try await reader.probeArchiveCapabilities(target)
        } catch let err as PreviewError {
            throw Self.mapPreviewError(err)
        }

        guard meta.capabilities.supportsSelectiveArchiveRead,
              let signedSize = meta.size,
              signedSize >= 22 else {
            if let s = meta.size, s < 22 {
                throw ArchiveError.notAZipArchive
            }
            let reason = meta.capabilities.reason ?? L10n.t("This storage does not support verified partial archive reads.")
            throw ArchiveError.unsupportedSource(size: meta.size, reason: reason)
        }

        let fileSize = UInt64(signedSize)
        let versionToken = meta.versionToken

        if let cache, let cachedIndex = await cache.get(target: target, versionToken: versionToken, encoding: encoding) {
            return ArchiveOpenResult(
                index: cachedIndex,
                metrics: TransferMetrics(),
                loadedFromCache: true
            )
        }

        var metrics = TransferMetrics()
        let tailLen = Int(min(fileSize, UInt64(ArchiveConstants.initialTailReadBytes)))
        let tailOffset = fileSize - UInt64(tailLen)

        let tailData = try await readExactSlice(
            target: target,
            offset: tailOffset,
            length: tailLen,
            expectedVersion: versionToken,
            expectedTotalSize: signedSize,
            metrics: &metrics
        )
        progress?(metrics.bytesTransferred, nil)

        guard let eocdLocalOffset = findEOCD(in: tailData, tailOffset: tailOffset) else {
            throw ArchiveError.notAZipArchive
        }

        let diskNumber = readU16(tailData, eocdLocalOffset + 4)
        let cdStartDisk = readU16(tailData, eocdLocalOffset + 6)
        let entriesOnDisk16 = readU16(tailData, eocdLocalOffset + 8)
        let totalEntries16 = readU16(tailData, eocdLocalOffset + 10)
        let cdSize32 = readU32(tailData, eocdLocalOffset + 12)
        let cdOffset32 = readU32(tailData, eocdLocalOffset + 16)
        let commentLen = Int(readU16(tailData, eocdLocalOffset + 20))

        let commentRangeStart = eocdLocalOffset + 22
        let commentRangeEnd = commentRangeStart + commentLen
        let commentData = commentRangeEnd <= tailData.count
            ? tailData.subdata(in: commentRangeStart..<commentRangeEnd)
            : Data()
        let archiveComment = String(data: commentData, encoding: .utf8)
            ?? String(data: commentData, encoding: .isoLatin1)
            ?? ""

        if (diskNumber != 0xFFFF && diskNumber != 0)
            || (cdStartDisk != 0xFFFF && cdStartDisk != 0)
            || (entriesOnDisk16 != 0xFFFF && totalEntries16 != 0xFFFF && entriesOnDisk16 != totalEntries16) {
            throw ArchiveError.multiVolumeUnsupported
        }

        let eocdAbsOffset = tailOffset + UInt64(eocdLocalOffset)
        var isZip64 = false
        var totalEntries: UInt64 = UInt64(totalEntries16)
        var cdSize: UInt64 = UInt64(cdSize32)
        var cdOffset: UInt64 = UInt64(cdOffset32)

        let needsZip64Hint = diskNumber == 0xFFFF
            || cdStartDisk == 0xFFFF
            || entriesOnDisk16 == 0xFFFF
            || totalEntries16 == 0xFFFF
            || cdSize32 == 0xFFFF_FFFF
            || cdOffset32 == 0xFFFF_FFFF

        // Check for ZIP64 End of Central Directory Locator (20 bytes right before EOCD)
        var locatorData: Data?
        if eocdAbsOffset >= 20 {
            if eocdLocalOffset >= 20 {
                let slice = tailData.subdata(in: (eocdLocalOffset - 20)..<eocdLocalOffset)
                if readU32(slice, 0) == 0x0706_4B50 {
                    locatorData = slice
                }
            } else if needsZip64Hint {
                let slice = try await readExactSlice(
                    target: target,
                    offset: eocdAbsOffset - 20,
                    length: 20,
                    expectedVersion: versionToken,
                    expectedTotalSize: signedSize,
                    metrics: &metrics
                )
                if slice.count == 20 && readU32(slice, 0) == 0x0706_4B50 {
                    locatorData = slice
                }
            }
        }

        if let loc = locatorData {
            isZip64 = true
            let z64Disk = readU32(loc, 4)
            let z64EocdOffset = readU64(loc, 8)
            let totalDisks = readU32(loc, 16)
            guard totalDisks <= 1, z64Disk == 0 else {
                throw ArchiveError.multiVolumeUnsupported
            }
            guard let endZ64 = safeAdd(z64EocdOffset, 56), endZ64 <= fileSize else {
                throw ArchiveError.corruptedArchive("ZIP64 EOCD offset is out of archive bounds.")
            }

            let z64Header: Data
            if z64EocdOffset >= tailOffset && endZ64 <= fileSize {
                let localStart = Int(z64EocdOffset - tailOffset)
                z64Header = tailData.subdata(in: localStart..<(localStart + 56))
            } else {
                z64Header = try await readExactSlice(
                    target: target,
                    offset: z64EocdOffset,
                    length: 56,
                    expectedVersion: versionToken,
                    expectedTotalSize: signedSize,
                    metrics: &metrics
                )
            }
            guard z64Header.count == 56, readU32(z64Header, 0) == 0x0606_4B50 else {
                throw ArchiveError.corruptedArchive("Missing or invalid ZIP64 EOCD signature.")
            }
            let zDisk = readU32(z64Header, 16)
            let zCDDisk = readU32(z64Header, 20)
            let zEntriesOnDisk = readU64(z64Header, 24)
            let zTotalEntries = readU64(z64Header, 32)
            let zCDSize = readU64(z64Header, 40)
            let zCDOffset = readU64(z64Header, 48)
            guard zDisk == 0, zCDDisk == 0, zEntriesOnDisk == zTotalEntries else {
                throw ArchiveError.multiVolumeUnsupported
            }
            totalEntries = zTotalEntries
            cdSize = zCDSize
            cdOffset = zCDOffset
        } else if needsZip64Hint {
            throw ArchiveError.corruptedArchive("ZIP64 sentinel detected without valid ZIP64 Locator.")
        }

        // Strict bounds checks BEFORE reading or allocating Central Directory
        guard totalEntries <= UInt64(ArchiveConstants.maxEntriesCount) else {
            throw ArchiveError.tooManyEntries(count: Int(min(totalEntries, UInt64(Int.max))), limit: ArchiveConstants.maxEntriesCount)
        }
        guard cdSize <= UInt64(ArchiveConstants.maxCatalogMemoryBytes) else {
            throw ArchiveError.catalogTooLarge(bytes: Int64(min(cdSize, UInt64(Int64.max))), limit: ArchiveConstants.maxCatalogMemoryBytes)
        }
        guard let cdEnd = safeAdd(cdOffset, cdSize), cdEnd <= eocdAbsOffset, cdEnd <= fileSize else {
            throw ArchiveError.corruptedArchive("Central Directory bounds exceed archive size.")
        }

        // Read Central Directory (reuse already fetched tail buffer when possible!)
        let cdData: Data
        if cdSize == 0 {
            cdData = Data()
        } else if cdOffset >= tailOffset && cdEnd <= fileSize {
            let localStart = Int(cdOffset - tailOffset)
            let localEnd = localStart + Int(cdSize)
            cdData = tailData.subdata(in: localStart..<localEnd)
        } else {
            var assembled = Data()
            assembled.reserveCapacity(Int(cdSize))
            var cursor = cdOffset
            var remaining = cdSize
            while remaining > 0 {
                try Task.checkCancellation()
                let chunkLen = Int(min(remaining, UInt64(ArchiveConstants.maxCDChunkReadBytes)))
                let slice = try await readExactSlice(
                    target: target,
                    offset: cursor,
                    length: chunkLen,
                    expectedVersion: versionToken,
                    expectedTotalSize: signedSize,
                    metrics: &metrics
                )
                assembled.append(slice)
                cursor += UInt64(chunkLen)
                remaining -= UInt64(chunkLen)
                progress?(metrics.bytesTransferred, Int64(cdSize))
            }
            cdData = assembled
        }

        let parsedEntries = try parseCentralDirectory(
            cdData: cdData,
            expectedEntries: Int(totalEntries),
            fileSize: fileSize,
            cdOffset: cdOffset
        )

        let rawSamples: [Data] = parsedEntries.compactMap { entry in
            (entry.isUTF8Flagged || entry.unicodeExtraName != nil) ? nil : entry.rawNameBytes
        }
        let effectiveEncoding: ArchiveFilenameEncoding = encoding == .auto
            ? ArchiveEncodingHelper.detectBestEncoding(for: rawSamples)
            : encoding

        let baseIndex = ArchiveIndex(
            format: .zip,
            archiveName: archiveName,
            fileSize: fileSize,
            isZip64: isZip64,
            versionToken: versionToken,
            encoding: effectiveEncoding,
            comment: archiveComment,
            centralDirectoryOffset: cdOffset,
            centralDirectorySize: cdSize,
            entries: parsedEntries
        )
        let finalizedIndex = baseIndex.redecoded(encoding: effectiveEncoding)

        if let cache {
            await cache.put(index: finalizedIndex, target: target, encoding: encoding)
            if encoding == .auto && effectiveEncoding != .auto {
                await cache.put(index: finalizedIndex, target: target, encoding: effectiveEncoding)
            }
        }

        return ArchiveOpenResult(
            index: finalizedIndex,
            metrics: metrics,
            loadedFromCache: false
        )
    }

    func resolveDataOffset(
        for entry: ArchiveEntry,
        target: RemoteFileTarget,
        expectedVersion: RemoteVersionToken,
        fileSize: UInt64,
        metrics: inout TransferMetrics
    ) async throws -> UInt64 {
        guard !entry.isDirectory else {
            return entry.localHeaderOffset
        }
        guard let headerEnd = safeAdd(entry.localHeaderOffset, 30), headerEnd <= fileSize else {
            throw ArchiveError.corruptedArchive("Local File Header offset is out of bounds.")
        }

        let probeLen = Int(min(UInt64(512), fileSize - entry.localHeaderOffset))
        let headerData = try await readExactSlice(
            target: target,
            offset: entry.localHeaderOffset,
            length: probeLen,
            expectedVersion: expectedVersion,
            expectedTotalSize: Int64(fileSize),
            metrics: &metrics
        )
        guard headerData.count >= 30, readU32(headerData, 0) == 0x0403_4B50 else {
            throw ArchiveError.corruptedArchive("Invalid Local File Header signature for \(entry.name).")
        }

        let nameLen = Int(readU16(headerData, 26))
        let extraLen = Int(readU16(headerData, 28))
        let totalLFHLen = 30 + nameLen + extraLen
        guard let dataOffset = safeAdd(entry.localHeaderOffset, UInt64(totalLFHLen)),
              let dataEnd = safeAdd(dataOffset, entry.compressedSize),
              dataEnd <= fileSize else {
            throw ArchiveError.corruptedArchive("Compressed entry extent exceeds archive bounds for \(entry.name).")
        }
        return dataOffset
    }

    // MARK: - Internal Parsing

    private func readExactSlice(
        target: RemoteFileTarget,
        offset: UInt64,
        length: Int,
        expectedVersion: RemoteVersionToken,
        expectedTotalSize: Int64,
        metrics: inout TransferMetrics
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        guard let signedOffset = Int64(exactly: offset) else {
            throw ArchiveError.corruptedArchive("64-bit offset exceeds Int64 limit.")
        }
        metrics.requestsCount += 1
        metrics.rangeBytesRequested += Int64(length)
        do {
            let res = try await reader.readRange(
                target,
                offset: signedOffset,
                length: length,
                maxBytes: max(length, 4096),
                allowEvictedPlaceholderRead: false,
                expectedVersion: expectedVersion,
                expectedTotalSize: expectedTotalSize,
                requireExactPartial: signedOffset > 0
            )
            metrics.bytesTransferred += res.bytesTransferred
            guard res.data.count == length else {
                throw ArchiveError.corruptedArchive("Unexpected range slice length (\(res.data.count) != \(length)).")
            }
            return res.data
        } catch let err as PreviewError {
            throw Self.mapPreviewError(err)
        }
    }

    private func findEOCD(in tail: Data, tailOffset: UInt64) -> Int? {
        guard tail.count >= 22 else { return nil }
        var tier1Candidate: Int?
        var tier2Candidate: Int?
        var tier3Candidate: Int?

        var i = tail.count - 22
        while true {
            if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 {
                let commentLen = Int(readU16(tail, i + 20))
                if i + 22 + commentLen == tail.count {
                    let absOffset = tailOffset + UInt64(i)
                    let totalEntries = readU16(tail, i + 10)
                    let cdSize = UInt64(readU32(tail, i + 12))
                    let cdOffset = UInt64(readU32(tail, i + 16))
                    let hasZ64Loc = i >= 20 && readU32(tail, i - 20) == 0x0706_4B50
                    let needsZ64 = totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF

                    if hasZ64Loc || needsZ64 {
                        if tier1Candidate == nil { tier1Candidate = i }
                    } else if totalEntries > 0 && cdSize >= 46,
                              let cdEnd = safeAdd(cdOffset, cdSize),
                              cdEnd == absOffset {
                        if cdOffset >= tailOffset {
                            let localCD = Int(cdOffset - tailOffset)
                            if localCD + 4 <= tail.count && readU32(tail, localCD) == 0x0201_4B50 {
                                return i
                            }
                        } else if tier1Candidate == nil {
                            tier1Candidate = i
                        }
                    } else if totalEntries > 0 && cdSize >= 46,
                              let cdEnd = safeAdd(cdOffset, cdSize),
                              cdEnd <= absOffset {
                        if tier2Candidate == nil { tier2Candidate = i }
                    } else if tier3Candidate == nil {
                        tier3Candidate = i
                    }
                }
            }
            if i == 0 { break }
            i -= 1
        }
        return tier1Candidate ?? tier2Candidate ?? tier3Candidate
    }

    private func parseCentralDirectory(
        cdData: Data,
        expectedEntries: Int,
        fileSize: UInt64,
        cdOffset: UInt64
    ) throws -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(min(expectedEntries, 65_536))

        var cursor = 0
        var index = 0
        while cursor < cdData.count {
            guard cursor + 46 <= cdData.count else {
                throw ArchiveError.corruptedArchive("Truncated Central Directory header at entry \(index).")
            }
            guard readU32(cdData, cursor) == 0x0201_4B50 else {
                throw ArchiveError.corruptedArchive("Invalid Central Directory signature at byte \(cursor).")
            }

            let versionMadeBy = readU16(cdData, cursor + 4)
            let flags = readU16(cdData, cursor + 8)
            let method = readU16(cdData, cursor + 10)
            let dosTime = readU16(cdData, cursor + 12)
            let dosDate = readU16(cdData, cursor + 14)
            let crc = readU32(cdData, cursor + 16)
            let comp32 = readU32(cdData, cursor + 20)
            let uncomp32 = readU32(cdData, cursor + 24)
            let nameLen = Int(readU16(cdData, cursor + 28))
            let extraLen = Int(readU16(cdData, cursor + 30))
            let commentLen = Int(readU16(cdData, cursor + 32))
            let diskStart16 = readU16(cdData, cursor + 34)
            let externalAttr = readU32(cdData, cursor + 38)
            let lfhOffset32 = readU32(cdData, cursor + 42)

            let recordEnd = cursor + 46 + nameLen + extraLen + commentLen
            guard recordEnd <= cdData.count else {
                throw ArchiveError.corruptedArchive("Central Directory record exceeds catalog buffer.")
            }

            let nameStart = cursor + 46
            let rawNameBytes = cdData.subdata(in: nameStart..<(nameStart + nameLen))
            let extraStart = nameStart + nameLen
            let extraData = extraLen > 0 ? cdData.subdata(in: extraStart..<(extraStart + extraLen)) : Data()

            var compressedSize = UInt64(comp32)
            var uncompressedSize = UInt64(uncomp32)
            var localHeaderOffset = UInt64(lfhOffset32)
            var diskStart = UInt32(diskStart16)
            var unicodeExtraName: String?
            var mtimeFromExtra: Date?

            // Parse extra sub-fields
            var exCursor = 0
            while exCursor + 4 <= extraData.count {
                let tag = readU16(extraData, exCursor)
                let subLen = Int(readU16(extraData, exCursor + 2))
                let subStart = exCursor + 4
                let subEnd = subStart + subLen
                guard subEnd <= extraData.count else { break }

                if tag == 0x0001 {
                    var zCursor = subStart
                    if uncomp32 == 0xFFFF_FFFF && zCursor + 8 <= subEnd {
                        uncompressedSize = readU64(extraData, zCursor)
                        zCursor += 8
                    }
                    if comp32 == 0xFFFF_FFFF && zCursor + 8 <= subEnd {
                        compressedSize = readU64(extraData, zCursor)
                        zCursor += 8
                    }
                    if lfhOffset32 == 0xFFFF_FFFF && zCursor + 8 <= subEnd {
                        localHeaderOffset = readU64(extraData, zCursor)
                        zCursor += 8
                    }
                    if diskStart16 == 0xFFFF && zCursor + 4 <= subEnd {
                        diskStart = readU32(extraData, zCursor)
                    }
                } else if tag == 0x7075 && subLen >= 5 {
                    let version = extraData[subStart]
                    let nameCRC = readU32(extraData, subStart + 1)
                    if version == 1 && nameCRC == ArchiveEncodingHelper.crc32Checksum(rawNameBytes) {
                        let utfData = extraData.subdata(in: (subStart + 5)..<subEnd)
                        if let s = String(data: utfData, encoding: .utf8) {
                            unicodeExtraName = s
                        }
                    }
                } else if tag == 0x5455 && subLen >= 5 {
                    let tsFlags = extraData[subStart]
                    if (tsFlags & 0x01) != 0 {
                        let epoch = Int32(bitPattern: readU32(extraData, subStart + 1))
                        mtimeFromExtra = Date(timeIntervalSince1970: TimeInterval(epoch))
                    }
                }
                exCursor = subEnd
            }

            if diskStart != 0 {
                throw ArchiveError.multiVolumeUnsupported
            }
            guard let dataBound = safeAdd(localHeaderOffset, compressedSize), dataBound <= cdOffset || (localHeaderOffset == 0 && cdOffset == 0 && compressedSize == 0) else {
                if localHeaderOffset >= fileSize || (localHeaderOffset + compressedSize) > fileSize {
                    throw ArchiveError.corruptedArchive("Entry local header offset exceeds archive file size.")
                }
                cursor = recordEnd
                index += 1
                continue
            }

            let isEncrypted = (flags & 0x0001) != 0 || (flags & 0x0040) != 0 || method == 99
            let hasDataDescriptor = (flags & 0x0008) != 0
            let isUTF8Flagged = (flags & 0x0800) != 0
            let unixMode = (externalAttr >> 16) & 0xFFFF
            let creatorOS = (versionMadeBy >> 8) & 0xFF
            let isSymlink = (creatorOS == 3 || creatorOS == 19) && ((unixMode & 0o170000) == 0o120000)
            let isDirectoryByteEnd = rawNameBytes.last == 0x2F || rawNameBytes.last == 0x5C
            let isDosDir = (externalAttr & 0x10) != 0 && uncompressedSize == 0 && compressedSize == 0
            let isDirectory = isDirectoryByteEnd || isDosDir
            let modified = mtimeFromExtra ?? Self.dosDateTime(date: dosDate, time: dosTime)
            let prelimPath = unicodeExtraName
                ?? String(data: rawNameBytes, encoding: .utf8)
                ?? ArchiveEncodingHelper.decode(bytes: rawNameBytes, encoding: .cp866)
            let norm = ArchiveIndex.normalizeDisplayEntryPath(prelimPath, declaredDir: isDirectory)

            entries.append(
                ArchiveEntry(
                    id: "e:\(index)",
                    entryIndex: index,
                    rawNameBytes: rawNameBytes,
                    rawDecodedPath: prelimPath,
                    path: norm.path,
                    name: norm.name,
                    parentPath: norm.parent,
                    isDirectory: isDirectory,
                    compressionMethod: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    crc32: crc,
                    modified: modified,
                    localHeaderOffset: localHeaderOffset,
                    generalPurposeFlags: flags,
                    externalAttributes: externalAttr,
                    diskNumberStart: diskStart,
                    isEncrypted: isEncrypted,
                    hasDataDescriptor: hasDataDescriptor,
                    isUTF8Flagged: isUTF8Flagged,
                    hasUnicodePathExtra: unicodeExtraName != nil,
                    unicodeExtraName: unicodeExtraName,
                    isSymlink: isSymlink,
                    dataOffset: nil
                )
            )

            cursor = recordEnd
            index += 1
            if entries.count > ArchiveConstants.maxEntriesCount {
                throw ArchiveError.tooManyEntries(count: entries.count, limit: ArchiveConstants.maxEntriesCount)
            }
        }

        if entries.count != expectedEntries && expectedEntries > 0 {
            // Tolerance only if ZIP64 matched count; otherwise catch truncated CD!
            if entries.count < expectedEntries {
                throw ArchiveError.corruptedArchive("Central Directory ended early (\(entries.count) of \(expectedEntries) entries).")
            }
        }
        return entries
    }

    private func readU16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func readU64(_ data: Data, _ offset: Int) -> UInt64 {
        let low = UInt64(readU32(data, offset))
        let high = UInt64(readU32(data, offset + 4))
        return low | (high << 32)
    }

    private func safeAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func dosDateTime(date: UInt16, time: UInt16) -> Date? {
        guard date != 0 else { return nil }
        let year = Int((date >> 9) & 0x7F) + 1980
        let month = Int((date >> 5) & 0x0F)
        let day = Int(date & 0x1F)
        let hour = Int((time >> 11) & 0x1F)
        let minute = Int((time >> 5) & 0x3F)
        let second = Int((time & 0x1F) * 2)
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = year
        components.month = max(1, min(12, month))
        components.day = max(1, min(31, day))
        components.hour = min(23, hour)
        components.minute = min(59, minute)
        components.second = min(59, second)
        return components.date
    }

    static func mapPreviewError(_ error: PreviewError) -> ArchiveError {
        switch error {
        case .versionMismatch(let expected, let actual):
            return .versionMismatch(expected: expected, actual: actual)
        case .authorizationRequired(let msg):
            return .authorizationRequired(msg)
        case .cancelled:
            return .cancelled
        case .evictedPlaceholder(let size):
            return .unsupportedSource(size: size, reason: L10n.t("This iCloud Drive file is stored only in the cloud and requires download first."))
        case .rangeIgnoredFullResponse, .rangeUnsupported, .invalidContentRange, .truncatedResponse:
            return .unsupportedSource(size: nil, reason: error.localizedDescription)
        default:
            return .offlineOrUnavailable(error.localizedDescription)
        }
    }
}
