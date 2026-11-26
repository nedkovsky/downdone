import Combine
import Foundation

@MainActor
final class PublicLinkViewModel: ObservableObject {
    struct Breadcrumb: Identifiable, Hashable {
        let title: String
        let path: String
        var id: String { path }
    }

    @Published var linkText: String = ""
    @Published private(set) var resolvedLink: ResolvedLink?
    @Published private(set) var provider: StorageProvider?
    @Published private(set) var httpFileLink: ResolvedLink?
    @Published private(set) var webPageLink: ResolvedLink?
    @Published private(set) var normalizedPublicKey: String?
    @Published private(set) var rootResource: PublicResource?
    @Published private(set) var currentPath: String = "/"
    @Published private(set) var entries: [PublicLinkEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var loadedOnce = false

    private let registry: ProviderRegistry
    private let api: any YandexPublicAPIProtocol
    private var activeRequestID = UUID()

    init(
        registry: ProviderRegistry,
        api: any YandexPublicAPIProtocol = YandexPublicAPI.shared
    ) {
        self.registry = registry
        self.api = api
    }

    var isFolder: Bool { rootResource?.isDirectory == true }
    var canGoBack: Bool { isFolder && currentPath != "/" }
    var isHTTPFile: Bool { httpFileLink != nil }
    var isWebPage: Bool { webPageLink != nil }

    /// Публичные провайдеры этапа 7B (файлы без подключения аккаунта).
    static let cloudPublicProviders: [ProviderID] = [.googleDrive, .dropbox, .oneDrive]

    var isCloudPublicFile: Bool {
        guard let httpFileLink else { return false }
        return Self.cloudPublicProviders.contains(httpFileLink.providerID)
    }

    var providerDisplayName: String {
        provider?.displayName ?? L10n.t("Unknown provider")
    }

    var rootName: String {
        if isWebPage { return L10n.t("Web page") }
        return rootResource?.name ?? resolvedLink?.name ?? L10n.t("Public files")
    }

    /// Исходная ссылка для истории и повторного анализа.
    /// Временный конечный URL после редиректов здесь не сохраняется.
    var transferSource: String? {
        if let httpFileLink {
            return httpFileLink.normalizedURL.absoluteString
        }
        return normalizedPublicKey
    }

    var httpMetadata: [String: String] {
        httpFileLink?.metadata ?? [:]
    }

    var rootFolderEntry: PublicLinkEntry? {
        guard let rootResource, rootResource.isDirectory else { return nil }
        return PublicLinkEntry(
            name: rootResource.name,
            apiPath: "/",
            isDirectory: true,
            size: nil,
            mimeType: nil,
            modified: rootResource.modified
        )
    }

    var breadcrumbs: [Breadcrumb] {
        var result = [Breadcrumb(title: rootName, path: "/")]
        var accumulated = ""

        for component in currentPath.split(separator: "/", omittingEmptySubsequences: true) {
            accumulated += "/" + component
            result.append(Breadcrumb(title: String(component), path: accumulated))
        }
        return result
    }

    var parentPath: String {
        var components = currentPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return "/" }
        components.removeLast()
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    func openLink() async {
        resetResolvedState()
        errorMessage = nil

        let trimmed = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = L10n.t("Paste a public link.")
            return
        }

        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate) else {
            errorMessage = L10n.t("The link is empty or has an invalid format.")
            return
        }

        let requestID = UUID()
        activeRequestID = requestID
        isLoading = true
        defer {
            if activeRequestID == requestID { isLoading = false }
        }

