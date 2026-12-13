import Foundation

/// Queue-managed engine executing selective ZIP/ZIP64 extraction plans with:
/// - pre-flight uncompressed disk-space verification
/// - external SSD volume UUID binding & reconnect checks
/// - pause/resume & restart recovery via archive version + local CRC32 verification
/// - zero secret persistence (ArchiveExtractionPlanStore contains no tokens or signed URLs)
@MainActor
final class ArchiveExtractionDownloadEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .archiveExtract

    private let reader: RemoteFileReader
    private let planStore: ArchiveExtractionPlanStore
    private let indexCache: ArchiveIndexCache
    private let extractionEngine: ArchiveExtractionEngine
    private let mountedDisks: () -> [LocalDisk]
    private let availableSpaceProvider: (URL) -> Int64?

    private var activeTasks: [UUID: Task<ArchiveExtractionBatchResult, Error>] = [:]
    private var pausedJobIDs: Set<UUID> = []

    static let tempHeadroomBytes: UInt64 = 16 * 1024 * 1024

    init(
        reader: RemoteFileReader = RemoteFileReader(),
        planStore: ArchiveExtractionPlanStore = .shared,
        indexCache: ArchiveIndexCache = .shared,
        mountedDisks: @escaping () -> [LocalDisk] = LocalStorage.mountedDisks,
        availableSpaceProvider: @escaping (URL) -> Int64? = ArchiveExtractionDownloadEngine.systemAvailableSpace(at:)
    ) {
        self.reader = reader
        self.planStore = planStore
        self.indexCache = indexCache
        self.extractionEngine = ArchiveExtractionEngine(reader: reader)
        self.mountedDisks = mountedDisks
        self.availableSpaceProvider = availableSpaceProvider
    }

    nonisolated static func systemAvailableSpace(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values?.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        guard let plan = planStore.load(jobID: job.id) else {
            throw ArchiveError.corruptedArchive("Extraction plan is unavailable.")
        }
        let target = try plan.targetDescriptor.toRemoteTarget()
        let isResuming = job.metadata["archiveResume"] == "true"

        // 1. Validate destination folder & pre-flight free disk space BEFORE network range reads
        let destRoot = job.destinationURL
        let fileEntries = plan.fileEntries
        let remainingBytesToWrite: UInt64 = fileEntries.reduce(UInt64(0)) { partial, entry in
            let subComps = entry.path.split(separator: "/").map(String.init)
            let fileURL = subComps.reduce(destRoot) { $0.appendingPathComponent($1, isDirectory: false) }
            if (isResuming || !plan.allowOverwrite) && ArchiveExtractionEngine.verifyExistingFile(at: fileURL, entry: entry) {
                return partial
            }
            return partial &+ entry.uncompressedSize
        }
        let requiredWithHeadroom = remainingBytesToWrite > 0
            ? (remainingBytesToWrite &+ Self.tempHeadroomBytes)
            : 0
        if requiredWithHeadroom > 0, let available = availableSpaceProvider(destRoot) {
            if available < 0 || UInt64(available) < requiredWithHeadroom {
                throw ArchiveError.insufficientDiskSpace(
                    required: Int64(min(requiredWithHeadroom, UInt64(Int64.max))),
                    available: available
                )
            }
        }

        // 2. Capture external drive verification closure (if bound to removable volume)
        let boundExternal = job.externalDestination
        let expectedRootPath = boundExternal.flatMap { ext in
            ext.connectedDisk(in: mountedDisks())?.url.standardizedFileURL.path
        }
        let destinationVerifier: @Sendable () async throws -> Void = {
            if let boundExternal {
                let valid = await MainActor.run { [self] in
                    let disks = self.mountedDisks()
                    guard let connected = boundExternal.connectedDisk(in: disks) else {
                        return false
                    }
                    if let expectedRootPath, connected.url.standardizedFileURL.path != expectedRootPath {
                        return false
                    }
                    return true
                }
                if !valid {
                    throw CancellationError()
                }
            }
        }
        try await destinationVerifier()
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

        let totalCompressed = Int64(plan.totalCompressedBytes)
        let totalUncompressed = Int64(plan.totalUncompressedBytes)
        let totalFiles = fileEntries.count
        progress(
            DownloadEngineProgress(
                bytes: 0,
                totalBytes: totalCompressed > 0 ? totalCompressed : nil,
                stage: .downloading,
                archiveExtractedFiles: 0,
                archiveTotalFiles: totalFiles,
                archiveUncompressedWritten: 0,
                archiveUncompressedTotal: totalUncompressed
            )
        )

        let engine = self.extractionEngine
        let indexCache = self.indexCache
        let index = plan.archiveIndex
        let entries = plan.entries
        let allowOverwrite = plan.allowOverwrite

        let task = Task<ArchiveExtractionBatchResult, Error> {
            try await engine.extract(
                index: index,
                entries: entries,
                target: target,
                destinationRoot: destRoot,
                allowOverwrite: allowOverwrite,
                reuseVerifiedExistingOnResume: isResuming,
                indexCache: indexCache,
                destinationVerifier: destinationVerifier,
                onProgress: { snapshot in
                    Task { @MainActor in
                        progress(
                            DownloadEngineProgress(
                                bytes: snapshot.networkBytesReceived,
                                totalBytes: snapshot.networkBytesTotal > 0 ? snapshot.networkBytesTotal : nil,
                                stage: .downloading,
                                archiveExtractedFiles: snapshot.completedFiles,
                                archiveTotalFiles: snapshot.totalFiles,
                                archiveUncompressedWritten: snapshot.decompressedBytesWritten,
                                archiveUncompressedTotal: snapshot.decompressedBytesTotal,
                                archiveCurrentEntry: snapshot.currentEntryName
                            )
                        )
                    }
                }
            )
        }
        activeTasks[job.id] = task
        defer { activeTasks.removeValue(forKey: job.id) }

        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            if pausedJobIDs.remove(job.id) != nil {
                throw DownloadEngineError.pausedByUser
            }
            let writtenSum = result.extractedFiles.reduce(Int64(0)) { $0 + Int64($1.bytesWritten) }
            progress(
                DownloadEngineProgress(
                    bytes: result.metrics.bytesTransferred,
                    totalBytes: result.metrics.bytesTransferred > 0 ? result.metrics.bytesTransferred : totalCompressed,
                    stage: .finishing,
                    archiveExtractedFiles: totalFiles,
                    archiveTotalFiles: totalFiles,
                    archiveUncompressedWritten: writtenSum,
                    archiveUncompressedTotal: totalUncompressed
                )
            )
        } catch is CancellationError {
            if pausedJobIDs.remove(job.id) != nil {
                throw DownloadEngineError.pausedByUser
            }
            throw CancellationError()
        }
    }

    func pause(jobID: UUID) async {
        pausedJobIDs.insert(jobID)
        activeTasks[jobID]?.cancel()
    }

    func prepareForTermination() async {
        for (jobID, task) in activeTasks {
            pausedJobIDs.insert(jobID)
            task.cancel()
        }
    }

    func cleanupRemovedJob(_ job: DownloadJob) {
        planStore.remove(jobID: job.id)
    }
}
