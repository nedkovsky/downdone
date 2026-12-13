import CoreFoundation
import Foundation
import zlib

/// Central resource limits and defaults for selective ZIP/ZIP64 browsing & extraction.
enum ArchiveConstants {
    static let initialTailReadBytes: Int = 65_557
    static let maxConcurrentRangeRequests: Int = 3
    static let maxCatalogMemoryBytes: Int64 = 64 * 1024 * 1024
    static let streamBufferBytes: Int = 4 * 1024 * 1024
    static let maxIndexCacheBytes: Int64 = 100 * 1024 * 1024
    static let maxEntriesCount: Int = 500_000
    static let maxCDChunkReadBytes: Int = 8 * 1024 * 1024
    static let maxSingleEntryExtractBytes: UInt64 = 32 * 1024 * 1024 * 1024
}

enum ArchiveFormat: String, Codable, Sendable, Equatable {
    case zip
}

enum ArchiveFilenameEncoding: String, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    case auto
    case utf8
    case cp866
    case cp1251
    case cp437
    case shiftJIS
    case latin1

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return L10n.t("Automatic")
        case .utf8: return "UTF-8"
        case .cp866: return "CP866 (DOS Cyrillic)"
        case .cp1251: return "Windows-1251"
        case .cp437: return "CP437 (DOS Latin)"
        case .shiftJIS: return "Shift-JIS"
        case .latin1: return "ISO-8859-1"
        }
    }
}

enum ArchiveCompressionMethod: Sendable, Equatable {
    case store
    case deflate
    case unsupported(UInt16)

    init(code: UInt16) {
        switch code {
        case 0: self = .store
        case 8: self = .deflate
        default: self = .unsupported(code)
        }
    }

    var code: UInt16 {
        switch self {
        case .store: return 0
        case .deflate: return 8
        case .unsupported(let raw): return raw
        }
    }

    var isSupported: Bool {
        switch self {
        case .store, .deflate: return true
        case .unsupported: return false
        }
    }

    var displayName: String {
        switch self {
        case .store: return "STORE"
        case .deflate: return "DEFLATE"
        case .unsupported(let code):
            switch code {
            case 9: return "Deflate64"
            case 12: return "BZIP2"
            case 14: return "LZMA"
            case 93: return "Zstandard"
            case 95: return "XZ"
            case 99: return "AES"
            default: return "Method \(code)"
            }
        }
    }
}

