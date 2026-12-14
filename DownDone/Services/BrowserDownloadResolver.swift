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

/// Deduplicates rapid/duplicate browser download triggers and prevents concurrent
/// confirmations from spawning multiple queue jobs for one user click.
struct BrowserDownloadEventDeduplicator: Sendable {
    enum Decision: Equatable, Sendable {
        case accept
        case duplicateIgnored
        case busyWithOtherDownload
    }

    private let debounceWindow: TimeInterval
    private var activeKey: String?
    private var recentEvents: [String: Date] = [:]

    init(debounceWindow: TimeInterval = 2.0) {
        self.debounceWindow = max(0, debounceWindow)
    }

    mutating func shouldAccept(
        url: URL?,
        suggestedFilename: String?,
        now: Date = Date()
    ) -> Decision {
        pruneExpired(now: now)
        let key = Self.fingerprint(url: url, suggestedFilename: suggestedFilename)

        if let activeKey {
            return activeKey == key ? .duplicateIgnored : .busyWithOtherDownload
        }
        if let lastSeen = recentEvents[key], now.timeIntervalSince(lastSeen) < debounceWindow {
            return .duplicateIgnored
        }

        recentEvents[key] = now
        activeKey = key
        return .accept
    }

    mutating func markReleased(url: URL?, suggestedFilename: String?, now: Date = Date()) {
        let key = Self.fingerprint(url: url, suggestedFilename: suggestedFilename)
        if activeKey == key {
            activeKey = nil
        }
        recentEvents[key] = now
    }

    mutating func reset() {
        activeKey = nil
        recentEvents.removeAll()
    }

    private mutating func pruneExpired(now: Date) {
        let window = debounceWindow
        recentEvents = recentEvents.filter { now.timeIntervalSince($0.value) < window }
    }

    static func fingerprint(url: URL?, suggestedFilename: String?) -> String {
        let rawURL = url?.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let safeName = PublicURLPolicy.safeLocalName(suggestedFilename ?? "download").lowercased()
        return "\(rawURL)|\(safeName)"
    }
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
