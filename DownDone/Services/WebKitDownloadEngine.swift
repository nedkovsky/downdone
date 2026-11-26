import Foundation

enum WebKitDownloadError: LocalizedError, Equatable {
    case sessionUnavailable
    case downloadUnavailable
    case destinationExists
    case destinationUnavailable
    case cancelled
    case failed(String)
    case sizeMismatch(expected: Int64, actual: Int64)

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable:
            L10n.t("The browser session for this download is already closed.")
        case .downloadUnavailable:
            L10n.t("WebKit can no longer continue this download.")
        case .destinationExists:
            L10n.t("File already exists. Download was not started without overwrite permission.")
        case .destinationUnavailable:
            L10n.t("Destination folder is unavailable.")
        case .cancelled:
            L10n.t("WebKit download cancelled.")
        case .failed(let details):
            L10n.f("WebKit failed to download the file. %@", details)
        case .sizeMismatch(let expected, let actual):
            L10n.f("Downloaded file size mismatch: expected %lld, got %lld.", expected, actual)
        }
    }
}

@MainActor
protocol WebKitDownloadCoordinating: AnyObject {
    func runWebKitDownload(
        id: String,
        destination: URL,
        allowOverwrite: Bool,
        expectedSize: Int64?,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws

    func cancelQueuedWebKitDownload(id: String)
}

/// Тонкий адаптер между DownloadManager и изолированной WebKit-сессией.
/// DownloadManager не знает о WKWebView/WKDownload.
@MainActor
final class WebKitDownloadEngine: DownloadEngine {
    let kind: DownloadEngineKind = .webkit

    private let coordinator: (any WebKitDownloadCoordinating)?

    init(coordinator: (any WebKitDownloadCoordinating)?) {
        self.coordinator = coordinator
    }

    func download(
        job: DownloadJob,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        guard let coordinator else {
            throw WebKitDownloadError.sessionUnavailable
        }
        guard let downloadID = job.metadata["webkitDownloadID"], !downloadID.isEmpty else {
            throw WebKitDownloadError.downloadUnavailable
        }
        guard job.engineID == .webkit else {
            throw WebKitDownloadError.downloadUnavailable
        }

        try await coordinator.runWebKitDownload(
            id: downloadID,
            destination: job.destinationURL,
            allowOverwrite: job.allowOverwrite,
            expectedSize: job.expectedSize,
            progress: progress
        )
    }

    func cancelQueued(job: DownloadJob) async {
        guard let downloadID = job.metadata["webkitDownloadID"], !downloadID.isEmpty else {
            return
        }
        coordinator?.cancelQueuedWebKitDownload(id: downloadID)
    }
}