enum ArchiveError: LocalizedError, Equatable {
    case unsupportedSource(size: Int64?, reason: String)
    case notAZipArchive
    case corruptedArchive(String)
    case multiVolumeUnsupported
    case encryptedArchive(String)
    case unsupportedCompression(method: UInt16, entryName: String)
    case catalogTooLarge(bytes: Int64, limit: Int64)
    case tooManyEntries(count: Int, limit: Int)
    case versionMismatch(expected: String, actual: String)
    case unsafePath(String)
    case symlinkUnsupported(String)
    case zipBombDetected(declared: UInt64, actual: UInt64)
    case crcMismatch(entry: String, expected: UInt32, actual: UInt32)
    case sizeMismatch(entry: String, expected: UInt64, actual: UInt64)
    case insufficientDiskSpace(required: Int64, available: Int64)
    case authorizationRequired(String)
    case offlineOrUnavailable(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unsupportedSource(let size, let reason):
            if let size {
                return L10n.f("This storage does not support selective archive reads. To continue, download the entire archive (%@). %@", FileSizeFormatter.string(for: size), reason)
            }
            return reason.isEmpty
                ? L10n.t("This storage does not support selective archive reads.")
                : reason
        case .notAZipArchive:
            return L10n.t("The selected file is not a valid ZIP archive.")
        case .corruptedArchive(let details):
            return details.isEmpty ? L10n.t("Archive structure is corrupted.") : details
        case .multiVolumeUnsupported:
            return L10n.t("Multi-volume (split) ZIP archives are not supported.")
        case .encryptedArchive(let name):
            return name.isEmpty
                ? L10n.t("Password-protected or encrypted entries are not supported.")
                : L10n.f("Entry “%@” is password-protected and cannot be extracted.", name)
        case .unsupportedCompression(let method, let entryName):
            let methodName = ArchiveCompressionMethod(code: method).displayName
            return L10n.f("Compression method %@ for “%@” is not supported.", methodName, entryName)
        case .catalogTooLarge(let bytes, let limit):
            return L10n.f("Archive catalog size (%@) exceeds the %@ limit.", FileSizeFormatter.string(for: bytes), FileSizeFormatter.string(for: limit))
        case .tooManyEntries(let count, let limit):
            return L10n.f("Archive contains %d entries, exceeding the limit of %d.", count, limit)
        case .versionMismatch:
            return L10n.t("The archive changed in cloud storage. Refresh its contents and retry the download.")
        case .unsafePath(let path):
            return L10n.f("Unsafe archive entry path blocked: %@", path)
        case .symlinkUnsupported(let path):
            return L10n.f("Symbolic link inside archive is blocked for security: %@", path)
        case .zipBombDetected:
            return L10n.t("Decompressed data exceeded declared entry size (possible ZIP bomb).")
        case .crcMismatch(let entry, _, _):
            return L10n.f("CRC32 checksum mismatch for “%@”.", entry)
        case .sizeMismatch(let entry, _, _):
            return L10n.f("Decompressed size mismatch for “%@”.", entry)
        case .insufficientDiskSpace(let required, let available):
            return L10n.f("Not enough free disk space (required %@, available %@).", FileSizeFormatter.string(for: required), FileSizeFormatter.string(for: available))
        case .authorizationRequired(let details):
            return details.isEmpty ? L10n.t("Authorization required.") : details
        case .offlineOrUnavailable(let details):
            return details.isEmpty ? L10n.t("Archive source is unavailable.") : details
        case .cancelled:
            return L10n.t("Archive operation cancelled.")
        }
    }
}

struct ArchiveEntry: Identifiable, Codable, Sendable, Equatable, Hashable {
    let id: String
    let entryIndex: Int
    let rawNameBytes: Data
    let rawDecodedPath: String
    let path: String
    let name: String
    let parentPath: String
    let isDirectory: Bool
    let compressionMethod: UInt16
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let crc32: UInt32
    let modified: Date?
    let localHeaderOffset: UInt64
    let generalPurposeFlags: UInt16
    let externalAttributes: UInt32
    let diskNumberStart: UInt32
    let isEncrypted: Bool
    let hasDataDescriptor: Bool
    let isUTF8Flagged: Bool
    let hasUnicodePathExtra: Bool
    let unicodeExtraName: String?
    let isSymlink: Bool
    let dataOffset: UInt64?

    var method: ArchiveCompressionMethod {
        ArchiveCompressionMethod(code: compressionMethod)
    }

    var isMethodSupported: Bool {
        method.isSupported
    }

    var unsupportedReason: String? {
        if isSymlink { return L10n.t("Symbolic link (blocked)") }
        if isEncrypted { return L10n.t("Encrypted / Password") }
        if !isMethodSupported { return method.displayName }
        return nil
    }

    func withDataOffset(_ offset: UInt64) -> ArchiveEntry {
        ArchiveEntry(
            id: id,
            entryIndex: entryIndex,
            rawNameBytes: rawNameBytes,
            rawDecodedPath: rawDecodedPath,
            path: path,
            name: name,
            parentPath: parentPath,
            isDirectory: isDirectory,
            compressionMethod: compressionMethod,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            crc32: crc32,
            modified: modified,
            localHeaderOffset: localHeaderOffset,
            generalPurposeFlags: generalPurposeFlags,
            externalAttributes: externalAttributes,
            diskNumberStart: diskNumberStart,
            isEncrypted: isEncrypted,
            hasDataDescriptor: hasDataDescriptor,
            isUTF8Flagged: isUTF8Flagged,
            hasUnicodePathExtra: hasUnicodePathExtra,
            unicodeExtraName: unicodeExtraName,
            isSymlink: isSymlink,
            dataOffset: offset
        )
    }
}

