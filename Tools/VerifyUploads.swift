import Foundation

/// Offline upload verification: direction model, rclone local-backend copy
/// semantics, path validation at execution, cancellation/failure handling,
/// history round-trips, retry conflict policy and typed permission errors.
/// Everything runs in temporary directories; no real cloud accounts/tokens.
@main
struct VerifyUploads {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(
            timeout: TimeInterval = 20,
            _ condition: () -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return condition()
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-upload-verify-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            print("FAIL: cannot create test root: \(error)")
            exit(1)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        func writeScript(_ body: String, name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        // MARK: - Direction and request model

        print("— Direction and request model")
        let localSource = root.appendingPathComponent("source-file.txt")
        try? Data("payload".utf8).write(to: localSource)
        let downloadRequest = DownloadRequest(
            accountID: "acct",
            remoteName: "REMOTE",
            providerID: .dropbox,
            engineID: .rclone,
            sourcePath: "folder/file.txt",
            name: "file.txt",
            isDirectory: false,
            expectedSize: 7,
            destinationURL: root.appendingPathComponent("downloaded.txt"),
            allowOverwrite: false
        )
        check(downloadRequest.direction == .download, "request defaults to download direction")
        check(downloadRequest.destinationRemotePath.isEmpty, "download request has empty remote destination")

        let uploadRequest = DownloadRequest(
            uploadSourceURL: localSource,
            accountID: "acct",
            remoteName: "REMOTE",
            providerID: .dropbox,
            engineID: .rclone,
            destinationRemotePath: "folder/file.txt",
            name: "file.txt",
            isDirectory: false,
            expectedSize: 7,
            allowOverwrite: false
        )
        check(uploadRequest.direction == .upload, "upload request carries upload direction")
        check(uploadRequest.destinationURL.standardizedFileURL == localSource.standardizedFileURL,
              "upload request keeps the local source URL")
        check(uploadRequest.sourcePath == localSource.path, "upload request stores the local source path")
        check(uploadRequest.destinationRemotePath == "folder/file.txt",
              "upload request stores the remote destination path")

        let uploadJob = DownloadJob(request: uploadRequest)
        check(uploadJob.isUpload, "job knows it is an upload")
        check(uploadJob.localUploadSourceURL.standardizedFileURL == localSource.standardizedFileURL,
              "upload job exposes the local source")
        check(uploadJob.uploadDestinationSpec == "REMOTE:folder/file.txt",
              "upload destination spec is REMOTE:path")
        check(uploadJob.displayDestination == "REMOTE:folder/file.txt",
              "upload UI shows the remote destination")
        check(uploadJob.displayStatusTitle == L10n.t("Queued upload"),
              "queued upload status is direction-specific")

        var completedUpload = uploadJob
        completedUpload.status = .completed
        check(completedUpload.displayStatusTitle == L10n.t("Uploaded"),
              "completed upload still shows upload direction")
        var completedDownload = downloadRequest
        check(completedDownload.direction == .download, "download request stays a download")

        // MARK: - Path policy

        print("— Upload path policy")
        check((try? UploadPathPolicy.validateRemoteName("MyRemote")) == "MyRemote",
              "valid remote name accepted")
        check((try? UploadPathPolicy.validateRemoteName("")) == "",
              "empty remote name is only valid for display helpers")
        check((try? UploadPathPolicy.validateRemoteName("Bad:Name")) == nil,
              "colon in remote name rejected")
        check((try? UploadPathPolicy.validateRemotePath("folder/sub/file.txt")) == "folder/sub/file.txt",
              "safe relative path accepted")
        check((try? UploadPathPolicy.validateRemotePath("../escape")) == nil,
              "parent traversal rejected")
        check((try? UploadPathPolicy.validateRemotePath("a//b")) == nil,
              "empty path component rejected")
        check((try? UploadPathPolicy.destinationRemotePath(parent: "folder", itemName: "name.txt"))
                == "folder/name.txt", "destination path joins parent and item")
        check((try? UploadPathPolicy.uploadDestinationSpec(remoteName: "Remote", path: "/a/b/"))
                == "Remote:a/b", "destination spec normalizes slashes")
        check((try? UploadPathPolicy.uploadDestinationSpec(remoteName: "", path: "a")) == nil,
              "execution requires a non-empty remote name")
        check((try? UploadPathPolicy.validateItemName("..")) == nil, "dot-dot item name rejected")
        check((try? UploadPathPolicy.validateItemName("bad/name")) == nil, "slash in item name rejected")

        do {
            try UploadPathPolicy.validateLocalSource(localSource, isDirectory: false)
            check(true, "existing regular local source accepted")
        } catch {
            check(false, "existing regular local source rejected: \(error)")
        }
        do {
            try UploadPathPolicy.validateLocalSource(localSource, isDirectory: true)
            check(false, "file accepted as folder")
        } catch {
            check(true, "file/folder mismatch rejected")
        }
        do {
            try UploadPathPolicy.validateLocalSource(root.appendingPathComponent("missing"), isDirectory: false)
            check(false, "missing source accepted")
        } catch {
            check(true, "missing local source rejected")
        }

        // MARK: - iCloud folder upload (offline, TEMP only)

        print("— iCloud folder upload: hidden/empty, skip/replace, chunks, cancel")

        func writeBytes(_ url: URL, size: Int, seed: UInt8) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            var remaining = size
            while remaining > 0 {
                let count = min(1 << 20, remaining)
                try handle.write(contentsOf: Data(repeating: seed, count: count))
                remaining -= count
            }
        }

        let icloudBase = root.appendingPathComponent("icloud-fixtures", isDirectory: true)
        let icloudCloud: URL
        do {
            try FileManager.default.createDirectory(at: icloudBase, withIntermediateDirectories: true)
            icloudCloud = URL(fileURLWithPath: try SecureFiles.canonicalPath(icloudBase.path),
                              isDirectory: true)
        } catch {
            print("FAIL: подготовка iCloud fixture: \(error)")
            exit(1)
        }

        // Hidden files and empty directories are copied, like rclone.
        let treeSource = icloudCloud.appendingPathComponent("tree-source", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: treeSource.appendingPathComponent("empty-dir", isDirectory: true),
                withIntermediateDirectories: true
            )
            try Data("visible".utf8).write(to: treeSource.appendingPathComponent("visible.txt"))
            try Data("hidden".utf8).write(to: treeSource.appendingPathComponent(".hidden.txt"))
            try ICloudFolder.upload(
                localSource: treeSource,
                folder: icloudCloud,
                destinationPath: "uploaded-tree",
                isDirectory: true,
                allowOverwrite: false,
                read: ICloudCoordinatedRead(),
                progress: { _ in }
            )
            let uploadedTree = icloudCloud.appendingPathComponent("uploaded-tree", isDirectory: true)
            check(FileManager.default.fileExists(atPath: uploadedTree.appendingPathComponent("visible.txt").path),
                  "iCloud upload copies visible files")
            check(FileManager.default.fileExists(atPath: uploadedTree.appendingPathComponent(".hidden.txt").path),
                  "iCloud upload copies hidden files")
            var isDirectory: ObjCBool = false
            check(FileManager.default.fileExists(
                atPath: uploadedTree.appendingPathComponent("empty-dir").path,
                isDirectory: &isDirectory
            ) && isDirectory.boolValue, "iCloud upload preserves empty directories")
        } catch {
            check(false, "iCloud folder upload failed: \(error)")
        }

