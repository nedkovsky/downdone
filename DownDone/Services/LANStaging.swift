import Darwin
import Foundation

/// Staging is a private directory on the destination volume. Every peer-supplied component is
/// opened relative to a directory descriptor, with symlinks and overwrites disabled.
final class LANStaging: @unchecked Sendable {
    private let destination: URL
    private let destinationFD: Int32
    private let stagingName: String
    private let stagingFD: Int32
    private let contentFD: Int32
    private let syncer = LANFileSyncer()
    private var cachedParentKey: String?
    private var cachedParentFD: Int32 = -1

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
        if cachedParentFD >= 0 { close(cachedParentFD) }
        close(contentFD)
        if Self.matches(stagingFD, at: destinationFD, name: stagingName) {
            Self.removeTree(parent: destinationFD, name: stagingName)
        }
        close(stagingFD)
        close(destinationFD)
    }

    /// Removes a partially received file so a resumed transfer can recreate it.
    func removeFile(_ entry: P2PFileEntry) throws {
        let components = try P2PPathPolicy.validateRelPath(entry.relPath)
        let parent = try openOrCreateDirectory(components.dropLast())
        defer { close(parent) }
        guard unlinkat(parent, components[components.count - 1], 0) == 0 || errno == ENOENT else {
            throw Self.ioError()
        }
    }

    func createFile(_ entry: P2PFileEntry) throws -> Int32 {
        let components = try P2PPathPolicy.validateRelPath(entry.relPath)
        let parent = try parentDescriptor(components.dropLast())
        defer { close(parent) }
        let fd = openat(parent, components[components.count - 1],
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.ioError() }
        return fd
    }

    /// Hands the descriptor to the background syncer. Ownership of `fd` moves to
    /// the syncer, which fsyncs and closes it.
    func finishFile(_ fd: Int32) async {
        await syncer.enqueue(fd)
    }

    /// Blocks until every received file is durably flushed. Called once, just
    /// before the staging directory is published.
    func finishPendingSyncs() async throws {
        try await syncer.drain()
    }

    /// Most folder transfers create many files in the same directory. Keep the
    /// last parent descriptor instead of reopening the whole path for each file.
    private func parentDescriptor(_ components: ArraySlice<String>) throws -> Int32 {
        let key = components.joined(separator: "/")
        if key == cachedParentKey, cachedParentFD >= 0 {
            let copy = dup(cachedParentFD)
            guard copy >= 0 else { throw Self.ioError() }
            return copy
        }
        let fd = try openOrCreateDirectory(components)
        if cachedParentFD >= 0 { close(cachedParentFD) }
        cachedParentKey = key
        cachedParentFD = fd
        let copy = dup(fd)
        guard copy >= 0 else { throw Self.ioError() }
        return copy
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

/// Flushes received files off the network path. A small bounded pool overlaps
/// fsync latency with receiving the next files; `drain()` is awaited once before
/// the staging tree is published, so durability is still guaranteed.
private actor LANFileSyncer {
    private let maxActive = 2
    private let maxQueued = 64
    private var queued: [Int32] = []
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var failure: Error?

    func enqueue(_ fd: Int32) async {
        while queued.count >= maxQueued {
            await withCheckedContinuation { waiters.append($0) }
        }
        queued.append(fd)
        pump()
    }

    func drain() async throws {
        while active > 0 || !queued.isEmpty {
            await withCheckedContinuation { waiters.append($0) }
        }
        if let failure { throw failure }
    }

    private func pump() {
        while active < maxActive, !queued.isEmpty {
            let fd = queued.removeFirst()
            active += 1
            Task.detached(priority: .utility) { [weak self] in
                let error = LANFileSyncer.fsyncAndClose(fd)
                await self?.completed(error: error)
            }
        }
    }

    private func completed(error: Error?) {
        active -= 1
        if failure == nil, let error { failure = error }
        pump()
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    nonisolated private static func fsyncAndClose(_ fd: Int32) -> Error? {
        var result: Int32
        repeat { result = fsync(fd) } while result != 0 && errno == EINTR
        let savedErrno = errno
        close(fd)
        guard result == 0 else {
            errno = savedErrno
            return LANStaging.ioError()
        }
        return nil
    }
}
