import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Политика безопасных путей для P2P-манифеста (блокировка traversal,
/// абсолютных путей, управляющих символов, Windows-дисков, коллизий регистра/Unicode).
enum P2PPathPolicy {
    static let maxRelPathLength = 1024
    static let maxShareNameLength = 255

    static func isForbiddenControlOrBiDi(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v < 0x20 || v == 0x7f { return true }
        if v == 0x061C || v == 0x200E || v == 0x200F { return true }
        if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return true }
        return false
    }

    static func validateShareName(_ name: String) throws -> String {
        guard !name.isEmpty, name.utf8.count <= maxShareNameLength else {
            throw P2PShareError.pathRejected(L10n.t("Invalid transfer name length"))
        }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..",
              !name.utf8.contains(0x2f), !name.utf8.contains(0x5c) else {
            throw P2PShareError.pathRejected(L10n.f("Invalid transfer name: %@", name))
        }
        for scalar in name.unicodeScalars {
            if isForbiddenControlOrBiDi(scalar) {
                throw P2PShareError.pathRejected(
                    L10n.t("Transfer name contains forbidden control or BiDi characters")
                )
            }
        }
        return name
    }

    @discardableResult
    static func validateRelPath(_ relPath: String) throws -> [String] {
        guard !relPath.isEmpty, relPath.utf8.count <= maxRelPathLength else {
            throw P2PShareError.pathRejected(L10n.t("Invalid path length"))
        }
        guard relPath.utf8.first != 0x2f, !relPath.utf8.contains(0x5c) else {
            throw P2PShareError.pathRejected(L10n.t("Path must be relative and use '/' separators"))
        }
        let prefix = Array(relPath.utf8.prefix(2))
        if prefix.count == 2, prefix[1] == 0x3a,
           (0x41...0x5a).contains(prefix[0]) || (0x61...0x7a).contains(prefix[0]) {
            throw P2PShareError.pathRejected(L10n.t("Path cannot contain a drive letter"))
        }
        for scalar in relPath.unicodeScalars {
            if isForbiddenControlOrBiDi(scalar) {
                throw P2PShareError.pathRejected(
                    L10n.t("Path contains forbidden control or BiDi characters")
                )
            }
        }
        let segments = relPath.utf8.split(separator: 0x2f, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        for seg in segments {
            guard !seg.isEmpty, seg.utf8.count <= maxShareNameLength else {
                throw P2PShareError.pathRejected(L10n.t("Invalid path segment length"))
            }
            let trimmed = seg.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
                throw P2PShareError.pathRejected(
                    L10n.t("Empty segment or directory traversal (..) detected")
                )
            }
        }
        return segments
    }

    /// Нормализованный ключ для обнаружения коллизий имён на регистронезависимых
    /// ФС (APFS/HFS+) и при различиях Unicode NFC/NFD.
    static func normalizedCollisionKey(_ relPath: String) -> String {
        relPath.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Безопасно собирает путь назначения внутри `root`, гарантируя лексическое
    /// нахождение внутри корня.
    static func safeDestinationURL(root: URL, relPath: String) throws -> URL {
        let segments = try validateRelPath(relPath)
        let canonicalRoot = root.standardizedFileURL.path
        var current = root.standardizedFileURL
        for seg in segments {
            current.appendPathComponent(seg, isDirectory: false)
        }
        let resolved = current.standardizedFileURL.path
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard resolved.hasPrefix(prefix) else {
            throw P2PShareError.pathRejected(
                L10n.t("Target path escapes the destination directory")
            )
        }
        return current
    }
}

/// Неизменяемый снимок локального файла для защиты от TOCTOU во время передачи и resume.
struct P2PFileSnapshot: Equatable, Sendable {
    let fileId: UInt32
    let relPath: String
    let localURL: URL
    let size: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int
    let inode: UInt64
    let device: Int32
    let isSymlink: Bool
}

struct P2PPreparedShare: Sendable {
    let manifest: P2PManifest
    let filesById: [UInt32: P2PFileSnapshot]
    let orderedSnapshots: [P2PFileSnapshot]
    let directories: [String]

    init(manifest: P2PManifest, filesById: [UInt32: P2PFileSnapshot],
         orderedSnapshots: [P2PFileSnapshot], directories: [String] = []) {
        self.manifest = manifest
        self.filesById = filesById
        self.orderedSnapshots = orderedSnapshots
        self.directories = directories
    }
}

/// Строит неизменяемый манифест из выбранных пользователем файлов/папок,
/// проверяет реальные пути (`lstat`/`realpath`) и защищает от TOCTOU.
enum P2PFileManifestBuilder {
    static let maxFiles = 50_000

    static func buildForLAN(from selectedURLs: [URL]) throws -> P2PPreparedShare {
        try build(from: selectedURLs, preserveDirectories: true)
    }

    static func build(from selectedURLs: [URL]) throws -> P2PPreparedShare {
        try build(from: selectedURLs, preserveDirectories: false)
    }

    private static func build(
        from selectedURLs: [URL], preserveDirectories: Bool
    ) throws -> P2PPreparedShare {
        let urls = selectedURLs.map { $0.standardizedFileURL }
        guard !urls.isEmpty else {
            throw P2PShareError.ioError(L10n.t("No files or folders selected."))
        }

        var snapshots: [P2PFileSnapshot] = []
        var directories: [String]? = preserveDirectories ? [] : nil
        var seenNormPaths: Set<String> = []
        var nextId: UInt32 = 0

        let shareName: String
        let isMultiFile: Bool

        if urls.count == 1 {
            let rootURL = try preserveDirectories ? canonicalSelectionURL(urls[0]) : urls[0]
            var st = stat()
            guard lstat(rootURL.path, &st) == 0 else {
                throw P2PShareError.ioError(L10n.f("Failed to inspect \"%@\".", rootURL.lastPathComponent))
            }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                throw P2PShareError.symlinkEscape(rootURL.lastPathComponent)
            }
            if mode == S_IFDIR {
                shareName = try P2PPathPolicy.validateShareName(rootURL.lastPathComponent)
                isMultiFile = true
                let directoryFD = try preserveDirectories
                    ? openVerifiedDirectory(at: AT_FDCWD, path: rootURL.path, expected: st) : nil
                defer { if let directoryFD { close(directoryFD) } }
                let canonicalRoot = try preserveDirectories ? rootURL.path : realPathString(rootURL.path)
                try collectDirectory(
                    dirURL: rootURL,
                    canonicalRoot: canonicalRoot,
                    relPrefix: "",
                    directoryFD: directoryFD,
                    directories: &directories,
                    snapshots: &snapshots,
                    seenNormPaths: &seenNormPaths,
                    nextId: &nextId
                )
            } else if mode == S_IFREG {
                shareName = try P2PPathPolicy.validateShareName(rootURL.lastPathComponent)
                isMultiFile = false
                let relPath = rootURL.lastPathComponent
                _ = try P2PPathPolicy.validateRelPath(relPath)
                let snap = P2PFileSnapshot(
                    fileId: nextId,
                    relPath: relPath,
                    localURL: rootURL,
                    size: UInt64(max(0, st.st_size)),
                    mtimeSec: st.st_mtimespec.tv_sec,
                    mtimeNsec: st.st_mtimespec.tv_nsec,
                    ctimeSec: st.st_ctimespec.tv_sec,
                    ctimeNsec: st.st_ctimespec.tv_nsec,
                    inode: st.st_ino,
                    device: st.st_dev,
                    isSymlink: false
                )
                snapshots.append(snap)
                nextId += 1
            } else {
                throw P2PShareError.ioError(
                    L10n.t("The selected item is not a regular file or folder.")
                )
            }
        } else {
            isMultiFile = true
            shareName = "DownDone-Share"
            for selection in urls {
                if preserveDirectories { try Task.checkCancellation() }
                let itemURL = try preserveDirectories ? canonicalSelectionURL(selection) : selection
                var st = stat()
                guard lstat(itemURL.path, &st) == 0 else {
                    throw P2PShareError.ioError(L10n.f("Failed to inspect \"%@\".", itemURL.lastPathComponent))
                }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK {
                    throw P2PShareError.symlinkEscape(itemURL.lastPathComponent)
                }
                if mode == S_IFDIR {
                    let dirName = try P2PPathPolicy.validateShareName(itemURL.lastPathComponent)
                    let directoryFD = try preserveDirectories
                        ? openVerifiedDirectory(at: AT_FDCWD, path: itemURL.path, expected: st) : nil
                    defer { if let directoryFD { close(directoryFD) } }
                    let canonicalRoot = try preserveDirectories ? itemURL.path : realPathString(itemURL.path)
                    try collectDirectory(
                        dirURL: itemURL,
                        canonicalRoot: canonicalRoot,
                        relPrefix: dirName,
                        directoryFD: directoryFD,
                        directories: &directories,
                        snapshots: &snapshots,
                        seenNormPaths: &seenNormPaths,
                        nextId: &nextId
                    )
                } else if mode == S_IFREG {
                    let relPath = itemURL.lastPathComponent
                    _ = try P2PPathPolicy.validateRelPath(relPath)
                    let normKey = P2PPathPolicy.normalizedCollisionKey(relPath)
                    guard seenNormPaths.insert(normKey).inserted else {
                        throw P2PShareError.pathRejected(L10n.f("Filename conflict: %@", relPath))
                    }
                    guard snapshots.count < maxFiles else {
                        throw P2PShareError.ioError(
                            L10n.f("Maximum number of files (%lld) exceeded.", maxFiles)
                        )
                    }
                    snapshots.append(
                        P2PFileSnapshot(
                            fileId: nextId,
                            relPath: relPath,
                            localURL: itemURL,
                            size: UInt64(max(0, st.st_size)),
                            mtimeSec: st.st_mtimespec.tv_sec,
                            mtimeNsec: st.st_mtimespec.tv_nsec,
                            ctimeSec: st.st_ctimespec.tv_sec,
                            ctimeNsec: st.st_ctimespec.tv_nsec,
                            inode: st.st_ino,
                            device: st.st_dev,
                            isSymlink: false
                        )
                    )
                    nextId += 1
                } else if preserveDirectories {
                    throw P2PShareError.ioError(L10n.t("The selected item is not a regular file or folder."))
                }
            }
        }

        guard !snapshots.isEmpty || (preserveDirectories && isMultiFile) else {
            throw P2PShareError.ioError(L10n.t("The selected folder contains no files."))
        }

        var entries: [P2PFileEntry] = []
        var byId: [UInt32: P2PFileSnapshot] = [:]
        var totalSize: UInt64 = 0

        for snap in snapshots {
            let (nextTotal, overflow) = totalSize.addingReportingOverflow(snap.size)
            guard !overflow else {
                throw P2PShareError.ioError(L10n.t("Total file size exceeds the allowed limit."))
            }
            totalSize = nextTotal
            entries.append(
                P2PFileEntry(
                    id: snap.fileId,
                    relPath: snap.relPath,
                    size: snap.size,
                    hasThumb: P2PThumbnailSupport.isSupportedExtension(snap.relPath) ? true : nil
                )
            )
            byId[snap.fileId] = snap
        }

        let manifest = P2PManifest(
            version: 1,
            shareName: shareName,
            totalSize: totalSize,
            isMultiFile: isMultiFile,
            files: entries,
            resumeToken: nil
        )
        return P2PPreparedShare(manifest: manifest, filesById: byId,
                                orderedSnapshots: snapshots, directories: directories ?? [])
    }

    private static func collectDirectory(
        dirURL: URL,
        canonicalRoot: String,
        relPrefix: String,
        directoryFD: Int32?,
        directories: inout [String]?,
        snapshots: inout [P2PFileSnapshot],
        seenNormPaths: inout Set<String>,
        nextId: inout UInt32
    ) throws {
        if let count = directories?.count, !relPrefix.isEmpty {
            guard count < maxFiles else {
                throw P2PShareError.ioError(L10n.f("Maximum number of files (%lld) exceeded.", maxFiles))
            }
            let components = try P2PPathPolicy.validateRelPath(relPrefix)
            guard components.count <= 64 else {
                throw P2PShareError.pathRejected(L10n.t("Invalid path length"))
            }
            directories?.append(relPrefix)
        }
        let fm = FileManager.default
        let children: [URL]
        do {
            let entries: [URL]
            if let directoryFD {
                entries = try directoryNames(directoryFD).map { dirURL.appendingPathComponent($0, isDirectory: false) }
            } else {
                entries = try fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles])
            }
            children = entries.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
        } catch {
            throw P2PShareError.ioError(
                L10n.f("Failed to read folder \"%@\".", dirURL.lastPathComponent)
            )
        }

        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        for child in children {
            if directories != nil { try Task.checkCancellation() }
            let name = child.lastPathComponent
            let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"

            var lst = stat()
            let inspected = if let directoryFD {
                fstatat(directoryFD, name, &lst, AT_SYMLINK_NOFOLLOW)
            } else {
                lstat(child.path, &lst)
            }
            guard inspected == 0 else {
                throw P2PShareError.ioError(L10n.f("Failed to verify \"%@\".", relPath))
            }
            let lmode = lst.st_mode & S_IFMT

            if lmode == S_IFLNK {
                guard directoryFD == nil else { throw P2PShareError.symlinkEscape(relPath) }
                // Проверяем realpath: симлинк, указывающий за пределы выбранного корня, строго отклоняется.
                guard let resolved = try? realPathString(child.path),
                      resolved == canonicalRoot || resolved.hasPrefix(rootPrefix) else {
                    throw P2PShareError.symlinkEscape(relPath)
                }
                // Даже внутренний симлинк на каталог может создать цикл — отклоняем симлинки на каталоги,
                // а для обычного файла внутри корня фиксируем lstat/stat цели.
                var targetStat = stat()
                guard stat(resolved, &targetStat) == 0 else {
                    throw P2PShareError.symlinkEscape(relPath)
                }
                guard (targetStat.st_mode & S_IFMT) == S_IFREG else {
                    throw P2PShareError.symlinkEscape(relPath)
                }
                _ = try P2PPathPolicy.validateRelPath(relPath)
                let normKey = P2PPathPolicy.normalizedCollisionKey(relPath)
                guard seenNormPaths.insert(normKey).inserted else {
                    throw P2PShareError.pathRejected(L10n.f("Filename conflict: %@", relPath))
                }
                guard snapshots.count < maxFiles else {
                    throw P2PShareError.ioError(
                        L10n.f("Maximum number of files (%lld) exceeded.", maxFiles)
                    )
                }
                snapshots.append(
                    P2PFileSnapshot(
                        fileId: nextId,
                        relPath: relPath,
                        localURL: URL(fileURLWithPath: resolved),
                        size: UInt64(max(0, targetStat.st_size)),
                        mtimeSec: targetStat.st_mtimespec.tv_sec,
                        mtimeNsec: targetStat.st_mtimespec.tv_nsec,
                        ctimeSec: targetStat.st_ctimespec.tv_sec,
                        ctimeNsec: targetStat.st_ctimespec.tv_nsec,
                        inode: targetStat.st_ino,
                        device: targetStat.st_dev,
                        isSymlink: false
                    )
                )
                nextId += 1
                continue
            }

            if lmode == S_IFDIR {
                let childFD: Int32?
                if let directoryFD {
                    childFD = try openVerifiedDirectory(at: directoryFD, path: name, expected: lst)
                } else {
                    childFD = nil
                    let canonicalDir = try realPathString(child.path)
                    guard canonicalDir == canonicalRoot || canonicalDir.hasPrefix(rootPrefix) else {
                        throw P2PShareError.symlinkEscape(relPath)
                    }
                }
                defer { if let childFD { close(childFD) } }
                try collectDirectory(
                    dirURL: child,
                    canonicalRoot: canonicalRoot,
                    relPrefix: relPath,
                    directoryFD: childFD,
                    directories: &directories,
                    snapshots: &snapshots,
                    seenNormPaths: &seenNormPaths,
                    nextId: &nextId
                )
            } else if lmode == S_IFREG {
                _ = try P2PPathPolicy.validateRelPath(relPath)
                let normKey = P2PPathPolicy.normalizedCollisionKey(relPath)
                guard seenNormPaths.insert(normKey).inserted else {
                    throw P2PShareError.pathRejected(L10n.f("Filename conflict: %@", relPath))
                }
                guard snapshots.count < maxFiles else {
                    throw P2PShareError.ioError(
                        L10n.f("Maximum number of files (%lld) exceeded.", maxFiles)
                    )
                }
                snapshots.append(
                    P2PFileSnapshot(
                        fileId: nextId,
                        relPath: relPath,
                        localURL: child,
                        size: UInt64(max(0, lst.st_size)),
                        mtimeSec: lst.st_mtimespec.tv_sec,
                        mtimeNsec: lst.st_mtimespec.tv_nsec,
                        ctimeSec: lst.st_ctimespec.tv_sec,
                        ctimeNsec: lst.st_ctimespec.tv_nsec,
                        inode: lst.st_ino,
                        device: lst.st_dev,
                        isSymlink: false
                    )
                )
                nextId += 1
            } else if directories != nil {
                throw P2PShareError.ioError(L10n.t("The selected item is not a regular file or folder."))
            }
        }
    }

    private static func canonicalSelectionURL(_ url: URL) throws -> URL {
        let parent = try realPathString(url.deletingLastPathComponent().path)
        return URL(fileURLWithPath: parent, isDirectory: true).appendingPathComponent(url.lastPathComponent)
    }

    private static func openVerifiedDirectory(at parent: Int32, path: String, expected: stat) throws -> Int32 {
        let fd = Darwin.openat(parent, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        var actual = stat()
        guard fd >= 0, fstat(fd, &actual) == 0,
              expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino else {
            if fd >= 0 { close(fd) }
            throw P2PShareError.fileModifiedTOCTOU(URL(fileURLWithPath: path).lastPathComponent)
        }
        return fd
    }

    private static func directoryNames(_ fd: Int32) throws -> [String] {
        let duplicate = dup(fd)
        guard duplicate >= 0 else { throw POSIXError(.EMFILE) }
        guard let stream = fdopendir(duplicate) else {
            close(duplicate)
            throw POSIXError(.EIO)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw POSIXError(.EIO) }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }
            guard let name else { throw POSIXError(.EILSEQ) }
            if name != "." && name != ".." { names.append(name) }
        }
    }

    static func realPathString(_ path: String) throws -> String {
        guard let resolved = try? SecureFiles.canonicalPath(path) else {
            throw P2PShareError.symlinkEscape(path)
        }
        return resolved
    }

    /// Открывает файл с `O_RDONLY | O_NOFOLLOW` и проверяет `fstat` на совпадение
    /// со снимком `(size, mtime, inode, device)` (защита от TOCTOU).
    static func openVerifiedReadDescriptor(for snapshot: P2PFileSnapshot, forbidParentSymlinks: Bool = false) throws -> Int32 {
        let noFollow = forbidParentSymlinks ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let fd = Darwin.open(snapshot.localURL.path, O_RDONLY | noFollow | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw P2PShareError.symlinkEscape(snapshot.relPath)
            }
            throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
        }
        do {
            try verifyDescriptor(fd, against: snapshot)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func verifyDescriptor(_ fd: Int32, against snapshot: P2PFileSnapshot) throws {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              UInt64(max(0, st.st_size)) == snapshot.size,
              st.st_ino == snapshot.inode,
              st.st_dev == snapshot.device,
              st.st_mtimespec.tv_sec == snapshot.mtimeSec,
              st.st_mtimespec.tv_nsec == snapshot.mtimeNsec else {
            throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
        }
    }

    /// Вычисляет SHA-256 последних `min(offset, tailLength)` байт файла до `offset`
    /// для проверки целостности при resume.
    static func computeTailHash(
        for snapshot: P2PFileSnapshot,
        offset: UInt64,
        tailLength: Int = P2PShareConstants.tailHashLength
    ) throws -> String {
        guard offset <= snapshot.size else {
            throw P2PShareError.protocolError(L10n.t("Requested offset exceeds file size"))
        }
        let fd = try openVerifiedReadDescriptor(for: snapshot)
        defer { Darwin.close(fd) }

        let window = Int(min(offset, UInt64(max(1, tailLength))))
        let start = offset - UInt64(window)
        guard lseek(fd, off_t(start), SEEK_SET) == off_t(start) else {
            throw P2PShareError.ioError(L10n.f("Failed to seek to offset %llu", start))
        }

        var buffer = [UInt8](repeating: 0, count: window)
        var readTotal = 0
        while readTotal < window {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: readTotal), window - readTotal)
            }
            if n <= 0 {
                throw P2PShareError.fileModifiedTOCTOU(snapshot.relPath)
            }
            readTotal += n
        }
        try verifyDescriptor(fd, against: snapshot)
        return P2PCrypto.bytesToHex(Data(SHA256.hash(data: Data(buffer))))
    }

    /// Вычисляет SHA-256 произвольного локального файла до `offset` (для receiver resume).
    static func computeLocalTailHash(
        fileURL: URL,
        offset: UInt64,
        tailLength: Int = P2PShareConstants.tailHashLength
    ) throws -> String {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw P2PShareError.ioError(
                L10n.t("Failed to open partial file for resume verification.")
            )
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, UInt64(max(0, st.st_size)) >= offset else {
            throw P2PShareError.ioError(L10n.t("Partial file is smaller than the saved offset."))
        }
        let window = Int(min(offset, UInt64(max(1, tailLength))))
        let start = offset - UInt64(window)
        guard lseek(fd, off_t(start), SEEK_SET) == off_t(start) else {
            throw P2PShareError.ioError(
                L10n.f("Failed to seek to offset %llu in partial file.", start)
            )
        }
        var buffer = [UInt8](repeating: 0, count: window)
        var readTotal = 0
        while readTotal < window {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: readTotal), window - readTotal)
            }
            if n <= 0 {
                throw P2PShareError.ioError(L10n.t("Failed to read tail of partial file."))
            }
            readTotal += n
        }
        return P2PCrypto.bytesToHex(Data(SHA256.hash(data: Data(buffer))))
    }

    /// Вычисляет SHA-256 полного файла (потоково, буфер 256 КиБ).
    static func computeFileSHA256(fileURL: URL) throws -> String {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw P2PShareError.ioError(L10n.t("Failed to open file to compute SHA-256."))
        }
        defer { Darwin.close(fd) }

        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: 262_144)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, 262_144)
            }
            if n < 0 {
                throw P2PShareError.ioError(L10n.t("Read error during SHA-256 verification."))
            }
            if n == 0 { break }
            buf.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
            }
        }
        return P2PCrypto.bytesToHex(Data(hasher.finalize()))
    }
}

