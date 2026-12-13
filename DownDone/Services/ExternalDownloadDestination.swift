import Darwin
import Foundation

/// A saved destination relative to the volume the user selected.
struct ExternalDownloadDestination: Codable, Equatable, Sendable {
    let uuid: String?
    let volumeName: String
    let components: [String]

    static func capture(target: URL, disks: [LocalDisk]) -> Self? {
        let path = target.standardizedFileURL.pathComponents
        let matches = disks.filter { path.starts(with: $0.url.standardizedFileURL.pathComponents) }
        if let closest = matches.max(by: {
            $0.url.pathComponents.count < $1.url.pathComponents.count
        }), closest.isExternal {
            return Self(
                uuid: closest.uuid, volumeName: closest.name,
                components: Array(path.dropFirst(closest.url.standardizedFileURL.pathComponents.count))
            )
        }
        if path.count >= 3, path[1] == "Volumes", matches.allSatisfy({ $0.url.path == "/" }) {
            return Self(uuid: nil, volumeName: path[2], components: Array(path.dropFirst(3)))
        }
        return nil
    }

    func appending(_ suffix: [String]) -> Self {
        Self(uuid: uuid, volumeName: volumeName, components: components + suffix)
    }

    func connectedDisk(in disks: [LocalDisk]) -> LocalDisk? {
        guard let uuid else { return nil }
        let matches = disks.filter { $0.isExternal && $0.uuid == uuid }
        return matches.count == 1 ? matches[0] : nil
    }

    func target(on disk: LocalDisk, isDirectory: Bool) -> URL {
        components.dropLast().reduce(disk.url) { $0.appendingPathComponent($1, isDirectory: true) }
            .appendingPathComponent(components.last ?? "", isDirectory: isDirectory)
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}

enum ExternalDestinationError: LocalizedError {
    case unavailable
    case unsupported
    case unidentified
    case invalidPath
    case writeFailed
    case incompleteFile

    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.t("Waiting for external drive")
        case .unsupported: L10n.t("Choose an internal drive for this download.")
        case .unidentified: L10n.t("DownDone could not identify the external drive. Reconnect it and select the folder again.")
        case .invalidPath: L10n.t("Could not open this folder.")
        case .writeFailed: L10n.t("Could not save the local transfer.")
        case .incompleteFile: L10n.t("Downloaded file is incomplete.")
        }
    }
}

/// Writes relative to an opened, verified directory. An unplug cannot redirect
/// handles or the relative final rename to another drive or to the system disk.
final class ExternalDownloadDirectory: @unchecked Sendable {
    private let descriptor: Int32
    private let device: dev_t

    init(disk: LocalDisk, expectedUUID: String) throws {
        let root = open(disk.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard root >= 0 else { throw ExternalDestinationError.unavailable }
        var info = stat()
        guard fstat(root, &info) == 0, Self.volumeUUID(root) == expectedUUID else {
            close(root)
            throw ExternalDestinationError.unavailable
        }
        descriptor = root
        device = info.st_dev
    }

    deinit { close(descriptor) }

    func directory(_ components: [String]) throws -> ExternalDownloadDirectory {
        var current = dup(descriptor)
        guard current >= 0 else { throw ExternalDestinationError.writeFailed }
        do {
            for component in components {
                guard ExternalDownloadDestination.validComponent(component) else {
                    throw ExternalDestinationError.invalidPath
                }
                if mkdirat(current, component, 0o700) != 0 && errno != EEXIST {
                    throw ExternalDestinationError.writeFailed
                }
                let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard next >= 0 else { throw ExternalDestinationError.invalidPath }
                var info = stat()
                guard fstat(next, &info) == 0, info.st_dev == device else {
                    close(next)
                    throw ExternalDestinationError.invalidPath
                }
                close(current)
                current = next
            }
            return ExternalDownloadDirectory(descriptor: current, device: device)
        } catch {
            close(current)
            throw error
        }
    }

    private init(descriptor: Int32, device: dev_t) {
        self.descriptor = descriptor
        self.device = device
    }

    func openPartial(jobID: UUID) throws -> FileHandle {
        let name = Self.partialName(jobID)
        // This job may have been interrupted with the drive disconnected.
        if unlinkat(descriptor, name, 0) != 0 && errno != ENOENT {
            throw ExternalDestinationError.writeFailed
        }
        let fd = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ExternalDestinationError.writeFailed }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func discardPartial(jobID: UUID) {
        unlinkat(descriptor, Self.partialName(jobID), 0)
    }

    func publish(_ partial: FileHandle, jobID: UUID, name: String, overwrite: Bool) throws {
        guard ExternalDownloadDestination.validComponent(name) else {
            throw ExternalDestinationError.invalidPath
        }
        let temporary = Self.partialName(jobID)
        var opened = stat()
        var named = stat()
        guard fstat(partial.fileDescriptor, &opened) == 0,
              fstatat(descriptor, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
            throw ExternalDestinationError.writeFailed
        }
        let result: Int32
        if overwrite {
            result = renameat(descriptor, temporary, descriptor, name)
        } else {
            result = renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL))
        }
        guard result == 0 else { throw ExternalDestinationError.writeFailed }
    }

    static func bytesWritten(_ file: FileHandle) -> Int64 {
        var info = stat()
        return fstat(file.fileDescriptor, &info) == 0 ? max(0, info.st_size) : 0
    }

    private static func partialName(_ jobID: UUID) -> String {
        ".downdone-external-\(jobID.uuidString.lowercased()).part"
    }

    // ATTR_VOL_UUID is returned directly for the open vnode, not by resolving
    // the mount pathname a second time. The attribute buffer is a length + UUID.
    static func volumeUUID(_ descriptor: Int32) -> String? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_UUID)
        var data = [UInt8](repeating: 0, count: 20)
        let result = data.withUnsafeMutableBytes {
            fgetattrlist(descriptor, &attributes, $0.baseAddress!, $0.count, 0)
        }
        guard result == 0 else { return nil }
        let uuid = UUID(uuid: (
            data[4], data[5], data[6], data[7], data[8], data[9], data[10], data[11],
            data[12], data[13], data[14], data[15], data[16], data[17], data[18], data[19]
        ))
        return uuid.uuidString.lowercased()
    }
}
