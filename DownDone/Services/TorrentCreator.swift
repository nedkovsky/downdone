import CryptoKit
import Darwin
import Foundation

/// Кодировщик Bencode по BEP 3. Ключи словарей строго сортируются по
/// сырым байтам UTF-8 (лексикографический порядок без учёта локали/Unicode).
enum TorrentBencode {
    static func encode(_ value: BencodeValue) -> Data {
        var buffer = Data()
        append(value, to: &buffer)
        return buffer
    }

    static func string(_ value: String) -> BencodeValue {
        .bytes(Data(value.utf8))
    }

    private static func append(_ value: BencodeValue, to buffer: inout Data) {
        switch value {
        case .integer(let number):
            buffer.append(UInt8(ascii: "i"))
            buffer.append(contentsOf: String(number).utf8)
            buffer.append(UInt8(ascii: "e"))
        case .bytes(let data):
            buffer.append(contentsOf: String(data.count).utf8)
            buffer.append(UInt8(ascii: ":"))
            buffer.append(data)
        case .list(let items):
            buffer.append(UInt8(ascii: "l"))
            for item in items {
                append(item, to: &buffer)
            }
            buffer.append(UInt8(ascii: "e"))
        case .dictionary(let dict):
            buffer.append(UInt8(ascii: "d"))
            let sortedKeys = dict.keys.sorted { lhs, rhs in
                lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
            }
            for key in sortedKeys {
                guard let entry = dict[key] else { continue }
                let keyBytes = Data(key.utf8)
                buffer.append(contentsOf: String(keyBytes.count).utf8)
                buffer.append(UInt8(ascii: ":"))
                buffer.append(keyBytes)
                append(entry, to: &buffer)
            }
            buffer.append(UInt8(ascii: "e"))
        }
    }
}

enum TorrentCreatorError: LocalizedError, Equatable {
    case emptySelection
    case zeroTotalSize
    case symlinkEscape(String)
    case unsafePath(String)
    case tooManyFiles
    case sizeOverflow
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .emptySelection:
            L10n.t("No files or folders selected.")
        case .zeroTotalSize:
            L10n.t("Cannot create a torrent from empty files (total size is 0 bytes).")
        case .symlinkEscape(let path):
            L10n.f("Symbolic link \"%@\" escapes the selected root or is not allowed.", path)
        case .unsafePath(let detail):
            L10n.f("Unsafe path: %@.", detail)
        case .tooManyFiles:
            L10n.f("Too many files for one torrent (maximum %lld).", Int64(TorrentMetadataParser.maxFiles))
        case .sizeOverflow:
            L10n.t("Total file size exceeds the allowed limit.")
        case .ioError(let detail):
            L10n.f("File read error: %@", detail)
        }
    }
}

/// Результат генерации стандартного BitTorrent v1 `.torrent`-файла.
struct CreatedTorrent: Sendable, Equatable {
    let torrentData: Data
    let infoHash: String
    let magnetURI: String
    let displayName: String
    let totalSize: Int64
    let fileCount: Int
    let rootDirectory: URL
    /// Индекс файла aria2 (1-based) → относительный путь от `rootDirectory` на диске.
    let indexOutMap: [Int: String]
}