enum P2PThumbnailSupport {
    private static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff"
    ]

    static func isSupportedExtension(_ relPath: String) -> Bool {
        let ext = (relPath as NSString).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }
}

enum P2PThumbnailGenerator {
    static let maxSourceImageBytes: UInt64 = 64 * 1024 * 1024

    static func generateJPEGThumbnail(
        for snapshot: P2PFileSnapshot,
        maxSide: Int = 240,
        maxBytes: Int = P2PShareConstants.maxThumbnailBytes
    ) -> Data? {
        guard P2PThumbnailSupport.isSupportedExtension(snapshot.relPath),
              snapshot.size > 0,
              snapshot.size <= maxSourceImageBytes,
              let fd = try? P2PFileManifestBuilder.openVerifiedReadDescriptor(for: snapshot) else {
            return nil
        }
        defer { Darwin.close(fd) }

        var rawData = Data()
        rawData.reserveCapacity(Int(snapshot.size))
        var buf = [UInt8](repeating: 0, count: 262_144)
        while rawData.count < Int(snapshot.size) {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if n < 0 { return nil }
            if n == 0 { break }
            rawData.append(contentsOf: buf[0..<n])
        }
        guard (try? P2PFileManifestBuilder.verifyDescriptor(fd, against: snapshot)) != nil,
              rawData.count == Int(snapshot.size) else {
            return nil
        }

        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else {
            return nil
        }

        let clampedMaxSide = max(64, min(320, maxSide))
        let sideCandidates = Array(Set([clampedMaxSide, min(clampedMaxSide, 160), 96])).sorted(by: >)
        let qualities: [CGFloat] = [0.72, 0.55, 0.38]

        for side in sideCandidates {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceShouldCache: false
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            for quality in qualities {
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(
                    out as CFMutableData,
                    UTType.jpeg.identifier as CFString,
                    1,
                    nil
                ) else {
                    return nil
                }
                let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
                CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { continue }
                if out.length > 0 && out.length <= maxBytes {
                    return out as Data
                }
            }
        }
        return nil
    }
}