        // Existing files are skipped unless replacement was explicitly allowed,
        // and skipped bytes are not reported as copied.
        let conflictCloud = icloudCloud.appendingPathComponent("conflict-cloud.txt")
        let conflictLocal = icloudCloud.appendingPathComponent("conflict-local.txt")
        do {
            try Data("cloud-old".utf8).write(to: conflictCloud)
            try Data("local-new".utf8).write(to: conflictLocal)
            let skipProgress = UploadProgressLog()
            try ICloudFolder.upload(
                localSource: conflictLocal,
                folder: icloudCloud,
                destinationPath: "conflict-cloud.txt",
                isDirectory: false,
                allowOverwrite: false,
                read: ICloudCoordinatedRead(),
                progress: { skipProgress.append($0) }
            )
            check((try? String(contentsOf: conflictCloud, encoding: .utf8)) == "cloud-old",
                  "iCloud upload keeps an existing file without overwrite")
            check(skipProgress.snapshot.allSatisfy { $0 == 0 },
                  "skipped conflict bytes are not reported as copied")

            try ICloudFolder.upload(
                localSource: conflictLocal,
                folder: icloudCloud,
                destinationPath: "conflict-cloud.txt",
                isDirectory: false,
                allowOverwrite: true,
                read: ICloudCoordinatedRead(),
                progress: { _ in }
            )
            check((try? String(contentsOf: conflictCloud, encoding: .utf8)) == "local-new",
                  "iCloud upload replaces an existing file after confirmation")
            check((try? String(contentsOf: conflictLocal, encoding: .utf8)) == "local-new",
                  "iCloud upload preserves the local source")
        } catch {
            check(false, "iCloud conflict upload failed: \(error)")
        }

