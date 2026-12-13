import Darwin
import Foundation

enum ICloudFolder {
    private static let itemKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
    ]

    static func root(_ folder: URL, resolveSymlinks: Bool = false) throws -> URL {
        let canonical = URL(fileURLWithPath: try SecureFiles.canonicalPath(folder.path), isDirectory: true)
        guard resolveSymlinks || canonical.path == folder.path,
              try canonical.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: folder])
        }
        return canonical
    }

    static func resolve(_ path: String, in root: URL) throws -> URL {
        guard !path.isEmpty else { return root }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let url = parts.reduce(root) { $0.appendingPathComponent(String($1)) }
        guard try SecureFiles.canonicalPath(url.path) == url.path else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: url])
        }
        return url
    }

    static func entries(in folder: URL) throws -> [(URL, URLResourceValues)] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(itemKeys),
                                                    options: [.skipsHiddenFiles]).compactMap { url in
            do {
                let values = try url.resourceValues(forKeys: itemKeys)
                guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                    return nil
                }
                return (url, values)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // The sync provider may have moved or removed an entry since enumeration.
                return nil
            }
        }
    }

    static func copy(path: String, from folder: URL, to destination: URL,
                     isDirectory: Bool, allowOverwrite: Bool, read: ICloudCoordinatedRead) throws {
        let files = FileManager.default
        let root = try root(folder)
        let source = try resolve(path, in: root)
        let parent = URL(fileURLWithPath: try SecureFiles.canonicalPath(destination.deletingLastPathComponent().path), isDirectory: true)
        let target = parent.appendingPathComponent(destination.lastPathComponent)
        let rootParts = root.pathComponents.map { $0.lowercased() }
        let targetParts = target.pathComponents.map { $0.lowercased() }
        guard !path.isEmpty, !targetParts.starts(with: rootParts), !rootParts.starts(with: targetParts) else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSURLErrorKey: target])
        }

        let staging = parent.appendingPathComponent(".downdone-icloud-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let stagedItem = staging.appendingPathComponent("item")
        let values = try source.resourceValues(forKeys: itemKeys)
        guard values.isDirectory == isDirectory else { throw CocoaError(.fileReadUnknown) }
        try copyItem(at: source, to: stagedItem, read: read)
        try Task.checkCancellation()
        try publish(stagedItem, to: target, allowOverwrite: allowOverwrite)
    }

    static func copyToBoundDrive(
        _ job: DownloadJob, from folder: URL, binding: ExternalDownloadDestination,
        read: ICloudCoordinatedRead, progress: @Sendable (Int64, Int64?) -> Void
    ) throws {
        guard let uuid = binding.uuid, let disk = binding.connectedDisk(in: LocalStorage.mountedDisks()),
              binding.target(on: disk, isDirectory: job.isDirectory).path == job.destinationURL.path else {
            throw ExternalDestinationError.unavailable
        }
        let sourceRoot = try root(folder)
        let source = try resolve(job.sourcePath, in: sourceRoot)
        let rootParts = sourceRoot.pathComponents.map { $0.lowercased() }
        let targetParts = job.destinationURL.pathComponents.map { $0.lowercased() }
        guard !job.sourcePath.isEmpty, !targetParts.starts(with: rootParts), !rootParts.starts(with: targetParts) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        try Task.checkCancellation()
        let root = try ExternalDownloadDirectory(disk: disk, expectedUUID: uuid)
        if job.isDirectory, job.metadata["createEmptyFolderOnly"] == "true" {
            guard try source.resourceValues(forKeys: itemKeys).isDirectory == true else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            _ = try root.directory(binding.components)
            return
        }

        guard !job.isDirectory, let fileName = binding.components.last else {
            throw ExternalDestinationError.unsupported
        }
        let destination = try root.directory(Array(binding.components.dropLast()))
        let partial = try destination.openPartial(jobID: job.id)
        defer {
            try? partial.close()
            destination.discardPartial(jobID: job.id)
        }
        try read.withFile(at: source) { url in
            guard try SecureFiles.canonicalPath(url.path) == source.path else {
                throw CocoaError(.fileReadNoPermission)
            }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            var written: Int64 = 0
            var reportedAt = ContinuousClock().now
            while true {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: 256 * 1024), !data.isEmpty else { break }
                try partial.write(contentsOf: data)
                written += Int64(data.count)
                if reportedAt.duration(to: ContinuousClock().now) >= .milliseconds(250) {
                    progress(written, info.st_size)
                    reportedAt = ContinuousClock().now
                }
            }
            guard written == info.st_size else { throw ExternalDestinationError.incompleteFile }
            progress(written, written)
        }
        try partial.synchronize()
        try Task.checkCancellation()
        try destination.publish(partial, jobID: job.id, name: fileName, overwrite: job.allowOverwrite)
    }

    private static func copyItem(at source: URL, to destination: URL, read: ICloudCoordinatedRead) throws {
        try Task.checkCancellation()
        let files = FileManager.default
        let values = try source.resourceValues(forKeys: itemKeys)
        guard values.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        if values.isDirectory == true {
            try files.createDirectory(at: destination, withIntermediateDirectories: false)
            for child in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(itemKeys)) {
                try copyItem(at: child, to: destination.appendingPathComponent(child.lastPathComponent), read: read)
            }
            return
        }
        guard values.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }

        try read.withFile(at: source) { url in
            try Task.checkCancellation()
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  try SecureFiles.canonicalPath(url.path) == source.path else {
                throw CocoaError(.fileReadNoPermission)
            }
            try files.copyItem(at: url, to: destination)
        }
    }

    private static func publish(_ source: URL, to destination: URL, allowOverwrite: Bool) throws {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        let failure = errno
        guard failure == EEXIST, allowOverwrite else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        let files = FileManager.default
        let input = try source.resourceValues(forKeys: itemKeys)
        let output = try destination.resourceValues(forKeys: itemKeys)
        if output.isSymbolicLink == true { throw CocoaError(.fileWriteNoPermission) }
        if input.isDirectory == true, output.isDirectory == true {
            for child in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try publish(child, to: destination.appendingPathComponent(child.lastPathComponent), allowOverwrite: true)
            }
        } else if input.isRegularFile == true, output.isRegularFile == true {
            guard rename(source.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination])
        }
    }
}

