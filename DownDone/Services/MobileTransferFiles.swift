import Darwin
import Foundation

struct MobileDownload: Sendable {
    struct Listing: Codable, Equatable, Sendable {
        let id: UUID
        let name: String
        let size: UInt64
        let image: Bool
        let preview: Bool
    }

    let listing: Listing
    let source: P2PFileSnapshot
    let archiveDirectory: URL?

    init(urls: [URL]) throws {
        let prepared = try P2PFileManifestBuilder.buildForLAN(from: urls)
        let id = UUID()
        if !prepared.manifest.isMultiFile, let single = prepared.orderedSnapshots.first {
            source = single
            archiveDirectory = nil
            let image = Self.previewType(prepared.manifest.shareName) != nil
            listing = Listing(id: id, name: prepared.manifest.shareName, size: single.size,
                              image: image, preview: image && single.size <= 24 * 1024 * 1024)
            return
        }

        try LANTransfer.validateManifest(prepared.manifest, directories: prepared.directories)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("downdone-mobile-\(id)", isDirectory: true)
        let content = root.appendingPathComponent("files", isDirectory: true)
        let archive = root.appendingPathComponent("transfer.zip")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try fm.createDirectory(at: content, withIntermediateDirectories: false)
            for path in prepared.directories {
                try Task.checkCancellation()
                let directory = try P2PPathPolicy.safeDestinationURL(root: content, relPath: path)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            for snapshot in prepared.orderedSnapshots {
                let target = try P2PPathPolicy.safeDestinationURL(root: content, relPath: snapshot.relPath)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.copy(snapshot, to: target)
            }
            try Self.makeZIP(from: content, at: archive)
            try fm.removeItem(at: content)
            guard let verified = try P2PFileManifestBuilder.buildForLAN(from: [archive]).orderedSnapshots.first else {
                throw MobileHTTPError(500)
            }
            source = verified
            archiveDirectory = root
            listing = Listing(id: id, name: prepared.manifest.shareName + ".zip", size: verified.size,
                              image: false, preview: false)
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    func removeArchive() {
        if let archiveDirectory { try? FileManager.default.removeItem(at: archiveDirectory) }
    }

    static func previewType(_ name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        case "heif": "image/heif"
        case "avif": "image/avif"
        default: nil
        }
    }

    func serve(_ request: MobileHTTPRequest, on socket: MobileHTTPSocket, inline: Bool) async throws {
        let fd = try P2PFileManifestBuilder.openVerifiedReadDescriptor(for: source, forbidParentSymlinks: true)
        defer { close(fd) }

        let total = listing.size
        var offset: UInt64 = 0
        var count = total
        var status = 200
        let escapedName = listing.name.utf8.map { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 95: String(UnicodeScalar(byte))
            default: String(format: "%%%02X", byte)
            }
        }.joined()
        var headers = [
            "Content-Type": inline ? Self.previewType(listing.name) ?? "application/octet-stream" : "application/octet-stream",
            "Content-Disposition": inline ? "inline" : "attachment; filename*=UTF-8''\(escapedName)",
            "Accept-Ranges": "bytes",
            "Content-Security-Policy": "default-src 'none'; sandbox"
        ]
        if let field = request.headers["range"] {
            guard let range = MobileHTTPRange(field, size: total) else {
                try await socket.response(416, headers: ["Content-Range": "bytes */\(total)"])
                return
            }
            offset = range.start
            count = range.length
            headers["Content-Range"] = "bytes \(offset)-\(offset + count - 1)/\(total)"
            status = 206
        }

        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { throw LANStaging.ioError() }
        let headOnly = request.method == "HEAD" || count == 0
        try await socket.response(status, headers: headers, length: count, final: headOnly)
        if headOnly { return }
        do {
            while count > 0 {
                try Task.checkCancellation()
                try P2PFileManifestBuilder.verifyDescriptor(fd, against: source)
                let chunk = try Self.read(fd, size: count)
                count -= UInt64(chunk.count)
                if count == 0 { try P2PFileManifestBuilder.verifyDescriptor(fd, against: source) }
                try await socket.send(chunk, final: count == 0)
            }
        } catch {
            socket.close()
        }
    }

    private static func read(_ fd: Int32, size: UInt64) throws -> Data {
        let limit = Int(min(size, 256 * 1024))
        var data = Data(count: limit)
        let count = data.withUnsafeMutableBytes { bytes in
            var result: Int
            repeat { result = Darwin.read(fd, bytes.baseAddress, limit) } while result < 0 && errno == EINTR
            return result
        }
        guard count > 0 else { throw LANStaging.ioError() }
        data.count = count
        return data
    }

    private static func copy(_ snapshot: P2PFileSnapshot, to target: URL) throws {
        try Task.checkCancellation()
        let source = try P2PFileManifestBuilder.openVerifiedReadDescriptor(for: snapshot, forbidParentSymlinks: true)
        defer { close(source) }
        if fclonefileat(source, AT_FDCWD, target.path, 0) == 0 {
            try P2PFileManifestBuilder.verifyDescriptor(source, against: snapshot)
            return
        }
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LANStaging.ioError() }
        defer { close(fd) }
        var remaining = snapshot.size
        while remaining > 0 {
            try Task.checkCancellation()
            let bytes = try read(source, size: remaining)
            try LANStaging.write(bytes, to: fd)
            remaining -= UInt64(bytes.count)
        }
        try P2PFileManifestBuilder.verifyDescriptor(source, against: snapshot)
    }

    private static func makeZIP(from directory: URL, at archive: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["--format", "zip", "--options", "zip:compression=store",
                             "--no-mac-metadata", "--no-acls", "--no-xattrs", "--no-fflags",
                             "-cf", archive.path, "-C", directory.path, "."]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }
        while process.isRunning {
            try Task.checkCancellation()
            usleep(50_000)
        }
        guard process.terminationStatus == 0 else { throw LANStaging.ioError() }
    }
}

enum MobileUploadFile {
    static func manifest(name: String, size: UInt64) throws -> P2PManifest {
        let manifest = P2PManifest(shareName: name, totalSize: size, isMultiFile: false,
                                   files: [P2PFileEntry(id: 0, relPath: name, size: size)])
        try LANTransfer.validateManifest(manifest)
        return manifest
    }

    static func receive(_ manifest: P2PManifest, at destination: URL, from socket: MobileHTTPSocket,
                        progress: @Sendable (UInt64) async -> Void) async throws -> URL {
        let total = manifest.totalSize
        let staging = try LANStaging(destination: destination, totalBytes: total)
        let fd = try staging.createFile(manifest.files[0])
        defer { close(fd) }
        var received: UInt64 = 0
        let clock = ContinuousClock()
        var last = clock.now
        await progress(received)
        while received < total {
            try Task.checkCancellation()
            let data = try await socket.read(maximum: Int(min(total - received, 256 * 1024)))
            try LANStaging.write(data, to: fd)
            received += UInt64(data.count)
            if received == total || last.duration(to: clock.now) >= .milliseconds(150) {
                await progress(received)
                last = clock.now
            }
        }
        try LANStaging.sync(fd)
        try Task.checkCancellation()
        return try staging.publish(manifest)
    }
}