        do {
            guard let resolved = try await registry.resolve(url) else {
                guard activeRequestID == requestID else { return }
                errorMessage = Self.unsupportedMessage
                return
            }
            guard activeRequestID == requestID else { return }

            resolvedLink = resolved
            provider = registry.provider(for: resolved.providerID)

            // Этап 7B: публичные файлы облачных провайдеров показываются
            // карточкой файла (как HTTP): скачивание — через движок
            // cloudPublic с повторным разрешением исходной ссылки.
            if Self.cloudPublicProviders.contains(resolved.providerID) {
                switch resolved.resourceType {
                case .file:
                    httpFileLink = resolved
                    entries = [
                        PublicLinkEntry(
                            name: resolved.name,
                            apiPath: resolved.normalizedURL.absoluteString,
                            isDirectory: false,
                            size: resolved.size,
                            mimeType: resolved.metadata["contentType"],
                            modified: nil
                        )
                    ]
                    loadedOnce = true
                case .webPage:
                    webPageLink = resolved
                    entries = []
                    loadedOnce = true
                default:
                    errorMessage = L10n.f("This %@ resource type is not supported yet.", resolved.providerID.rawValue)
                }
                return
            }

            if resolved.providerID == .http {
                switch resolved.resourceType {
                case .webPage:
                    webPageLink = resolved
                    entries = []
                    loadedOnce = true
                case .file:
                    httpFileLink = resolved
                    entries = [
                        PublicLinkEntry(
                            name: resolved.name,
                            apiPath: resolved.normalizedURL.absoluteString,
                            isDirectory: false,
                            size: resolved.size,
                            mimeType: resolved.metadata["contentType"],
                            modified: nil
                        )
                    ]
                    loadedOnce = true
                default:
                    errorMessage = L10n.t("This HTTP resource is not supported yet.")
                }
                return
            }

            guard resolved.providerID == .yandexDisk,
                  let publicKey = resolved.payload["publicKey"] else {
                errorMessage = L10n.f("Provider “%@” does not support browsing and downloading yet.", resolved.providerID.rawValue)
                return
            }
            normalizedPublicKey = publicKey
            let resource = try await api.resource(publicKey: publicKey, path: "/")
            guard activeRequestID == requestID else { return }
            rootResource = resource

            if resource.isDirectory {
                let items = try await api.listAll(publicKey: publicKey, path: "/")
                guard activeRequestID == requestID else { return }
                entries = sorted(items.map(\.entry))
            } else {
                entries = [resource.entry]
            }
            loadedOnce = true
        } catch is CancellationError {
            // Ничего не показываем: запрос заменён более новым.
        } catch let error as PublicAPIError where error == .unsupportedLink {
            guard activeRequestID == requestID else { return }
            entries = []
            errorMessage = Self.unsupportedMessage
        } catch {
            guard activeRequestID == requestID else { return }
            entries = []
            errorMessage = error.localizedDescription
        }
    }

    func open(_ entry: PublicLinkEntry) async {
        guard entry.isDirectory else { return }
        await load(path: entry.apiPath)
    }

    func goBack() async {
        guard canGoBack else { return }
        await load(path: parentPath)
    }

    func goToRoot() async {
        guard isFolder, currentPath != "/" else { return }
        await load(path: "/")
    }

    func navigate(to breadcrumb: Breadcrumb) async {
        guard breadcrumb.path != currentPath else { return }
        await load(path: breadcrumb.path)
    }

    func refresh() async {
        if isFolder {
            await load(path: currentPath)
        } else if isHTTPFile || isWebPage {
            await reopenCurrentLink()
        } else {
            await openLink()
        }
    }

    private func reopenCurrentLink() async {
        guard let source = resolvedLink?.normalizedURL else {
            await openLink()
            return
        }
        linkText = source.absoluteString
        await openLink()
    }

    func reset() {
        activeRequestID = UUID()
        resetResolvedState()
        errorMessage = nil
    }

    func load(path: String) async {
        guard let normalizedPublicKey, isFolder else { return }

        let normalizedPath = path.isEmpty ? "/" : path
        let requestID = UUID()
        activeRequestID = requestID
        isLoading = true
        errorMessage = nil

        do {
            let items = try await api.listAll(publicKey: normalizedPublicKey, path: normalizedPath)
            guard activeRequestID == requestID else { return }

            currentPath = normalizedPath
            entries = sorted(items.map(\.entry))
            loadedOnce = true
            isLoading = false
        } catch is CancellationError {
            guard activeRequestID == requestID else { return }
            isLoading = false
        } catch {
            guard activeRequestID == requestID else { return }
            entries = []
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func resetResolvedState() {
        resolvedLink = nil
        provider = nil
        httpFileLink = nil
        webPageLink = nil
        normalizedPublicKey = nil
        rootResource = nil
        currentPath = "/"
        entries = []
        loadedOnce = false
        isLoading = false
    }

    private func sorted(_ entries: [PublicLinkEntry]) -> [PublicLinkEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static var unsupportedMessage: String {
        L10n.t("Unsupported link. Supported links include Yandex Disk, Google Drive, Dropbox, OneDrive public links, and direct HTTP/HTTPS file links.")
    }
}
