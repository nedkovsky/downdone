import Foundation

/// Адаптер публичного HTTP-движка к универсальному интерфейсу DownloadEngine.
@MainActor
final class PublicDownloadEngineAdapter: PausableDownloadEngine {
    let kind: DownloadEngineKind = .publicHTTP

    private let engine: PublicDownloadEngine
    private var pauseRequested: Set<UUID> = []
    private var runningTasks: [UUID: Task<Void, Error>] = [:]

    init(engine: PublicDownloadEngine = PublicDownloadEngine()) {
        self.engine = engine
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        runningTasks[jobID]?.cancel()
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            runningTasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
        }

        if Task.isCancelled {
            throw CancellationError()
        }
        if pauseRequested.remove(job.id) != nil {
            throw DownloadEngineError.pausedByUser
        }

        guard let publicKey = job.publicKey else {
            throw DownloadEngineError.missingPublicKey
        }

        let engine = self.engine
        let task = Task {
            try await engine.download(
                publicKey: publicKey,
                sourcePath: job.sourcePath,
                isDirectory: job.isDirectory,
                destinationURL: job.destinationURL,
                expectedSize: job.expectedSize,
                allowOverwrite: job.allowOverwrite,
                expectedSHA256: job.metadata["sha256"],
                expectedMD5: job.metadata["md5"],
                progress: { snapshot in
                    let mapped = DownloadEngineProgress(
                        bytes: snapshot.bytes,
                        totalBytes: snapshot.totalBytes
                    )
                    Task { @MainActor in
                        progress(mapped)
                    }
                }
            )
        }
        runningTasks[job.id] = task

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            if pauseRequested.remove(job.id) != nil && !Task.isCancelled {
                throw DownloadEngineError.pausedByUser
            }
            throw CancellationError()
        }
    }
}
