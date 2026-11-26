import Foundation

/// Ссылка, обнаруженная в будущем встроенном браузере после действия пользователя.
/// Cookies и заголовки сессии сюда намеренно не входят.
struct BrowserDownloadCandidate: Sendable {
    let url: URL
    let suggestedFilename: String?
    let userInitiated: Bool
}

enum BrowserDownloadResolverError: LocalizedError, Equatable {
    case notUserInitiated
    case webPage
    case unsupportedResource

    var errorDescription: String? {
        switch self {
        case .notUserInitiated:
            L10n.t("Download can only be started after an explicit user action.")
        case .webPage:
            L10n.t("This is a web page, not a direct file.")
        case .unsupportedResource:
            L10n.t("The detected resource is not supported as a file.")
        }
    }
}

protocol BrowserDownloadResolving: Sendable {
    func makeDownloadRequest(
        candidate: BrowserDownloadCandidate,
        destinationDirectory: URL,
        allowOverwrite: Bool
    ) async throws -> DownloadRequest
}

/// Заготовка для этапа 6. Компонент уже умеет превратить обнаруженную
/// HTTP-ссылку в обычный DownloadRequest, но не запускает WKWebView и
/// не передаёт cookies в aria2.
struct BrowserDownloadResolver: BrowserDownloadResolving {
    private let httpResolver: HTTPResolver

    init(httpResolver: HTTPResolver = HTTPResolver()) {
        self.httpResolver = httpResolver
    }

    func makeDownloadRequest(
        candidate: BrowserDownloadCandidate,
        destinationDirectory: URL,
        allowOverwrite: Bool
    ) async throws -> DownloadRequest {
        guard candidate.userInitiated else {
            throw BrowserDownloadResolverError.notUserInitiated
        }

        let normalizedURL = try httpResolver.normalize(candidate.url)
        let info = try await httpResolver.analyze(normalizedURL)

        guard info.kind == .file else {
            throw info.kind == .webPage
                ? BrowserDownloadResolverError.webPage
                : BrowserDownloadResolverError.unsupportedResource
        }

        let requestedName = candidate.suggestedFilename
            .map { PublicURLPolicy.safeLocalName($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let name = requestedName ?? info.name
        let destination = destinationDirectory.appendingPathComponent(name, isDirectory: false)

        return DownloadRequest(
            accountID: "http",
            remoteName: "",
            publicKey: nil,
            providerID: .http,
            engineID: .aria2,
            resourceType: .file,
            sourcePath: normalizedURL.absoluteString,
            name: name,
            isDirectory: false,
            expectedSize: info.size,
            destinationURL: destination,
            allowOverwrite: allowOverwrite,
            metadata: info.metadata
        )
    }
}