// One copy task owns the coordinator. Foundation allows cancel() to be called from any thread.
final class ICloudCoordinatedRead: @unchecked Sendable {
    private let coordinator = NSFileCoordinator()

    func cancel() { coordinator.cancel() }

    func withFile(at source: URL, _ action: (URL) throws -> Void) throws {
        // A coordinated content read waits for macOS to download an online-only file.
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            result = Result { try action(url) }
        }
        if let error = coordinationError { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        try result.get()
    }
}

@MainActor
final class ICloudStorageAdapter: StorageBrowserAdapter {
    let providerID: ProviderID = .iCloudDrive
    private let accountManager: AccountManager

    init(accountManager: AccountManager) { self.accountManager = accountManager }

    func list(connection: StorageConnection, path: String) async throws -> [StorageItem] {
        guard let folder = accountManager.account(for: connection)?.folderURL else { throw AccountError.accountNotFound }
        return try await Task.detached(priority: .userInitiated) {
            let root = try ICloudFolder.root(folder)
            let directory = try ICloudFolder.resolve(path, in: root)
            return try ICloudFolder.entries(in: directory).map { url, values in
                let name = url.lastPathComponent
                let itemPath = path.isEmpty ? name : "\(path)/\(name)"
                let isDirectory = values.isDirectory == true
                return StorageItem(
                    id: "\(connection.id):\(itemPath)", name: name, path: itemPath, parentPath: path,
                    type: isDirectory ? .folder : .file, size: isDirectory ? nil : values.fileSize.map(Int64.init),
                    modified: values.contentModificationDate, providerID: .iCloudDrive,
                    connectionID: connection.id, accountID: connection.configurationIdentifier,
                    remoteName: "", engineID: .iCloudDrive
                )
            }
        }.value
    }
}

@MainActor
final class ICloudDownloadEngine: DownloadEngine {
    let kind: DownloadEngineKind = .iCloudDrive
    private let accountManager: AccountManager

    init(accountManager: AccountManager) { self.accountManager = accountManager }

    func download(job: DownloadJob, progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void) async throws {
        guard let folder = accountManager.account(forID: job.accountID)?.folderURL else { throw AccountError.accountNotFound }
        let path = job.sourcePath
        let destination = job.destinationURL
        let isDirectory = job.isDirectory
        let allowOverwrite = job.allowOverwrite
        progress(.init(bytes: 0, totalBytes: job.expectedSize, indeterminate: true))
        let read = ICloudCoordinatedRead()
        let copy = Task.detached(priority: .userInitiated) {
            if let binding = job.externalDestination, !isDirectory || job.metadata["createEmptyFolderOnly"] == "true" {
                try ICloudFolder.copyToBoundDrive(job, from: folder, binding: binding, read: read) { bytes, total in
                    Task { @MainActor in progress(.init(bytes: bytes, totalBytes: total)) }
                }
            } else {
                try ICloudFolder.copy(path: path, from: folder, to: destination,
                                      isDirectory: isDirectory, allowOverwrite: allowOverwrite, read: read)
            }
        }
        try await withTaskCancellationHandler {
            do {
                try await copy.value
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            copy.cancel()
            read.cancel()
        }
    }
}