        // Chunked copy reports real bytes before the final publish.
        let chunkSize = 4 * 1024 * 1024
        let chunkSource = icloudCloud.appendingPathComponent("chunk-source.bin")
        do {
            try writeBytes(chunkSource, size: chunkSize, seed: 0x2A)
            let chunkProgress = UploadProgressLog()
            try ICloudFolder.upload(
                localSource: chunkSource,
                folder: icloudCloud,
                destinationPath: "chunk-destination.bin",
                isDirectory: false,
                allowOverwrite: false,
                read: ICloudCoordinatedRead(),
                progress: { chunkProgress.append($0) }
            )
            let values = chunkProgress.snapshot
            let destination = icloudCloud.appendingPathComponent("chunk-destination.bin")
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            check(values.contains { $0 > 0 && $0 < Int64(chunkSize) },
                  "iCloud upload reports intermediate chunk progress")
            check(values.last == Int64(chunkSize), "iCloud upload reports the final copied size")
            check(size == chunkSize, "iCloud upload publishes the complete file")
            check((try? chunkSource.resourceValues(forKeys: [.fileSizeKey]).fileSize) == chunkSize,
                  "iCloud chunked upload leaves the source intact")
        } catch {
            check(false, "iCloud chunk progress upload failed: \(error)")
        }

