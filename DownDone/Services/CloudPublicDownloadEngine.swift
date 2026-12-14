import Foundation

enum CloudPublicEngineError: LocalizedError, Equatable {
    case invalidSourceURL
    case resolveFailed(String)
    case directUnavailable
    case browserRequired(String)

    var errorDescription: String? {
        switch self {
        case .invalidSourceURL:
            L10n.t("The source public link is invalid.")
        case .resolveFailed(let details):
            L10n.f("Could not get download URL from the public link: %@", details)
        case .directUnavailable:
            L10n.t("The provider did not return a direct download URL. The link may have expired — try opening it again.")
        case .browserRequired(let details):
            details.isEmpty ? CloudLinkErrorClassifier.defaultBrowserGuidance : details
        }
    }
}

/// Движок публичных ссылок облачных провайдеров (Google Drive, Dropbox,
/// OneDrive) — этап 7B.
///
/// Ключевое свойство: **повторное разрешение исходной публичной ссылки
/// при каждом запуске** — канонический адрес резолвера живёт долго, но
/// временные download URL провайдеров истекают, поэтому задание хранит
/// только исходную ссылку (`sourcePath`), а перед скачиванием движок
/// заново вызывает resolver провайдера и получает свежий прямой адрес.
///
/// Скачивание выполняет существующий Aria2DownloadEngine (с защищённым
/// loopback-proxy, повторами и докачкой): движок лишь подменяет оперативный
/// URL через `job.withTransientSource` — временный адрес живёт только
/// в рамках запуска и в историю не попадает. Отдельная очередь/прогресс/
/// отмена/повтор не создаются: всё делает DownloadManager.
@MainActor
final class CloudPublicDownloadEngine: PausableDownloadEngine {
    let kind: DownloadEngineKind = .cloudPublic

    private let aria2: Aria2DownloadEngine
    /// Повторное разрешение исходной публичной ссылки (реестр провайдеров).
    private let resolve: @MainActor (URL) async throws -> ResolvedLink
    private var pauseRequested: Set<UUID> = []
    private var resolveTasks: [UUID: Task<ResolvedLink, Error>] = [:]

    init(
        aria2: Aria2DownloadEngine = Aria2DownloadEngine(),
        resolve: @escaping @MainActor (URL) async throws -> ResolvedLink
    ) {
        self.aria2 = aria2
        self.resolve = resolve
    }

    func pause(jobID: UUID) async {
        pauseRequested.insert(jobID)
        resolveTasks[jobID]?.cancel()
        await aria2.pause(jobID: jobID)
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        defer {
            resolveTasks.removeValue(forKey: job.id)
            pauseRequested.remove(job.id)
            aria2.clearPauseRequest(for: job.id)
        }

        if Task.isCancelled {
            throw CancellationError()
        }
        if pauseRequested.contains(job.id) {
            throw DownloadEngineError.pausedByUser
        }

        guard !job.isDirectory else {
            throw CloudPublicEngineError.resolveFailed(
                L10n.t("the task is marked as a folder, but public folders can only be downloaded where supported by the provider")
            )
        }

        guard let source = URL(string: job.sourcePath) else {
            throw CloudPublicEngineError.invalidSourceURL
        }

        let maxAttempts = 1 + CloudLinkErrorClassifier.maxTemporaryURLRefreshAttempts
        var lastError: Error?

        for attempt in 1...maxAttempts {
            if Task.isCancelled {
                throw CancellationError()
            }
            if pauseRequested.contains(job.id) {
                throw DownloadEngineError.pausedByUser
            }

            let resolve = self.resolve
            let resolveTask = Task { @MainActor in
                try await resolve(source)
            }
            resolveTasks[job.id] = resolveTask

            let resolved: ResolvedLink
            do {
                resolved = try await withTaskCancellationHandler {
                    try await resolveTask.value
                } onCancel: {
                    resolveTask.cancel()
                }
            } catch is CancellationError {
                if pauseRequested.contains(job.id) && !Task.isCancelled {
                    throw DownloadEngineError.pausedByUser
                }
                throw CancellationError()
            } catch let error as CloudPublicLinkError {
                throw error
            } catch {
                throw CloudPublicEngineError.resolveFailed(error.localizedDescription)
            }
            resolveTasks.removeValue(forKey: job.id)

            if Task.isCancelled {
                throw CancellationError()
            }
            if pauseRequested.contains(job.id) {
                throw DownloadEngineError.pausedByUser
            }

            if resolved.resourceType == .webPage {
                // Never loop resolver -> browser -> resolver; surface browser requirement cleanly.
                let disposition = CloudLinkErrorClassifier.classify(resolved: resolved)
                throw CloudPublicEngineError.browserRequired(disposition.userMessage)
            }

            guard resolved.resourceType == .file,
                  let directString = resolved.payload["directURL"],
                  let direct = URL(string: directString) else {
                throw CloudPublicEngineError.directUnavailable
            }

            var extraMeta: [String: String] = [:]
            if let sha = DownloadIdentityEvidence.normalizedSHA256(
                resolved.payload["sha256"] ?? resolved.metadata["sha256"]
            ) {
                extraMeta[DownloadIdentityEvidence.MetadataKey.contentSHA256] = sha
            }
            if let objID = DownloadIdentityEvidence.cleanedNonEmpty(
                resolved.payload["providerObjectID"] ?? resolved.metadata["providerObjectID"]
            ) {
                extraMeta[DownloadIdentityEvidence.MetadataKey.providerObjectID] = objID
            }
            if let rev = DownloadIdentityEvidence.cleanedNonEmpty(
                resolved.payload["providerRevision"] ?? resolved.metadata["providerRevision"]
            ) {
                extraMeta[DownloadIdentityEvidence.MetadataKey.providerRevision] = rev
            }
            if let size = resolved.size {
                extraMeta[DownloadIdentityEvidence.MetadataKey.expectedTotalSize] = String(size)
            }
            let executionJob = job.withTransientSource(direct, mergingMetadata: extraMeta.isEmpty ? nil : extraMeta)
            do {
                try await aria2.download(job: executionJob, progress: progress)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch DownloadEngineError.pausedByUser {
                throw DownloadEngineError.pausedByUser
            } catch {
                lastError = error
                let disposition = CloudLinkErrorClassifier.classify(
                    error: error,
                    url: source,
                    isTemporaryDirectURL: true
                )
                if case .temporaryURLRefreshNeeded = disposition, attempt < maxAttempts {
                    // Wait briefly and refresh the short-lived direct URL from sourcePath (bounded max 2 refreshes).
                    try? await Task.sleep(for: .milliseconds(350))
                    continue
                }
                throw error
            }
        }

        throw lastError ?? CloudPublicEngineError.directUnavailable
    }

    func cancelQueued(job: DownloadJob) async {
        await aria2.cancelQueued(job: job)
    }
}