struct ArchiveSelectionSummary: Sendable, Equatable, Codable {
    let selectedFileCount: Int
    let totalFileCount: Int
    let compressedBytes: UInt64
    let uncompressedBytes: UInt64
    let selectedFolderCount: Int
}

struct ArchiveIndex: Codable, Sendable, Equatable {
    let format: ArchiveFormat
    let archiveName: String
    let fileSize: UInt64
    let isZip64: Bool
    let versionToken: RemoteVersionToken
    let encoding: ArchiveFilenameEncoding
    let comment: String
    let centralDirectoryOffset: UInt64
    let centralDirectorySize: UInt64
    let entries: [ArchiveEntry]
    let totalFileCount: Int

    init(
        format: ArchiveFormat = .zip,
        archiveName: String,
        fileSize: UInt64,
        isZip64: Bool,
        versionToken: RemoteVersionToken,
        encoding: ArchiveFilenameEncoding,
        comment: String,
        centralDirectoryOffset: UInt64,
        centralDirectorySize: UInt64,
        entries: [ArchiveEntry]
    ) {
        self.format = format
        self.archiveName = archiveName
        self.fileSize = fileSize
        self.isZip64 = isZip64
        self.versionToken = versionToken
        self.encoding = encoding
        self.comment = comment
        self.centralDirectoryOffset = centralDirectoryOffset
        self.centralDirectorySize = centralDirectorySize
        self.entries = entries
        self.totalFileCount = entries.reduce(0) { $0 + ($1.isDirectory ? 0 : 1) }
    }

    func items(in folderPath: String) -> [ArchiveEntry] {
        let normalized = Self.normalizeDisplayFolder(folderPath)
        return entries.filter { $0.parentPath == normalized }
    }