        // Path containment rejects uploading a source into itself.
        let containmentSource = icloudCloud.appendingPathComponent("contain-source", isDirectory: true)
        let containmentFolder = containmentSource.appendingPathComponent("inner", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: containmentFolder, withIntermediateDirectories: true)
            let rejected = try? ICloudFolder.upload(
                localSource: containmentSource,
                folder: containmentFolder,
                destinationPath: "copy",
                isDirectory: true,
                allowOverwrite: false,
                read: ICloudCoordinatedRead(),
                progress: { _ in }
            )
            check(rejected == nil, "iCloud upload rejects a destination inside the source")
        } catch {
            check(false, "iCloud containment fixture failed: \(error)")
        }

        // Symlinked sources are never followed.
        let symlinkSource = icloudCloud.appendingPathComponent("symlink-source.bin")
        do {
            try FileManager.default.createSymbolicLink(at: symlinkSource, withDestinationURL: chunkSource)
            let rejected = try? ICloudFolder.upload(
                localSource: symlinkSource,
                folder: icloudCloud,
                destinationPath: "symlink-copy.bin",
                isDirectory: false,
                allowOverwrite: false,
                read: ICloudCoordinatedRead(),
                progress: { _ in }
            )
            check(rejected == nil, "iCloud upload rejects a symlinked source")
        } catch {
            check(false, "iCloud symlink fixture failed: \(error)")
        }

        // Cancellation between chunks leaves no published file and no staging.
        let icloudCancelSource = icloudCloud.appendingPathComponent("cancel-source.bin")
        do {
            try writeBytes(icloudCancelSource, size: 8 * 1024 * 1024, seed: 0x5C)
            let icloudCancelBox = UploadCancelBox()
            let icloudCancelTask = Task.detached {
                try await Task.sleep(nanoseconds: 100_000_000)
                try ICloudFolder.upload(
                    localSource: icloudCancelSource,
                    folder: icloudCloud,
                    destinationPath: "cancelled-upload.bin",
                    isDirectory: false,
                    allowOverwrite: false,
                    read: ICloudCoordinatedRead(),
                    progress: { bytes in
                        if bytes >= 1 << 20 { icloudCancelBox.requestCancel() }
                    }
                )
            }
            icloudCancelBox.attach(icloudCancelTask)
            var cancelled = false
            do {
                try await icloudCancelTask.value
            } catch is CancellationError {
                cancelled = true
            } catch {
                check(false, "iCloud upload cancellation raised \(error)")
            }
            check(cancelled, "iCloud upload honours cancellation between chunks")
            check(!FileManager.default.fileExists(atPath: icloudCloud.appendingPathComponent("cancelled-upload.bin").path),
                  "cancelled iCloud upload publishes nothing")
            let stagingLeftovers = ((try? FileManager.default.contentsOfDirectory(atPath: icloudCloud.path)) ?? [])
                .filter { $0.hasPrefix(".downdone-upload-") }
            check(stagingLeftovers.isEmpty, "cancelled iCloud upload removes its staging file")
            check((try? icloudCancelSource.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                    == 8 * 1024 * 1024, "cancelled iCloud upload leaves the source intact")
        } catch {
            check(false, "iCloud cancellation fixture failed: \(error)")
        }

        // MARK: - Real rclone local backend

        print("— rclone local backend: file/folder/empty/hidden/conflict")
        let rclonePath: String
        if let found = RcloneLocator.candidates(customPath: nil).first {
            rclonePath = found
        } else {
            print("FAIL: rclone not found")
            exit(1)
        }
        let localConfig = root.appendingPathComponent("local-upload.conf")
        try? Data("[LOCALUPLOAD]\ntype = local\n".utf8).write(to: localConfig)
        let localWrapper = try! writeScript(
            """
            #!/bin/sh
            cd "\(root.path)"
            exec "\(rclonePath)" --config "\(localConfig.path)" "$@"
            """,
            name: "rclone-local-upload.sh"
        )
        let localService = RcloneService(executableURL: localWrapper)
        let realEngine = RcloneDownloadEngine(
            serviceProvider: { _ in localService },
            aria2Locator: { nil }
        )

        func makeUploadJob(
            source: URL,
            isDirectory: Bool,
            destination: String,
            allowOverwrite: Bool,
            remoteName: String = "LOCALUPLOAD",
            addedAt: Date = Date()
        ) -> DownloadJob {
            DownloadJob(
                accountID: "local-upload",
                remoteName: remoteName,
                providerID: .dropbox,
                engineID: .rclone,
                resourceType: isDirectory ? .folder : .file,
                sourcePath: source.path,
                name: source.lastPathComponent,
                isDirectory: isDirectory,
                destinationURL: source,
                expectedSize: isDirectory ? nil : (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init),
                allowOverwrite: allowOverwrite,
                addedAt: addedAt,
                direction: .upload,
                destinationRemotePath: destination
            )
        }

        let sourceRoot = root.appendingPathComponent("source", isDirectory: true)
        let payload = sourceRoot.appendingPathComponent("Payload", isDirectory: true)
        let nested = payload.appendingPathComponent("nested", isDirectory: true)
        let hiddenDir = payload.appendingPathComponent(".ssh", isDirectory: true)
        let emptyDir = payload.appendingPathComponent("empty-dir", isDirectory: true)
        let destinationRoot = root.appendingPathComponent("destination", isDirectory: true)
        let destinationPayload = destinationRoot.appendingPathComponent("Payload", isDirectory: true)
        let destinationNested = destinationPayload.appendingPathComponent("nested", isDirectory: true)
        try? FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: destinationNested, withIntermediateDirectories: true)
        try? Data("new-root".utf8).write(to: payload.appendingPathComponent("root.txt"))
        try? Data("new-nested".utf8).write(to: nested.appendingPathComponent("file.txt"))
        try? Data("brand-new".utf8).write(to: payload.appendingPathComponent("new.txt"))
        try? Data("".utf8).write(to: payload.appendingPathComponent("empty.txt"))
        try? Data("hidden".utf8).write(to: payload.appendingPathComponent(".hidden"))
        try? Data("secret".utf8).write(to: hiddenDir.appendingPathComponent("config"))
        try? Data("old-root".utf8).write(to: destinationPayload.appendingPathComponent("root.txt"))
        try? Data("old-nested".utf8).write(to: destinationNested.appendingPathComponent("file.txt"))
        try? Data("keep".utf8).write(to: destinationPayload.appendingPathComponent("keep.txt"))

        let folderJob = makeUploadJob(
            source: payload,
            isDirectory: true,
            destination: "destination/Payload",
            allowOverwrite: false
        )
        do {
            try await realEngine.download(job: folderJob, progress: { _ in })
            check(true, "folder upload completed with real rclone local backend")
        } catch {
            check(false, "folder upload failed: \(error)")
        }
        func text(_ url: URL) -> String? {
            try? String(contentsOf: url, encoding: .utf8)
        }
        check(text(destinationPayload.appendingPathComponent("root.txt")) == "old-root",
              "ignore-existing keeps an existing root file")
        check(text(destinationNested.appendingPathComponent("file.txt")) == "old-nested",
              "ignore-existing keeps an existing nested file")
        check(text(destinationPayload.appendingPathComponent("keep.txt")) == "keep",
              "unrelated cloud files are never deleted")
        check(text(destinationPayload.appendingPathComponent("new.txt")) == "brand-new",
              "new files are uploaded")
        check(FileManager.default.fileExists(atPath: destinationPayload.appendingPathComponent("empty.txt").path)
                && (try? Data(contentsOf: destinationPayload.appendingPathComponent("empty.txt")))?.isEmpty == true,
              "empty files are uploaded")
        check(text(destinationPayload.appendingPathComponent(".hidden")) == "hidden",
              "hidden files are uploaded")
        check(text(hiddenDir.appendingPathComponent("config")) == "secret"
                && text(destinationPayload.appendingPathComponent(".ssh/config")) == "secret",
              "hidden directories and their contents are uploaded")
        check(FileManager.default.fileExists(atPath: destinationPayload.appendingPathComponent("empty-dir").path),
              "empty directories are created")
        check(text(payload.appendingPathComponent("root.txt")) == "new-root"
                && text(nested.appendingPathComponent("file.txt")) == "new-nested"
                && text(hiddenDir.appendingPathComponent("config")) == "secret",
              "local originals are preserved after folder upload")

        let replaceSource = sourceRoot.appendingPathComponent("replace.txt")
        let replaceTarget = destinationRoot.appendingPathComponent("replace.txt")
        try? Data("new-value".utf8).write(to: replaceSource)
        try? Data("old-value".utf8).write(to: replaceTarget)
        let replaceJob = makeUploadJob(
            source: replaceSource,
            isDirectory: false,
            destination: "destination/replace.txt",
            allowOverwrite: true
        )
        do {
            try await realEngine.download(job: replaceJob, progress: { _ in })
            check(text(replaceTarget) == "new-value", "explicit replace overwrites a conflicting file")
        } catch {
            check(false, "explicit replace upload failed: \(error)")
        }

        let skipSource = sourceRoot.appendingPathComponent("skip.txt")
        let skipTarget = destinationRoot.appendingPathComponent("skip.txt")
        try? Data("new-value".utf8).write(to: skipSource)
        try? Data("old-value".utf8).write(to: skipTarget)
        let skipJob = makeUploadJob(
            source: skipSource,
            isDirectory: false,
            destination: "destination/skip.txt",
            allowOverwrite: false
        )
        do {
            try await realEngine.download(job: skipJob, progress: { _ in })
            check(text(skipTarget) == "old-value", "ignore-existing keeps a conflicting single file")
            check(text(skipSource) == "new-value", "local file is untouched after a skipped conflict")
        } catch {
            check(false, "ignore-existing upload failed: \(error)")
        }

        // MARK: - Malformed persisted/retried destinations

        print("— Execution-time destination validation")
        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let counter = CallCounter()
        let guardedEngine = RcloneDownloadEngine(
            serviceProvider: { _ in
                counter.increment()
                return localService
            },
            aria2Locator: { nil }
        )
        let badPathJob = makeUploadJob(
            source: localSource,
            isDirectory: false,
            destination: "../escape.txt",
            allowOverwrite: false
        )
        do {
            try await guardedEngine.download(job: badPathJob, progress: { _ in })
            check(false, "malformed persisted destination was executed")
        } catch {
            check(error is UploadPathError, "malformed persisted destination throws UploadPathError")
        }
        let badRemoteJob = makeUploadJob(
            source: localSource,
            isDirectory: false,
            destination: "safe.txt",
            allowOverwrite: false,
            remoteName: "Bad:Remote"
        )
        do {
            try await guardedEngine.download(job: badRemoteJob, progress: { _ in })
            check(false, "malformed persisted remote name was executed")
        } catch {
            check(error is UploadPathError, "malformed persisted remote name throws UploadPathError")
        }
        check(counter.value == 0, "invalid upload jobs never start an rclone process")
        check(RcloneDownloadEngine.uploadArguments(for: badPathJob).isEmpty,
              "command builder refuses malformed destinations")
        check(RcloneDownloadEngine.uploadArguments(for: folderJob).first == "copy",
              "folder upload uses rclone copy")
        check(RcloneDownloadEngine.uploadArguments(for: skipJob).contains("--ignore-existing"),
              "conflict-safe upload passes --ignore-existing")
        check(!RcloneDownloadEngine.uploadArguments(for: replaceJob).contains("--ignore-existing"),
              "explicit replace omits --ignore-existing")
        let uploadArgs = RcloneDownloadEngine.uploadArguments(for: skipJob)
        check(!uploadArgs.contains("sync") && !uploadArgs.contains("move") && !uploadArgs.contains("delete"),
              "upload command never uses sync/move/delete")

        // MARK: - Cancellation and failures with a fake runner

        print("— Cancellation and failures with fake runner")
        let startedMarker = root.appendingPathComponent("started.marker")
        let hangScript = try! writeScript(
            """
            #!/bin/sh
            touch "\(startedMarker.path)"
            sleep 30
            """,
            name: "fake-upload-hang.sh"
        )
        let hangEngine = RcloneDownloadEngine(
            serviceProvider: { _ in RcloneService(executableURL: hangScript) },
            aria2Locator: { nil }
        )
        let cancelSource = sourceRoot.appendingPathComponent("cancel.txt")
        try? Data("cancel-me".utf8).write(to: cancelSource)
        let cancelJob = makeUploadJob(
            source: cancelSource,
            isDirectory: false,
            destination: "destination/cancel.txt",
            allowOverwrite: false
        )
        let cancelTask = Task { try await hangEngine.download(job: cancelJob, progress: { _ in }) }
        let started = await waitUntil { FileManager.default.fileExists(atPath: startedMarker.path) }
        check(started, "fake rclone process started")
        cancelTask.cancel()
        do {
            try await cancelTask.value
            check(false, "cancelled upload returned success")
        } catch is CancellationError {
            check(true, "cancelled upload throws CancellationError")
        } catch {
            check(true, "cancelled upload aborts with an error")
        }
        check(text(cancelSource) == "cancel-me", "cancelled upload leaves the local source intact")
        check(!FileManager.default.fileExists(atPath: destinationRoot.appendingPathComponent("cancel.txt").path),
              "cancelled upload writes nothing to the destination")

        let permissionScript = try! writeScript(
            """
            #!/bin/sh
            echo '{"level":"error","msg":"insufficient_permissions: need write access"}' >&2
            exit 1
            """,
            name: "fake-upload-permission.sh"
        )
        let permissionEngine = RcloneDownloadEngine(
            serviceProvider: { _ in RcloneService(executableURL: permissionScript) },
            aria2Locator: { nil }
        )
        do {
            try await permissionEngine.download(job: skipJob, progress: { _ in })
            check(false, "permission failure returned success")
        } catch let error as DownloadEngineError {
            check(error == .uploadPermissionDenied, "permission failure maps to typed uploadPermissionDenied")
        } catch {
            check(false, "permission failure mapped to unexpected error: \(error)")
        }

        let genericFailureScript = try! writeScript(
            """
            #!/bin/sh
            echo "input/output error while reading source" >&2
            exit 1
            """,
            name: "fake-upload-failure.sh"
        )
        let genericEngine = RcloneDownloadEngine(
            serviceProvider: { _ in RcloneService(executableURL: genericFailureScript) },
            aria2Locator: { nil }
        )
        do {
            try await genericEngine.download(job: skipJob, progress: { _ in })
            check(false, "generic failure returned success")
        } catch let error as DownloadEngineError {
            if case .rcloneFailed = error {
                check(true, "generic failure maps to rcloneFailed, not permission")
            } else {
                check(false, "generic failure mapped to \(error)")
            }
        } catch {
            check(false, "generic failure mapped to unexpected error: \(error)")
        }

        // MARK: - Permission classification

        print("— Permission classification")
        check(RcloneDownloadEngine.isUploadPermissionMessage("insufficient_permissions"), "insufficient_permissions detected")
        check(RcloneDownloadEngine.isUploadPermissionMessage("insufficient authentication scopes"), "missing scopes detected")
        check(RcloneDownloadEngine.isUploadPermissionMessage("403 Forbidden"), "403 detected")
        check(RcloneDownloadEngine.isUploadPermissionMessage("access_denied"), "access_denied detected")
        check(!RcloneDownloadEngine.isUploadPermissionMessage("insufficient storage quota exceeded"),
              "storage quota is not treated as missing permission")
        check(!RcloneDownloadEngine.isUploadPermissionMessage("no space left on device"),
              "disk full is not treated as missing permission")
        check(!RcloneDownloadEngine.isUploadPermissionMessage("connection reset by peer"),
              "network reset is not treated as missing permission")
        check(!DownloadManager.isTransientNetworkError(DownloadEngineError.uploadPermissionDenied),
              "typed permission error is not auto-retried as a network failure")

        // MARK: - History round-trip and old records

        print("— History round-trip and old records")
        let historyURL = root.appendingPathComponent("upload-history.json")
        let historyStore = DownloadHistoryStore(fileURL: historyURL)
        var persistedUpload = uploadJob
        persistedUpload.status = .completed
        do {
            try historyStore.save([persistedUpload])
            let loaded = historyStore.load()
            let restored = loaded.first
            check(restored?.direction == .upload, "upload direction survives history round-trip")
            check(restored?.destinationRemotePath == "folder/file.txt",
                  "upload destination survives history round-trip")
            check(restored?.allowOverwrite == false, "conflict policy survives history round-trip")
            check(restored?.displayStatusTitle == L10n.t("Uploaded"),
                  "restored completed upload keeps upload direction")
        } catch {
            check(false, "upload history save/load failed: \(error)")
        }

        let oldHistoryURL = root.appendingPathComponent("old-history.json")
        var oldDownload = DownloadJob(
            accountID: "legacy",
            remoteName: "LEGACY",
            sourcePath: "old/file.txt",
            name: "file.txt",
            isDirectory: false,
            destinationURL: root.appendingPathComponent("legacy.txt"),
            expectedSize: nil,
            allowOverwrite: false
        )
        oldDownload.status = .completed
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode([oldDownload.persisted])
            var object = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
            object[0].removeValue(forKey: "direction")
            object[0].removeValue(forKey: "destinationRemotePath")
            object[0]["schemaVersion"] = 4
            let legacyData = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try legacyData.write(to: oldHistoryURL)
            let restored = DownloadHistoryStore(fileURL: oldHistoryURL).load().first
            check(restored?.direction == .download, "old history without direction decodes as download")
            check(restored?.destinationRemotePath == "", "old history has empty remote destination")
            check(restored?.isUpload == false, "old history is never treated as an upload")
        } catch {
            check(false, "legacy history fixture failed: \(error)")
        }

        // MARK: - Manager retry, reconnect and transfer identity

        print("— Manager retry, reconnect and transfer identity")
        @MainActor
        final class ScriptedUploadEngine: DownloadEngine {
            enum Outcome {
                case complete
                case fail(Error)
            }
            let kind: DownloadEngineKind = .rclone
            var attempts = 0
            var outcomes: [Outcome]
            init(outcomes: [Outcome]) { self.outcomes = outcomes }
            func download(
                job: DownloadJob,
                progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
            ) async throws {
                attempts += 1
                let outcome = outcomes.isEmpty ? .complete : outcomes.removeFirst()
                switch outcome {
                case .complete:
                    progress(DownloadEngineProgress(bytes: job.expectedSize ?? 0, totalBytes: job.expectedSize ?? 0))
                case .fail(let error):
                    throw error
                }
            }
        }

        func managerRequest(_ source: URL, overwrite: Bool = false) -> DownloadRequest {
            DownloadRequest(
                uploadSourceURL: source,
                accountID: "app:upload-manager",
                remoteName: "REMOTE",
                providerID: .dropbox,
                engineID: .rclone,
                destinationRemotePath: "dest/\(source.lastPathComponent)",
                name: source.lastPathComponent,
                isDirectory: false,
                expectedSize: 4,
                allowOverwrite: overwrite
            )
        }

        let retryEngine = ScriptedUploadEngine(outcomes: [
            .fail(DownloadEngineError.rcloneFailed("temporary failure")),
            .complete
        ])
        let retryManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: root.appendingPathComponent("retry-history.json")),
            rcloneEngine: retryEngine,
            networkRetryDebounceSeconds: 0,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )
        let retrySource = sourceRoot.appendingPathComponent("retry.txt")
        try? Data("retry".utf8).write(to: retrySource)
        let retryID = retryManager.enqueue([managerRequest(retrySource)])[0]
        _ = await waitUntil { retryManager.jobs.first(where: { $0.id == retryID })?.status == .failed }
        check(retryManager.jobs.first(where: { $0.id == retryID })?.allowOverwrite == false,
              "failed upload keeps its conflict policy")
        let retriedID = retryManager.retry(jobID: retryID)
        check(retriedID == retryID, "upload retry reuses the same job id")
        check(retryManager.jobs.first(where: { $0.id == retryID })?.allowOverwrite == false,
              "retry does not silently grant overwrite permission")
        _ = await waitUntil { retryManager.jobs.first(where: { $0.id == retryID })?.status == .completed }
        check(retryManager.jobs.first(where: { $0.id == retryID })?.status == .completed,
              "retried upload completes")
        check(retryManager.jobs.first(where: { $0.id == retryID })?.allowOverwrite == false,
              "completed retry still preserves conflict policy")

        let permissionManagerEngine = ScriptedUploadEngine(outcomes: [.fail(DownloadEngineError.uploadPermissionDenied)])
        let permissionManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: root.appendingPathComponent("permission-history.json")),
            rcloneEngine: permissionManagerEngine,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )
        let permissionSource = sourceRoot.appendingPathComponent("permission.txt")
        try? Data("no-access".utf8).write(to: permissionSource)
        let permissionID = permissionManager.enqueue([managerRequest(permissionSource)])[0]
        _ = await waitUntil {
            permissionManager.jobs.first(where: { $0.id == permissionID })?.status == .failed
        }
        let permissionJob = permissionManager.jobs.first(where: { $0.id == permissionID })
        check(permissionJob?.status == .failed, "permission failure finishes the upload")
        check(permissionJob?.uploadNeedsReconnect == true,
              "typed permission failure marks the upload for reconnect")
        check(permissionJob?.errorMessage?.isEmpty == false,
              "typed permission failure still has a user-visible message")
        let localizedFailureEngine = ScriptedUploadEngine(outcomes: [
            .fail(DownloadEngineError.rcloneFailed("Локальная ошибка: доступ запрещён"))
        ])
        let localizedManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: root.appendingPathComponent("localized-history.json")),
            rcloneEngine: localizedFailureEngine,
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )
        let localizedID = localizedManager.enqueue([managerRequest(permissionSource)])[0]
        _ = await waitUntil {
            localizedManager.jobs.first(where: { $0.id == localizedID })?.status == .failed
        }
        check(localizedManager.jobs.first(where: { $0.id == localizedID })?.uploadNeedsReconnect == false,
              "localized failure text alone never triggers reconnect UI")

        // Same local source uploaded to two clouds/folders plus a download to
        // the same path must remain three distinct attention cards.
        let identityHistoryURL = root.appendingPathComponent("identity-history.json")
        let identitySource = sourceRoot.appendingPathComponent("identity.txt")
        try? Data("identity".utf8).write(to: identitySource)
        func failedUpload(_ destination: String, remote: String = "REMOTE", added: TimeInterval) -> DownloadJob {
            let date = Date(timeIntervalSince1970: 1_000 + added)
            var job = makeUploadJob(
                source: identitySource,
                isDirectory: false,
                destination: destination,
                allowOverwrite: false,
                remoteName: remote,
                addedAt: date
            )
            job.status = .failed
            job.completedAt = date
            return job
        }
        var failedDownload = DownloadJob(
            accountID: "legacy",
            remoteName: "REMOTE",
            sourcePath: "remote/identity.txt",
            name: "identity.txt",
            isDirectory: false,
            destinationURL: identitySource,
            expectedSize: nil,
            allowOverwrite: false,
            addedAt: Date(timeIntervalSince1970: 1_001)
        )
        failedDownload.status = .failed
        failedDownload.completedAt = Date(timeIntervalSince1970: 1_001)
        let identityJobs = [
            failedUpload("dest/one.txt", added: 1),
            failedUpload("dest/two.txt", added: 2),
            failedDownload
        ]
        try? DownloadHistoryStore(fileURL: identityHistoryURL).save(identityJobs)
        let identityManager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: DownloadHistoryStore(fileURL: identityHistoryURL),
            serviceProvider: { _ in throw AccountError.rcloneUnavailable }
        )
        check(identityManager.attentionJobs.count == 3,
              "uploads to different destinations and a download stay distinct cards")
        let firstIdentityID = identityJobs[0].id
        check(identityManager.removeJob(jobID: firstIdentityID), "failed upload card can be removed")
        check(identityManager.jobs.count == 2,
              "removing one upload does not remove other uploads or the download")
        check(identityManager.jobs.contains { $0.id == identityJobs[1].id },
              "upload to another destination survives removal")
        check(identityManager.jobs.contains { $0.id == identityJobs[2].id },
              "download to the same local path survives removal")

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ UPLOAD ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}

private final class UploadProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []

    func append(_ value: Int64) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var snapshot: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class UploadCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?
    private var requested = false

    func attach(_ task: Task<Void, Error>) {
        lock.lock()
        self.task = task
        let cancelNow = requested
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func requestCancel() {
        lock.lock()
        requested = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}
