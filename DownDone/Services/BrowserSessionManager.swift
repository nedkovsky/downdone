import AppKit
import Foundation
import WebKit

struct BrowserDownloadProposal: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let size: Int64?
    let domain: String
    let contentType: String?
    let recommendedEngine: DownloadEngineKind
    let sourcePage: URL?

    var engineDescription: String {
        recommendedEngine == .aria2 ? "aria2" : L10n.t("WebKit (browser session)")
    }

    var formatDescription: String {
        if let contentType, !contentType.isEmpty {
            return contentType
        }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? L10n.t("unknown") : ext.uppercased()
    }
}

/// Изолированная WebKit-сессия. Одна сессия — один WKWebView,
/// nonPersistent data store и один ожидающий подтверждения download.
@MainActor
final class BrowserSessionManager: NSObject, ObservableObject, WebKitDownloadCoordinating {
    @Published private(set) var webView: WKWebView?
    @Published private(set) var sessionID = UUID()
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var addressText = ""
    @Published private(set) var pageTitle = ""
    @Published private(set) var proposal: BrowserDownloadProposal?
    @Published private(set) var isPreparing = false
    @Published private(set) var errorMessage: String?

    private final class Session {
        let id: UUID
        let dataStore: WKWebsiteDataStore
        let webView: WKWebView
        let sourcePage: URL?
        let allowInsecureHTTP: Bool
        var pending: PendingWebKitDownload?

        init(
            id: UUID,
            dataStore: WKWebsiteDataStore,
            webView: WKWebView,
            sourcePage: URL?,
            allowInsecureHTTP: Bool
        ) {
            self.id = id
            self.dataStore = dataStore
            self.webView = webView
            self.sourcePage = sourcePage
            self.allowInsecureHTTP = allowInsecureHTTP
        }
    }

    private final class PendingWebKitDownload {
        let id: String
        let download: WKDownload
        let suggestedName: String
        let directURL: URL?
        let sourcePage: URL?
        let domain: String
        var contentType: String?
        var size: Int64?
        let stagingURL: URL
        let stagingDirectory: URL
        var recommendedEngine: DownloadEngineKind = .webkit
        var resolvedDirectURL: URL?
        var confirmed = false
        var destination: URL?
        var allowOverwrite = false
        var finished = false
        var error: Error?

        init(
            id: String,
            download: WKDownload,
            suggestedName: String,
            directURL: URL?,
            sourcePage: URL?,
            domain: String,
            contentType: String?,
            size: Int64?,
            stagingURL: URL,
            stagingDirectory: URL
        ) {
            self.id = id
            self.download = download
            self.suggestedName = suggestedName
            self.directURL = directURL
            self.sourcePage = sourcePage
            self.domain = domain
            self.contentType = contentType
            self.size = size
            self.stagingURL = stagingURL
            self.stagingDirectory = stagingDirectory
        }
    }

    private var session: Session?
    private var pendingDownload: PendingWebKitDownload?
    private var classificationTask: Task<Void, Never>?
    private var eventDeduplicator = BrowserDownloadEventDeduplicator()

    override init() {
        super.init()
        Self.cleanupStaleStaging()
    }

