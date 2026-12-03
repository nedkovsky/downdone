import Darwin
import Foundation

/// Staging is a private directory on the destination volume. Every peer-supplied component is
/// opened relative to a directory descriptor, with symlinks and overwrites disabled.
final class LANStaging {
    private let destination: URL
    private let destinationFD: Int32
    private let stagingName: String
    private let stagingFD: Int32
    private let contentFD: Int32

    init(destination: URL, totalBytes: UInt64) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let path = try P2PFileManifestBuilder.realPathString(destination.path)
        self.destination = URL(fileURLWithPath: path, isDirectory: true)
        let name = ".downdone-lan-\(UUID().uuidString.lowercased())"
        let parent = try Self.openDirectory(AT_FDCWD, path)
        do {
            var info = statfs()
            guard fstatfs(parent, &info) == 0 else { throw Self.ioError() }
            let (bytes, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
            guard overflow || bytes >= totalBytes else { throw Self.diskFull() }
            guard mkdirat(parent, name, 0o700) == 0 else { throw Self.ioError() }
            do {
                let staging = try Self.openDirectory(parent, name)
                do {
                    guard mkdirat(staging, "files", 0o700) == 0 else { throw Self.ioError() }
                    contentFD = try Self.openDirectory(staging, "files")
                    stagingFD = staging
                } catch {
                    close(staging)
                    throw error
                }
            } catch {
                Self.removeTree(parent: parent, name: name)
                throw error
            }
        } catch {
            close(parent)
            throw error
        }
        destinationFD = parent
        stagingName = name
    }

    deinit {
        close(contentFD)
        if Self.matches(stagingFD, at: destinationFD, name: stagingName) {
            Self.removeTree(parent: destinationFD, name: stagingName)
        }
        close(stagingFD)
        close(destinationFD)
    }

    func createFile(_ entry: P2PFileEntry) throws -> Int32 {
        let components = try P2PPathPolicy.validateRelPath(entry.relPath)
        let parent = try openOrCreateDirectory(components.dropLast())
        defer { close(parent) }
        let fd = openat(parent, components[components.count - 1],
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.ioError() }
        return fd
    }

    func createDirectory(_ path: String) throws {
        let components = try P2PPathPolicy.validateRelPath(path)
        close(try openOrCreateDirectory(components[...]))
    }

    private func openOrCreateDirectory(_ components: ArraySlice<String>) throws -> Int32 {
        var parent = dup(contentFD)
        guard parent >= 0 else { throw Self.ioError() }
        do {
            for component in components {
                if mkdirat(parent, component, 0o700) != 0 && errno != EEXIST {
                    throw Self.ioError()
                }
                let child = try Self.openDirectory(parent, component)
                close(parent)
                parent = child
            }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    func publish(_ manifest: P2PManifest) throws -> URL {
        guard Self.matches(destinationFD, at: AT_FDCWD, name: destination.path),
              Self.matches(stagingFD, at: destinationFD, name: stagingName),
              Self.matches(contentFD, at: stagingFD, name: "files") else {
            throw Self.ioError()
        }
        return try P2PDownloadEngine.finalizeDeliveredFiles(
            manifest: manifest,
            privateStagingFD: stagingFD,
            contentFD: contentFD,
            destinationFD: destinationFD,
            destinationDirectory: destination
        )
    }

    static func availableDestination(_ url: URL) -> URL? {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue, files.isWritableFile(atPath: url.path) else { return nil }
        return url
    }

    static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let address = buffer.baseAddress else { return }
            var done = 0
            while done < buffer.count {
                let count = Darwin.write(fd, address.advanced(by: done), buffer.count - done)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ioError() }
                done += count
            }
        }
    }

    static func sync(_ fd: Int32) throws {
        var result: Int32
        repeat { result = fsync(fd) } while result != 0 && errno == EINTR
        guard result == 0 else { throw ioError() }
    }

    static func ioError() -> P2PShareError {
        if errno == ENOSPC || errno == EDQUOT { return diskFull() }
        return .ioError(L10n.t("Could not save the local transfer."))
    }

    private static func diskFull() -> P2PShareError {
        .ioError(L10n.t("There is not enough free space for this transfer."))
    }

    private static func openDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        return fd
    }

    private static func matches(_ fd: Int32, at parent: Int32, name: String) -> Bool {
        var opened = stat()
        var named = stat()
        return fstat(fd, &opened) == 0 &&
            fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
            opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }

    private static func removeTree(parent: Int32, name: String) {
        guard let fd = try? openDirectory(parent, name) else {
            unlinkat(parent, name, 0)
            return
        }
        guard let stream = fdopendir(fd) else {
            close(fd)
            return
        }
        while let entry = readdir(stream) {
            let child = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if child != "." && child != ".." { removeTree(parent: fd, name: child) }
        }
        if matches(fd, at: parent, name: name) { unlinkat(parent, name, AT_REMOVEDIR) }
        closedir(stream)
    }
}