    func search(query: String) -> [ArchiveEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.path.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Expands folder selections recursively and deduplicates when both a parent folder
    /// and any descendant file/folder are selected simultaneously.
    func expandedEntries(for selectedIDs: Set<String>) -> [ArchiveEntry] {
        guard !selectedIDs.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var selectedFolders: [String] = []
        var directIDs: Set<String> = []

        for id in selectedIDs {
            guard let item = byID[id] else { continue }
            if item.isDirectory {
                selectedFolders.append(item.path)
                directIDs.insert(id)
            } else {
                directIDs.insert(id)
            }
        }

        var result: [ArchiveEntry] = []
        var seenPaths = Set<String>()
        for entry in entries {
            let insideSelectedFolder = selectedFolders.contains { folder in
                entry.path == folder || entry.path.hasPrefix(folder + "/")
            }
            guard directIDs.contains(entry.id) || insideSelectedFolder else { continue }
            let dedupKey = (entry.isDirectory ? "d:" : "f:") + entry.path + "#\(entry.entryIndex)"
            if seenPaths.insert(dedupKey).inserted {
                result.append(entry)
            }
        }
        return result
    }

    func selectionSummary(selectedIDs: Set<String>) -> ArchiveSelectionSummary {
        let expanded = expandedEntries(for: selectedIDs)
        var fileCount = 0
        var folderCount = 0
        var compressed: UInt64 = 0
        var uncompressed: UInt64 = 0
        for entry in expanded {
            if entry.isDirectory {
                folderCount += 1
            } else {
                fileCount += 1
                compressed = compressed &+ entry.compressedSize
                uncompressed = uncompressed &+ entry.uncompressedSize
            }
        }
        return ArchiveSelectionSummary(
            selectedFileCount: fileCount,
            totalFileCount: totalFileCount,
            compressedBytes: compressed,
            uncompressedBytes: uncompressed,
            selectedFolderCount: folderCount
        )
    }

    func redecoded(encoding newEncoding: ArchiveFilenameEncoding) -> ArchiveIndex {
        let realEntries = entries.filter { $0.entryIndex >= 0 }
        let resolvedEncoding = newEncoding == .auto
            ? ArchiveEncodingHelper.detectBestEncoding(for: realEntries.compactMap { entry in
                (entry.isUTF8Flagged || entry.unicodeExtraName != nil) ? nil : entry.rawNameBytes
            })
            : newEncoding

        var rebuiltReal: [ArchiveEntry] = []
        rebuiltReal.reserveCapacity(realEntries.count)
        for entry in realEntries {
            let decodedRaw: String
            if let unicodeName = entry.unicodeExtraName {
                decodedRaw = unicodeName
            } else if entry.isUTF8Flagged, let utf8 = String(data: entry.rawNameBytes, encoding: .utf8) {
                decodedRaw = utf8
            } else {
                decodedRaw = ArchiveEncodingHelper.decode(bytes: entry.rawNameBytes, encoding: resolvedEncoding)
            }
            let norm = Self.normalizeDisplayEntryPath(decodedRaw, declaredDir: entry.isDirectory)
            rebuiltReal.append(
                ArchiveEntry(
                    id: entry.id,
                    entryIndex: entry.entryIndex,
                    rawNameBytes: entry.rawNameBytes,
                    rawDecodedPath: decodedRaw,
                    path: norm.path,
                    name: norm.name,
                    parentPath: norm.parent,
                    isDirectory: entry.isDirectory || norm.endsWithSlash,
                    compressionMethod: entry.compressionMethod,
                    compressedSize: entry.compressedSize,
                    uncompressedSize: entry.uncompressedSize,
                    crc32: entry.crc32,
                    modified: entry.modified,
                    localHeaderOffset: entry.localHeaderOffset,
                    generalPurposeFlags: entry.generalPurposeFlags,
                    externalAttributes: entry.externalAttributes,
                    diskNumberStart: entry.diskNumberStart,
                    isEncrypted: entry.isEncrypted,
                    hasDataDescriptor: entry.hasDataDescriptor,
                    isUTF8Flagged: entry.isUTF8Flagged,
                    hasUnicodePathExtra: entry.hasUnicodePathExtra,
                    unicodeExtraName: entry.unicodeExtraName,
                    isSymlink: entry.isSymlink,
                    dataOffset: entry.dataOffset
                )
            )
        }
        let withVirtualDirs = Self.synthesizeImplicitDirectories(rebuiltReal)
        return ArchiveIndex(
            format: format,
            archiveName: archiveName,
            fileSize: fileSize,
            isZip64: isZip64,
            versionToken: versionToken,
            encoding: resolvedEncoding,
            comment: comment,
            centralDirectoryOffset: centralDirectoryOffset,
            centralDirectorySize: centralDirectorySize,
            entries: withVirtualDirs
        )
    }

    static func normalizeDisplayFolder(_ folder: String) -> String {
        folder
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .joined(separator: "/")
    }

    static func normalizeDisplayEntryPath(_ raw: String, declaredDir: Bool) -> (path: String, name: String, parent: String, endsWithSlash: Bool) {
        let unified = raw.replacingOccurrences(of: "\\", with: "/")
        let endsWithSlash = unified.hasSuffix("/")
        var parts = unified.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // Strip leading "./"
        while parts.first == "." {
            parts.removeFirst()
        }
        let clean = parts.joined(separator: "/")
        let name = parts.last ?? (declaredDir ? "" : raw)
        let parent = parts.dropLast().joined(separator: "/")
        return (clean, name, parent, endsWithSlash)
    }

    static func synthesizeImplicitDirectories(_ realEntries: [ArchiveEntry]) -> [ArchiveEntry] {
        var existingDirs = Set<String>()
        var combined: [ArchiveEntry] = []
        combined.reserveCapacity(realEntries.count)

        for entry in realEntries where !entry.path.isEmpty {
            if entry.isDirectory {
                if existingDirs.insert(entry.path).inserted {
                    combined.append(entry)
                }
            } else {
                combined.append(entry)
            }
        }

        var implicit: [ArchiveEntry] = []
        for entry in realEntries where !entry.path.isEmpty {
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            let limit = entry.isDirectory ? parts.count : max(0, parts.count - 1)
            guard limit > 0 else { continue }
            var currentParts: [String] = []
            for idx in 0..<limit {
                currentParts.append(parts[idx])
                let dirPath = currentParts.joined(separator: "/")
                if existingDirs.insert(dirPath).inserted {
                    let parent = currentParts.dropLast().joined(separator: "/")
                    implicit.append(
                        ArchiveEntry(
                            id: "vdir:\(dirPath)",
                            entryIndex: -1,
                            rawNameBytes: Data(dirPath.utf8),
                            rawDecodedPath: dirPath + "/",
                            path: dirPath,
                            name: currentParts[idx],
                            parentPath: parent,
                            isDirectory: true,
                            compressionMethod: 0,
                            compressedSize: 0,
                            uncompressedSize: 0,
                            crc32: 0,
                            modified: entry.modified,
                            localHeaderOffset: 0,
                            generalPurposeFlags: 0,
                            externalAttributes: 0,
                            diskNumberStart: 0,
                            isEncrypted: false,
                            hasDataDescriptor: false,
                            isUTF8Flagged: true,
                            hasUnicodePathExtra: false,
                            unicodeExtraName: nil,
                            isSymlink: false,
                            dataOffset: nil
                        )
                    )
                }
            }
        }
        combined.append(contentsOf: implicit)
        return combined
    }
}

enum ArchiveEncodingHelper {
    static func crc32Checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw -> UInt32 in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, ptr, uInt(raw.count)))
        }
    }

    static func decode(bytes: Data, encoding: ArchiveFilenameEncoding) -> String {
        switch encoding {
        case .auto, .utf8:
            if let s = String(data: bytes, encoding: .utf8) {
                return s
            }
            return decode(bytes: bytes, encoding: .cp866)
        case .cp866:
            let cfEnc = CFStringEncoding(CFStringEncodings.dosRussian.rawValue)
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
            return String(data: bytes, encoding: String.Encoding(rawValue: nsEnc))
                ?? String(decoding: bytes, as: UTF8.self)
        case .cp1251:
            let cfEnc = CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
            return String(data: bytes, encoding: String.Encoding(rawValue: nsEnc))
                ?? String(decoding: bytes, as: UTF8.self)
        case .cp437:
            let cfEnc = CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
            return String(data: bytes, encoding: String.Encoding(rawValue: nsEnc))
                ?? String(decoding: bytes, as: UTF8.self)
        case .shiftJIS:
            return String(data: bytes, encoding: .shiftJIS)
                ?? String(decoding: bytes, as: UTF8.self)
        case .latin1:
            return String(data: bytes, encoding: .isoLatin1)
                ?? String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Detects whether raw non-flagged ZIP entry filenames are valid UTF-8, CP866 (DOS Cyrillic),
    /// CP1251 (Windows Cyrillic), or CP437.
    static func detectBestEncoding(for samples: [Data]) -> ArchiveFilenameEncoding {
        let nonASCII = samples.filter { data in data.contains(where: { $0 >= 0x80 }) }
        guard !nonASCII.isEmpty else { return .utf8 }

        let allValidUTF8 = nonASCII.allSatisfy { String(data: $0, encoding: .utf8) != nil }
        if allValidUTF8 {
            return .utf8
        }

        let cp866Score = scoreCyrillic(samples: nonASCII, encoding: .cp866)
        let cp1251Score = scoreCyrillic(samples: nonASCII, encoding: .cp1251)
        if cp866Score >= cp1251Score && cp866Score > 0 {
            return .cp866
        }
        if cp1251Score > cp866Score {
            return .cp1251
        }
        return .cp866
    }

    private static func scoreCyrillic(samples: [Data], encoding: ArchiveFilenameEncoding) -> Int {
        var score = 0
        for sample in samples {
            let decoded = decode(bytes: sample, encoding: encoding)
            for scalar in decoded.unicodeScalars {
                let v = scalar.value
                if (0x0410...0x044F).contains(v) || v == 0x0401 || v == 0x0451 {
                    score += 3
                } else if v >= 0x2500 && v <= 0x259F {
                    // Box-drawing characters indicate wrong codepage
                    score -= 4
                } else if v == 0xFFFD {
                    score -= 5
                }
            }
        }
        return score
    }
}