    private static func cleanupStaleStaging() {
        guard let base = try? SecureFiles.applicationSupportDirectory()
            .appendingPathComponent("BrowserDownloads", isDirectory: true) else {
            return
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // MARK: - Lifecycle

    func open(
        url: URL,
        sourcePage: URL?,
        allowInsecureHTTP: Bool = false
    ) async {
        await closeExistingSession()
        errorMessage = nil
        isPreparing = true
        defer { isPreparing = false }

        do {
            try await validateNavigationURL(url, allowInsecureHTTP: allowInsecureHTTP)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let configuration = await makeConfiguration()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.customUserAgent = "DownDone Browser/1.0"
        if #available(macOS 13.3, *) {
            webView.isInspectable = false
        }

        let id = UUID()
        let session = Session(
            id: id,
            dataStore: configuration.websiteDataStore,
            webView: webView,
            sourcePage: sourcePage,
            allowInsecureHTTP: allowInsecureHTTP
        )
        self.session = session
        self.sessionID = id
        self.webView = webView
        self.addressText = url.absoluteString
        self.canGoBack = false
        self.isLoading = true

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 30
        )
        request.setValue("DownDone Browser/1.0", forHTTPHeaderField: "User-Agent")
        webView.load(request)
    }

    func goBack() {
        guard let webView, webView.canGoBack else { return }
        webView.goBack()
    }

    /// Закрытие видимого окна пользователем. Если WebKit-загрузка уже
    /// подтверждена, сессия остаётся невидимой до её завершения.
    func closeBrowser() {
        if pendingDownload?.confirmed == true {
            return
        }
        classificationTask?.cancel()
        classificationTask = nil
        cancelPendingDownload(cleanup: false)
        Task { await cleanupSession() }
    }

    func browserViewDidDisappear() {
        if pendingDownload?.confirmed == true {
            return
        }
        closeBrowser()
    }

    func cancelPendingDownload() {
        cancelPendingDownload(cleanup: false)
    }

    private func cancelPendingDownload(cleanup: Bool) {
        classificationTask?.cancel()
        classificationTask = nil
        guard let pending = pendingDownload else { return }

        eventDeduplicator.markReleased(url: pending.directURL, suggestedFilename: pending.suggestedName)
        pending.download.cancel { _ in
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
        }
        pendingDownload = nil
        proposal = nil
        session?.pending = nil
        try? FileManager.default.removeItem(at: pending.stagingDirectory)
        if cleanup {
            Task { await cleanupSession() }
        }
    }

    // MARK: - Confirmation

    func consumeProposalForLinkReplacement() -> (candidateURL: URL, suggestedName: String, sourcePage: URL?)? {
        guard let pending = pendingDownload,
              !pending.confirmed,
              let proposal,
              pending.id == proposal.id,
              let directURL = pending.resolvedDirectURL ?? pending.directURL else {
            return nil
        }
        let source = pending.sourcePage ?? URL(string: addressText)
        let name = PublicURLPolicy.safeLocalName(pending.suggestedName)
        cancelPendingForAria2Handoff()
        return (directURL, name, source)
    }

    func confirmPending(destination: URL, allowOverwrite: Bool) -> DownloadRequest? {
        guard let pending = pendingDownload,
              !pending.confirmed,
              let proposal,
              pending.id == proposal.id else {
            return nil
        }

        let source = Self.sanitizeHistorySourcePage(
            pending.sourcePage,
            directURL: pending.directURL,
            fallbackAddress: addressText
        ) ?? (pending.directURL.flatMap { Self.isStaticPublicDirectURL($0) ? $0.absoluteString : nil } ?? addressText)
        let safeName = PublicURLPolicy.safeLocalName(pending.suggestedName)

        if pending.recommendedEngine == .aria2 {
            guard let directURL = pending.resolvedDirectURL ?? pending.directURL else {
                return nil
            }
            var metadata = pendingMetadata(pending)
            metadata["acceptRanges"] = "true"
            let isStaticDirect = Self.isStaticPublicDirectURL(directURL)
            if isStaticDirect {
                metadata["browserStaticDirectURL"] = "true"
            }
            let request = DownloadRequest(
                accountID: "browser",
                remoteName: "",
                publicKey: nil,
                providerID: .http,
                engineID: .aria2,
                resourceType: .file,
                sourcePath: isStaticDirect ? directURL.absoluteString : source,
                name: safeName,
                isDirectory: false,
                expectedSize: pending.size,
                destinationURL: destination,
                allowOverwrite: allowOverwrite,
                metadata: metadata,
                transientSourceURL: directURL
            )
            cancelPendingForAria2Handoff()
            return request
        }

        let metadata: [String: String] = pendingMetadata(pending).merging(
            ["webkitDownloadID": pending.id],
            uniquingKeysWith: { _, new in new }
        )
        let request = DownloadRequest(
            accountID: "browser",
            remoteName: "",
            publicKey: nil,
            providerID: .browser,
            engineID: .webkit,
            resourceType: .file,
            sourcePath: source,
            name: safeName,
            isDirectory: false,
            expectedSize: pending.size,
            destinationURL: destination,
            allowOverwrite: allowOverwrite,
            metadata: metadata
        )
        pending.confirmed = true
        pending.destination = destination
        pending.allowOverwrite = allowOverwrite
        self.proposal = nil
        return request
    }

    private func pendingMetadata(_ pending: PendingWebKitDownload) -> [String: String] {
        var metadata: [String: String] = [
            "browserDownload": "true",
            "domain": pending.domain
        ]
        if let safeSource = Self.sanitizeHistorySourcePage(
            pending.sourcePage,
            directURL: pending.directURL,
            fallbackAddress: addressText
        ) {
            metadata["sourcePage"] = safeSource
        }
        if let contentType = pending.contentType {
            metadata["contentType"] = contentType
        }
        return metadata
    }

    static func sanitizeHistorySourcePage(
        _ sourcePage: URL?,
        directURL: URL?,
        fallbackAddress: String
    ) -> String? {
        let candidates: [URL?] = [sourcePage, URL(string: fallbackAddress)]
        for candidate in candidates {
            guard let page = candidate else { continue }
            if let directURL, page == directURL && !Self.isStaticPublicDirectURL(directURL) {
                continue
            }
            if let safe = DownloadHistorySource.websiteURL(page.absoluteString, engine: .cloudPublic)
                ?? DownloadHistorySource.websiteURL(page.absoluteString, engine: nil) {
                return safe.absoluteString
            }
        }
        return nil
    }

    private func cancelPendingForAria2Handoff() {
        guard let pending = pendingDownload else { return }
        pending.download.cancel { _ in
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
        }
        pendingDownload = nil
        proposal = nil
        session?.pending = nil
        try? FileManager.default.removeItem(at: pending.stagingDirectory)
        Task { await cleanupSession() }
    }

    // MARK: - WebKit download coordination

    func runWebKitDownload(
        id: String,
        destination: URL,
        allowOverwrite: Bool,
        expectedSize: Int64?,
        progress: @escaping @MainActor @Sendable (DownloadEngineProgress) -> Void
    ) async throws {
        guard let pending = pendingDownload, pending.id == id, pending.confirmed else {
            throw WebKitDownloadError.sessionUnavailable
        }

        do {
            try prepareWebKitDestination(destination, allowOverwrite: allowOverwrite)
        } catch {
            pending.error = error
            pending.download.cancel { _ in }
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
            await cleanupSession()
            throw error
        }

        pending.destination = destination
        pending.allowOverwrite = allowOverwrite

        var lastDate = Date()
        var lastBytes: Int64 = 0
        var smoothedSpeed: Double?

        do {
            while true {
                try Task.checkCancellation()
                if let error = pending.error {
                    removePartial(at: destination)
                    await cleanupSession()
                    throw error
                }
                if pending.finished {
                    break
                }

                let progressObject = pending.download.progress
                let bytes = max(0, progressObject.completedUnitCount)
                let total = progressObject.totalUnitCount > 0
                    ? progressObject.totalUnitCount
                    : (pending.size ?? expectedSize)
                let now = Date()
                if now.timeIntervalSince(lastDate) >= 0.5, bytes >= lastBytes {
                    let interval = now.timeIntervalSince(lastDate)
                    if interval > 0 {
                        let instant = Double(bytes - lastBytes) / interval
                        smoothedSpeed = smoothedSpeed.map { $0 * 0.7 + instant * 0.3 } ?? instant
                    }
                    lastDate = now
                    lastBytes = bytes
                }
                let eta: TimeInterval?
                if let total, let smoothedSpeed, smoothedSpeed > 0, total > bytes {
                    eta = Double(total - bytes) / smoothedSpeed
                } else {
                    eta = nil
                }
                progress(DownloadEngineProgress(
                    bytes: bytes,
                    totalBytes: total,
                    speed: smoothedSpeed,
                    eta: eta
                ))
                try await Task.sleep(nanoseconds: 500_000_000)
            }

            let actual = fileSize(at: pending.stagingURL)
            let progressTotal = pending.download.progress.totalUnitCount > 0
                ? pending.download.progress.totalUnitCount
                : nil
            let expected = pending.size ?? expectedSize ?? progressTotal
            do {
                try Self.validateCompletedWebKitDownload(
                    actualSize: actual,
                    pendingSize: pending.size,
                    expectedSize: expectedSize,
                    progressTotalUnitCount: pending.download.progress.totalUnitCount
                )
            } catch {
                try? FileManager.default.removeItem(at: pending.stagingDirectory)
                await cleanupSession()
                throw error
            }
            do {
                try FileManager.default.moveItem(at: pending.stagingURL, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: pending.stagingDirectory)
                await cleanupSession()
                throw WebKitDownloadError.failed(L10n.t("failed to move the file to the destination folder."))
            }
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
            progress(DownloadEngineProgress(
                bytes: fileSize(at: destination),
                totalBytes: expected ?? actual,
                speed: 0,
                eta: 0
            ))
            await cleanupSession()
        } catch is CancellationError {
            pending.error = CancellationError()
            pending.download.cancel { _ in }
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
            removePartial(at: destination)
            await cleanupSession()
            throw CancellationError()
        } catch {
            pending.error = error
            pending.download.cancel { _ in }
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
            removePartial(at: destination)
            await cleanupSession()
            throw error
        }
    }


    private func prepareWebKitDestination(_ destination: URL, allowOverwrite: Bool) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: destination.deletingLastPathComponent().path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw WebKitDownloadError.destinationUnavailable
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            guard allowOverwrite else {
                throw WebKitDownloadError.destinationExists
            }
            try? FileManager.default.removeItem(at: destination)
        }
    }

    func cancelQueuedWebKitDownload(id: String) {
        guard let pending = pendingDownload, pending.id == id else { return }
        pending.download.cancel { _ in }
        try? FileManager.default.removeItem(at: pending.stagingDirectory)
        pendingDownload = nil
        proposal = nil
        session?.pending = nil
        Task { await cleanupSession() }
    }

    // MARK: - Configuration / session cleanup

    private func makeConfiguration() async -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.suppressesIncrementalRendering = false

        if let encoded = BrowserContentBlocklist.encodedRules,
           let list = try? await WKContentRuleListStore.default().compileContentRuleList(
               forIdentifier: BrowserContentBlocklist.identifier,
               encodedContentRuleList: encoded
           ) {
            configuration.userContentController.add(list)
        }
        return configuration
    }

    private func closeExistingSession() async {
        classificationTask?.cancel()
        classificationTask = nil
        pendingDownload = nil
        proposal = nil
        eventDeduplicator.reset()
        if session != nil {
            await cleanupSession()
        }
    }

    private func cleanupSession() async {
        guard let session else {
            webView = nil
            addressText = ""
            canGoBack = false
            isLoading = false
            proposal = nil
            isPreparing = false
            return
        }
        if let pending = session.pending {
            if !pending.finished {
                pending.download.cancel { _ in }
            }
            try? FileManager.default.removeItem(at: pending.stagingDirectory)
        }
        session.pending = nil
        pendingDownload = nil
        proposal = nil
        eventDeduplicator.reset()

        let webView = session.webView
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        webView.configuration.userContentController.removeAllContentRuleLists()

        let dataStore = session.dataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types)
        await dataStore.removeData(ofTypes: types, for: records)
        let cookies = await dataStore.httpCookieStore.allCookies()
        for cookie in cookies {
            await dataStore.httpCookieStore.delete(cookie)
        }

        self.session = nil
        self.webView = nil
        self.sessionID = UUID()
        self.addressText = ""
        self.canGoBack = false
        self.isLoading = false
        self.pageTitle = ""
        self.isPreparing = false
    }

    // MARK: - Helpers

    private func validateNavigationURL(
        _ url: URL,
        allowInsecureHTTP: Bool
    ) async throws {
        guard let scheme = url.scheme?.lowercased() else {
            throw BrowserNavigationError.unsupportedScheme
        }
        if scheme == "about", url.absoluteString == "about:blank" {
            return
        }
        guard scheme == "https" || scheme == "http" else {
            throw BrowserNavigationError.unsupportedScheme
        }
        if scheme == "http" && !allowInsecureHTTP {
            throw BrowserNavigationError.insecureHTTP
        }
        do {
            try await HTTPURLPolicy.validateForRequest(
                url,
                allowLoopbackForTesting: HTTPURLPolicy.debugAllowsLoopbackForTesting
            )
        } catch {
            throw BrowserNavigationError.blocked(error.localizedDescription)
        }
    }

    private func makeStagingLocation(name: String) throws -> (fileURL: URL, directoryURL: URL) {
        let base = try SecureFiles.applicationSupportDirectory()
            .appendingPathComponent("BrowserDownloads", isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(base)
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(directory)
        return (directory.appendingPathComponent(name, isDirectory: false), directory)
    }

    private func fileSize(at url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func removePartial(at url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func isStaticPublicDirectURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              url.fragment == nil,
              components.queryItems == nil,
              url.query == nil else {
            return false
        }
        return true
    }

    static func validateCompletedWebKitDownload(
        actualSize: Int64,
        pendingSize: Int64?,
        expectedSize: Int64?,
        progressTotalUnitCount: Int64
    ) throws {
        let progressTotal = progressTotalUnitCount > 0 ? progressTotalUnitCount : nil
        let expected = pendingSize ?? expectedSize ?? progressTotal
        if let expected, expected > 0 {
            if actualSize != expected {
                throw WebKitDownloadError.sizeMismatch(expected: expected, actual: actualSize)
            }
        } else if actualSize <= 0 {
            throw WebKitDownloadError.failed(L10n.t("the file is empty."))
        }
    }
}

enum BrowserNavigationError: LocalizedError, Equatable {
    case insecureHTTP
    case unsupportedScheme
    case blocked(String)
    case popupBlocked
    case automaticDownloadBlocked

    var errorDescription: String? {
        switch self {
        case .insecureHTTP:
            L10n.t("HTTP connection is not allowed without explicit confirmation.")
        case .unsupportedScheme:
            L10n.t("This URL scheme is not allowed in the built-in browser.")
        case .blocked(let details):
            L10n.f("Navigation blocked by security policy. %@", details)
        case .popupBlocked:
            L10n.t("Pop-ups are blocked in the built-in browser.")
        case .automaticDownloadBlocked:
            L10n.t("Automatic downloads without user action are blocked.")
        }
    }
}

// MARK: - WKNavigationDelegate

extension BrowserSessionManager: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        addressText = webView.url?.absoluteString ?? addressText
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        addressText = webView.url?.absoluteString ?? addressText
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        canGoBack = webView.canGoBack
        addressText = webView.url?.absoluteString ?? addressText
        pageTitle = webView.title ?? ""
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        isLoading = false
        guard !isNavigationConvertedToDownload(error) else { return }
        errorMessage = error.localizedDescription
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        isLoading = false
        guard !isNavigationConvertedToDownload(error) else { return }
        errorMessage = error.localizedDescription
    }

    private func isNavigationConvertedToDownload(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if (nsError.domain == "WebKitPolicyError" || nsError.domain == "WebKitErrorDomain")
            && (nsError.code == 102 || nsError.code == 101) {
            return true
        }
        return nsError.localizedDescription.localizedCaseInsensitiveContains("frame load interrupted")
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let session else {
            decisionHandler(.cancel)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let isPopupTarget = navigationAction.targetFrame == nil && webView.url != nil
        if isPopupTarget && navigationAction.navigationType != .linkActivated {
            errorMessage = BrowserNavigationError.popupBlocked.localizedDescription
            decisionHandler(.cancel)
            return
        }

        Task {
            do {
                try await validateNavigationURL(
                    url,
                    allowInsecureHTTP: session.allowInsecureHTTP
                )
            } catch {
                self.errorMessage = error.localizedDescription
                decisionHandler(.cancel)
                return
            }
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
            } else if isPopupTarget {
                // Keep user-initiated new windows inside the isolated session.
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        if let response = navigationResponse.response as? HTTPURLResponse,
           let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        download.delegate = self
        addressText = session?.sourcePage?.absoluteString ?? addressText
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        download.delegate = self
        addressText = session?.sourcePage?.absoluteString ?? addressText
    }
}

// MARK: - WKUIDelegate

extension BrowserSessionManager: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let session,
              let url = navigationAction.request.url else {
            errorMessage = BrowserNavigationError.popupBlocked.localizedDescription
            return nil
        }
        Task { @MainActor in
            do {
                try await validateNavigationURL(url, allowInsecureHTTP: session.allowInsecureHTTP)
                webView.load(navigationAction.request)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
        return nil
    }

    @available(macOS 12.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    @available(macOS 27.0, *)
    func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - WKDownloadDelegate

extension BrowserSessionManager: WKDownloadDelegate {
    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        let httpResponse = response as? HTTPURLResponse
        let disposition = ContentDisposition.parse(httpResponse?.value(forHTTPHeaderField: "Content-Disposition"))
        let isAttachment = disposition?.isAttachment == true
        let safeName = PublicURLPolicy.safeLocalName(suggestedFilename.isEmpty ? "download" : suggestedFilename)

        if CloudLinkErrorClassifier.isHTMLContentType(response.mimeType),
           !isAttachment,
           !CloudLinkErrorClassifier.isHTMLExpectedFile(fileName: safeName) {
            errorMessage = L10n.t("The site returned a web page instead of a file. Sign in or click the direct download button.")
            completionHandler(nil)
            download.cancel { _ in }
            return
        }

        let directURL = download.originalRequest?.url ?? response.url
        switch eventDeduplicator.shouldAccept(url: directURL, suggestedFilename: safeName) {
        case .accept:
            break
        case .duplicateIgnored:
            completionHandler(nil)
            download.cancel { _ in }
            return
        case .busyWithOtherDownload:
            errorMessage = L10n.t("Only one browser download is supported at a time.")
            completionHandler(nil)
            download.cancel { _ in }
            return
        }

        guard pendingDownload == nil else {
            errorMessage = L10n.t("Only one browser download is supported at a time.")
            completionHandler(nil)
            download.cancel { _ in }
            return
        }

        let domain = directURL?.host ?? response.url?.host ?? ""
        let expectedSize = response.expectedContentLength > 0 ? response.expectedContentLength : nil

        let staging: (fileURL: URL, directoryURL: URL)
        do {
            staging = try makeStagingLocation(name: safeName)
        } catch {
            errorMessage = L10n.t("Failed to create a secure temporary download directory.")
            completionHandler(nil)
            download.cancel { _ in }
            return
        }

        let pending = PendingWebKitDownload(
            id: UUID().uuidString,
            download: download,
            suggestedName: safeName,
            directURL: directURL,
            sourcePage: webView?.backForwardList.currentItem?.url ?? session?.sourcePage,
            domain: domain,
            contentType: response.mimeType,
            size: expectedSize,
            stagingURL: staging.fileURL,
            stagingDirectory: staging.directoryURL
        )
        pendingDownload = pending
        session?.pending = pending
        isPreparing = true
        // WebKit требует немедленного ответа. Пишем во временный приватный
        // каталог; после подтверждения файл будет перемещён в выбранную папку.
        completionHandler(staging.fileURL)

        classificationTask?.cancel()
        classificationTask = Task { [weak self] in
            guard let self else { return }
            await self.classifyPendingDownload(pending)
        }
    }

    private func classifyPendingDownload(_ pending: PendingWebKitDownload) async {
        guard pendingDownload?.id == pending.id else { return }

        guard let directURL = pending.directURL else {
            await finishClassification(pending, error: BrowserNavigationError.unsupportedScheme)
            return
        }

        do {
            try await HTTPURLPolicy.validateForRequest(
                directURL,
                allowLoopbackForTesting: HTTPURLPolicy.debugAllowsLoopbackForTesting
            )
        } catch {
            await finishClassification(pending, error: BrowserNavigationError.blocked(error.localizedDescription))
            return
        }

        let request = pending.download.originalRequest
        let method = request?.httpMethod?.uppercased() ?? "GET"
        let hasAuthHeader = request?.value(forHTTPHeaderField: "Authorization") != nil
        let hasCookieHeader = request?.value(forHTTPHeaderField: "Cookie") != nil
        let isPlainGET = method == "GET" && !hasAuthHeader && !hasCookieHeader

        if isPlainGET,
           let info = try? await HTTPResolver(
               allowLoopbackForTesting: HTTPURLPolicy.debugAllowsLoopbackForTesting
           ).analyze(directURL),
           info.kind == .file {
            pending.recommendedEngine = .aria2
            pending.resolvedDirectURL = info.finalURL
            pending.size = info.size ?? pending.size
            pending.contentType = info.contentType ?? pending.contentType
        } else {
            pending.recommendedEngine = .webkit
            pending.resolvedDirectURL = nil
        }

        guard pendingDownload?.id == pending.id else { return }
        isPreparing = false
        proposal = BrowserDownloadProposal(
            id: pending.id,
            name: pending.suggestedName,
            size: pending.size,
            domain: pending.domain,
            contentType: pending.contentType,
            recommendedEngine: pending.recommendedEngine,
            sourcePage: pending.sourcePage
        )
    }

    private func finishClassification(_ pending: PendingWebKitDownload, error: Error) async {
        guard pendingDownload?.id == pending.id else { return }
        isPreparing = false
        errorMessage = error.localizedDescription
        cancelPendingDownload(cleanup: false)
    }

    func download(
        _ download: WKDownload,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        decisionHandler: @escaping @MainActor @Sendable (WKDownload.RedirectPolicy) -> Void
    ) {
        guard let url = request.url else {
            decisionHandler(.cancel)
            return
        }
        Task {
            do {
                try await HTTPURLPolicy.validateForRequest(
                    url,
                    allowLoopbackForTesting: HTTPURLPolicy.debugAllowsLoopbackForTesting
                )
                decisionHandler(.allow)
            } catch {
                self.errorMessage = BrowserNavigationError.blocked(error.localizedDescription).localizedDescription
                decisionHandler(.cancel)
            }
        }
    }

    func download(
        _ download: WKDownload,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let pending = pendingDownload, pending.download === download else { return }
        pending.finished = true
    }

    func download(
        _ download: WKDownload,
        didFailWithError error: Error,
        resumeData: Data?
    ) {
        guard let pending = pendingDownload, pending.download === download else { return }
        if (error as NSError).code == NSURLErrorCancelled {
            pending.error = WebKitDownloadError.cancelled
        } else {
            pending.error = WebKitDownloadError.failed(error.localizedDescription)
        }
        if !pending.confirmed {
            Task { await cleanupSession() }
        }
    }
}

// MARK: - Minimal content blocker

private enum BrowserContentBlocklist {
    static let identifier = "yd-basic-blocker-v1"

    static var encodedRules: String? {
        let domains = [
            "doubleclick.net",
            "googlesyndication.com",
            "google-analytics.com",
            "googletagmanager.com",
            "facebook.net",
            "scorecardresearch.com",
            "adservice.google.com",
            "amazon-adsystem.com",
            "taboola.com",
            "outbrain.com",
            "criteo.com",
            "hotjar.com"
        ]
        let rules: [[String: Any]] = domains.map { domain in
            let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
            return [
                "trigger": [
                    "url-filter": "^https?://([^/]+\\.)?\(escaped)/",
                    "resource-type": ["image", "script", "style", "raw", "document"]
                ],
                "action": ["type": "block"]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

extension BrowserSessionManager: BrowserSessionPresenting {}