/// Создатель BitTorrent v1 `.torrent` файлов (BEP 3).
/// Потоково хеширует файлы фиксированными буферами через `CryptoKit.Insecure.SHA1`,
/// не загружая многогигабайтные файлы в оперативную память.
enum TorrentCreator {
    static let defaultTrackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce"
    ]

    static let maxFiles = TorrentMetadataParser.maxFiles
    private static let readBufferSize = 64 * 1024

    static func optimalPieceLength(for totalSize: Int64) -> Int {
        let mib: Int64 = 1024 * 1024
        let gib: Int64 = 1024 * mib
        if totalSize < 256 * mib {
            return 256 * 1024
        } else if totalSize < 512 * mib {
            return 512 * 1024
        } else if totalSize < 1 * gib {
            return 1024 * 1024
        } else if totalSize < 4 * gib {
            return 2 * 1024 * 1024
        } else {
            return 4 * 1024 * 1024
        }
    }

    static func create(
        from urls: [URL],
        name: String? = nil,
        trackers: [String] = defaultTrackers,
        pieceLength: Int? = nil,
        includeCreator: Bool = true
    ) async throws -> CreatedTorrent {
        guard !urls.isEmpty else {
            throw TorrentCreatorError.emptySelection
        }
        return try await Task.detached(priority: .userInitiated) {
            try createSync(
                from: urls,
                name: name,
                trackers: trackers,
                pieceLength: pieceLength,
                includeCreator: includeCreator
            )
        }.value
    }

    // MARK: - Synchronous builder (runs off MainActor)

    private struct ScannedFile {
        let canonicalPath: String
        let torrentComponents: [String]
        let length: Int64
    }

    private static func createSync(
        from rawURLs: [URL],
        name: String?,
        trackers: [String],
        pieceLength: Int?,
        includeCreator: Bool
    ) throws -> CreatedTorrent {
        let urls = rawURLs.map(\.standardizedFileURL)
        guard !urls.isEmpty else {
            throw TorrentCreatorError.emptySelection
        }

        var files: [ScannedFile] = []
        var totalSize: Int64 = 0
        let isMultiFile: Bool
        let defaultDisplayName: String

        if urls.count == 1 {
            let rootURL = urls[0]
            var st = stat()
            guard lstat(rootURL.path, &st) == 0 else {
                throw TorrentCreatorError.ioError(L10n.f("Failed to access \"%@\".", rootURL.lastPathComponent))
            }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                throw TorrentCreatorError.symlinkEscape(rootURL.lastPathComponent)
            }
            let canonicalRoot = try resolveRealPath(rootURL.path)
            if mode == S_IFREG {
                isMultiFile = false
                defaultDisplayName = rootURL.lastPathComponent
                let size = Int64(max(0, st.st_size))
                totalSize = size
                files.append(
                    ScannedFile(
                        canonicalPath: canonicalRoot,
                        torrentComponents: [],
                        length: size
                    )
                )
            } else if mode == S_IFDIR {
                isMultiFile = true
                defaultDisplayName = rootURL.lastPathComponent
                try collectDirectory(
                    dirPath: canonicalRoot,
                    canonicalRoot: canonicalRoot,
                    torrentPrefix: [],
                    files: &files,
                    totalSize: &totalSize
                )
            } else {
                throw TorrentCreatorError.ioError(L10n.f("Item \"%@\" is not a file or folder.", rootURL.lastPathComponent))
            }
        } else {
            isMultiFile = true
            let firstName = urls[0].lastPathComponent
            defaultDisplayName = L10n.f("%@ and %lld more", firstName, Int64(urls.count - 1))

            var usedTopNames = Set<String>()
            for url in urls {
                try Task.checkCancellation()
                var st = stat()
                guard lstat(url.path, &st) == 0 else {
                    throw TorrentCreatorError.ioError(L10n.f("Failed to access \"%@\".", url.lastPathComponent))
                }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK {
                    throw TorrentCreatorError.symlinkEscape(url.lastPathComponent)
                }
                let canonicalItem = try resolveRealPath(url.path)
                let baseComponent = disambiguateComponent(
                    TorrentPathPolicy.sanitizeComponent(url.lastPathComponent, fallback: "item").value,
                    used: &usedTopNames
                )

                if mode == S_IFREG {
                    guard files.count < maxFiles else {
                        throw TorrentCreatorError.tooManyFiles
                    }
                    let size = Int64(max(0, st.st_size))
                    let (sum, overflow) = totalSize.addingReportingOverflow(size)
                    guard !overflow else { throw TorrentCreatorError.sizeOverflow }
                    totalSize = sum
                    files.append(
                        ScannedFile(
                            canonicalPath: canonicalItem,
                            torrentComponents: [baseComponent],
                            length: size
                        )
                    )
                } else if mode == S_IFDIR {
                    try collectDirectory(
                        dirPath: canonicalItem,
                        canonicalRoot: canonicalItem,
                        torrentPrefix: [baseComponent],
                        files: &files,
                        totalSize: &totalSize
                    )
                } else {
                    throw TorrentCreatorError.ioError(L10n.f("Item \"%@\" is not a file or folder.", url.lastPathComponent))
                }
            }
        }

        guard !files.isEmpty else {
            throw TorrentCreatorError.emptySelection
        }
        guard totalSize > 0 else {
            throw TorrentCreatorError.zeroTotalSize
        }

        let rawDisplayName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? defaultDisplayName
        let displayName = TorrentPathPolicy.safeRootName(rawDisplayName).value
        do {
            try TorrentPathPolicy.validateControlName(displayName)
        } catch {
            throw TorrentCreatorError.unsafePath(error.localizedDescription)
        }

        // Санитизация и разрешение коллизий для многофайловых торрентов.
        let normalizedFiles: [ScannedFile]
        if isMultiFile {
            var usedRelPaths = Set<String>()
            var result: [ScannedFile] = []
            result.reserveCapacity(files.count)
            for (offset, file) in files.enumerated() {
                var sanitized = file.torrentComponents.enumerated().map { compIdx, comp in
                    TorrentPathPolicy.sanitizeComponent(
                        comp,
                        fallback: "item-\(offset + 1)-\(compIdx + 1)"
                    ).value
                }
                if sanitized.isEmpty {
                    sanitized = ["file-\(offset + 1)"]
                }
                let originalLast = sanitized[sanitized.count - 1]
                var relKey = sanitized.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
                var suffix = 2
                while usedRelPaths.contains(relKey) {
                    sanitized[sanitized.count - 1] = boundedDisambiguate(originalLast, suffix: suffix)
                    relKey = sanitized.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
                    suffix += 1
                    if suffix > files.count + 100 {
                        throw TorrentCreatorError.unsafePath(L10n.t("filename collision"))
                    }
                }
                usedRelPaths.insert(relKey)
                do {
                    try TorrentPathPolicy.validateRawPath(sanitized, allowEmptyForSingleFile: false)
                } catch {
                    throw TorrentCreatorError.unsafePath(error.localizedDescription)
                }
                result.append(
                    ScannedFile(
                        canonicalPath: file.canonicalPath,
                        torrentComponents: sanitized,
                        length: file.length
                    )
                )
            }
            normalizedFiles = result
        } else {
            normalizedFiles = files
        }

        let chosenPieceLength: Int
        if let requested = pieceLength,
           requested >= 16 * 1024,
           (requested & (requested - 1)) == 0 {
            chosenPieceLength = requested
        } else {
            chosenPieceLength = optimalPieceLength(for: totalSize)
        }

        let piecesData = try hashPieces(
            files: normalizedFiles,
            pieceLength: chosenPieceLength
        )

        // Собираем BEP 3 info-словарь (без флага private — DHT и PEX работают свободно).
        var infoDict: [String: BencodeValue] = [
            "name": TorrentBencode.string(displayName),
            "piece length": .integer(Int64(chosenPieceLength)),
            "pieces": .bytes(piecesData)
        ]

        if isMultiFile {
            let bencodeFiles: [BencodeValue] = normalizedFiles.map { file in
                .dictionary([
                    "length": .integer(file.length),
                    "path": .list(file.torrentComponents.map(TorrentBencode.string))
                ])
            }
            infoDict["files"] = .list(bencodeFiles)
        } else {
            infoDict["length"] = .integer(normalizedFiles[0].length)
        }

        let infoBytes = TorrentBencode.encode(.dictionary(infoDict))
        let infoDigest = Insecure.SHA1.hash(data: infoBytes)
        let infoHash = infoDigest.map { String(format: "%02x", $0) }.joined()

        let cleanedTrackers = trackers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var rootDict: [String: BencodeValue] = [
            "creation date": .integer(Int64(Date().timeIntervalSince1970)),
            "info": .dictionary(infoDict)
        ]
        if includeCreator {
            rootDict["created by"] = TorrentBencode.string("DownDone")
        }
        if let firstTracker = cleanedTrackers.first {
            rootDict["announce"] = TorrentBencode.string(firstTracker)
            rootDict["announce-list"] = .list(
                cleanedTrackers.map { .list([TorrentBencode.string($0)]) }
            )
        }

        let torrentData = TorrentBencode.encode(.dictionary(rootDict))
        let magnetURI = buildMagnetURI(
            infoHash: infoHash,
            displayName: displayName,
            trackers: cleanedTrackers
        )

        let (rootDirectory, indexOutMap) = buildDiskMapping(for: normalizedFiles)

        return CreatedTorrent(
            torrentData: torrentData,
            infoHash: infoHash,
            magnetURI: magnetURI,
            displayName: displayName,
            totalSize: totalSize,
            fileCount: normalizedFiles.count,
            rootDirectory: rootDirectory,
            indexOutMap: indexOutMap
        )
    }

    // MARK: - Directory traversal & symlink validation

    private static func collectDirectory(
        dirPath: String,
        canonicalRoot: String,
        torrentPrefix: [String],
        files: inout [ScannedFile],
        totalSize: inout Int64
    ) throws {
        try Task.checkCancellation()
        guard torrentPrefix.count < TorrentPathPolicy.maxPathDepth else {
            throw TorrentCreatorError.unsafePath(L10n.t("directory nesting is too deep"))
        }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: dirPath)
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        } catch {
            throw TorrentCreatorError.ioError(L10n.f("Failed to read folder \"%@\": %@", dirPath, error.localizedDescription))
        }

        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        for entry in entries {
            try Task.checkCancellation()
            let childPath = (dirPath as NSString).appendingPathComponent(entry)
            var st = stat()
            guard lstat(childPath, &st) == 0 else {
                throw TorrentCreatorError.ioError(L10n.f("Failed to read attributes of \"%@\".", entry))
            }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                // Проверяем реальную цель симлинка и отклоняем любой выход за корень (а также
                // битые и прочие симлинки, поскольку чтение выполняется с O_NOFOLLOW).
                let resolved = try? resolveRealPath(childPath)
                if resolved == nil || !(resolved?.hasPrefix(rootPrefix) ?? false) {
                    throw TorrentCreatorError.symlinkEscape(entry)
                }
                throw TorrentCreatorError.symlinkEscape(entry)
            }
            if mode == S_IFDIR {
                let canonicalSubdir = try resolveRealPath(childPath)
                guard canonicalSubdir.hasPrefix(rootPrefix) else {
                    throw TorrentCreatorError.symlinkEscape(entry)
                }
                try collectDirectory(
                    dirPath: canonicalSubdir,
                    canonicalRoot: canonicalRoot,
                    torrentPrefix: torrentPrefix + [entry],
                    files: &files,
                    totalSize: &totalSize
                )
            } else if mode == S_IFREG {
                guard files.count < maxFiles else {
                    throw TorrentCreatorError.tooManyFiles
                }
                let canonicalFile = try resolveRealPath(childPath)
                guard canonicalFile.hasPrefix(rootPrefix) else {
                    throw TorrentCreatorError.symlinkEscape(entry)
                }
                let size = Int64(max(0, st.st_size))
                let (sum, overflow) = totalSize.addingReportingOverflow(size)
                guard !overflow else { throw TorrentCreatorError.sizeOverflow }
                totalSize = sum
                files.append(
                    ScannedFile(
                        canonicalPath: canonicalFile,
                        torrentComponents: torrentPrefix + [entry],
                        length: size
                    )
                )
            }
        }
    }

    private static func resolveRealPath(_ path: String) throws -> String {
        guard let cString = realpath(path, nil) else {
            throw TorrentCreatorError.ioError(L10n.f("Failed to resolve real path for \"%@\".", path))
        }
        defer { free(cString) }
        return String(cString: cString)
    }

    private static func disambiguateComponent(_ base: String, used: inout Set<String>) -> String {
        var candidate = base
        var suffix = 2
        while !used.insert(candidate.precomposedStringWithCanonicalMapping.lowercased()).inserted {
            candidate = boundedDisambiguate(base, suffix: suffix)
            suffix += 1
        }
        return candidate
    }

    /// Добавляет суффикс ` (N)`, резервируя место в пределах `TorrentPathPolicy.maxComponentBytes`
    /// (200 байт UTF-8), чтобы длинные имена с коллизией не превышали лимит.
    private static func boundedDisambiguate(_ name: String, suffix: Int) -> String {
        let maxBytes = TorrentPathPolicy.maxComponentBytes
        let suffixTag = " (\(suffix))"
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let extWithDot = ext.isEmpty ? "" : ".\(ext)"
        let stem = ext.isEmpty ? name : url.deletingPathExtension().lastPathComponent

        let reservedBytes = suffixTag.utf8.count + extWithDot.utf8.count
        if reservedBytes >= maxBytes {
            // Экстремально длинное расширение — усекаем всё имя целиком.
            let limit = max(1, maxBytes - suffixTag.utf8.count)
            return truncateUTF8(name, maxBytes: limit) + suffixTag
        }
        let stemLimit = max(1, maxBytes - reservedBytes)
        let truncatedStem = truncateUTF8(stem, maxBytes: stemLimit)
        return truncatedStem + suffixTag + extWithDot
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var result = ""
        var used = 0
        for character in value {
            let size = String(character).utf8.count
            if used + size > maxBytes { break }
            result.append(character)
            used += size
        }
        return result.isEmpty ? "file" : result
    }

    // MARK: - Streaming SHA-1 piece hashing

    private static func hashPieces(
        files: [ScannedFile],
        pieceLength: Int
    ) throws -> Data {
        var piecesData = Data()
        var hasher = Insecure.SHA1()
        var bytesInPiece = 0
        var buffer = [UInt8](repeating: 0, count: readBufferSize)

        for file in files {
            try Task.checkCancellation()
            let fd = open(file.canonicalPath, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else {
                let errCode = errno
                if errCode == ELOOP {
                    throw TorrentCreatorError.symlinkEscape(
                        URL(fileURLWithPath: file.canonicalPath).lastPathComponent
                    )
                }
                throw TorrentCreatorError.ioError(
                    L10n.f("Failed to open \"%@\" (errno %lld).", URL(fileURLWithPath: file.canonicalPath).lastPathComponent, Int64(errCode))
                )
            }
            defer { close(fd) }

            var remainingInFile = file.length
            while remainingInFile > 0 {
                try Task.checkCancellation()
                let toRead = Int(min(Int64(readBufferSize), remainingInFile))
                let bytesRead = buffer.withUnsafeMutableBytes { rawBuf in
                    read(fd, rawBuf.baseAddress, toRead)
                }
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw TorrentCreatorError.ioError(
                        L10n.f("Failed to read \"%@\".", URL(fileURLWithPath: file.canonicalPath).lastPathComponent)
                    )
                }
                if bytesRead == 0 {
                    throw TorrentCreatorError.ioError(
                        L10n.f("File \"%@\" changed while creating the torrent.", URL(fileURLWithPath: file.canonicalPath).lastPathComponent)
                    )
                }

                var offset = 0
                while offset < bytesRead {
                    let spaceInPiece = pieceLength - bytesInPiece
                    let take = min(spaceInPiece, bytesRead - offset)
                    buffer.withUnsafeBytes { rawBuf in
                        let slice = UnsafeRawBufferPointer(
                            rebasing: rawBuf[offset..<(offset + take)]
                        )
                        hasher.update(bufferPointer: slice)
                    }
                    offset += take
                    bytesInPiece += take

                    if bytesInPiece == pieceLength {
                        let digest = hasher.finalize()
                        piecesData.append(contentsOf: digest)
                        hasher = Insecure.SHA1()
                        bytesInPiece = 0
                    }
                }
                remainingInFile -= Int64(bytesRead)
            }
        }

        if bytesInPiece > 0 {
            let digest = hasher.finalize()
            piecesData.append(contentsOf: digest)
        }

        return piecesData
    }

    // MARK: - Magnet URI & disk mapping

    private static func buildMagnetURI(
        infoHash: String,
        displayName: String,
        trackers: [String]
    ) -> String {
        var items: [String] = ["xt=urn:btih:\(infoHash)"]
        if let encodedName = percentEncodeQueryValue(displayName) {
            items.append("dn=\(encodedName)")
        }
        for tracker in trackers {
            if let encodedTracker = percentEncodeQueryValue(tracker) {
                items.append("tr=\(encodedTracker)")
            }
        }
        return "magnet:?" + items.joined(separator: "&")
    }

    private static func percentEncodeQueryValue(_ value: String) -> String? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=%+#?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    /// Вычисляет общий родительский каталог на диске и карту `--index-out`
    /// для раздачи оригинальных файлов на месте без копирования.
    private static func buildDiskMapping(
        for files: [ScannedFile]
    ) -> (rootDirectory: URL, indexOutMap: [Int: String]) {
        let parentComponentsList: [[String]] = files.map { file in
            URL(fileURLWithPath: file.canonicalPath)
                .deletingLastPathComponent()
                .pathComponents
        }

        var common = parentComponentsList[0]
        for components in parentComponentsList.dropFirst() {
            let limit = min(common.count, components.count)
            var matched = 0
            while matched < limit && common[matched] == components[matched] {
                matched += 1
            }
            common = Array(common.prefix(matched))
        }

        let rootURL: URL
        if common.isEmpty {
            rootURL = URL(fileURLWithPath: "/", isDirectory: true)
        } else {
            rootURL = NSURL.fileURL(withPathComponents: common) ?? URL(fileURLWithPath: "/", isDirectory: true)
        }

        let rootPath = rootURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        var map: [Int: String] = [:]
        for (offset, file) in files.enumerated() {
            let index = offset + 1
            let relative: String
            if file.canonicalPath.hasPrefix(prefix) {
                relative = String(file.canonicalPath.dropFirst(prefix.count))
            } else {
                relative = URL(fileURLWithPath: file.canonicalPath).lastPathComponent
            }
            map[index] = relative
        }
        return (rootURL, map)
    }
}
