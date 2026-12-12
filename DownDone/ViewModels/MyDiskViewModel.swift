import Combine
import Foundation

/// Универсальный файловый браузер подключённого хранилища.
/// Работает через StorageBrowserAdapter, а не через rclone-модели напрямую.
@MainActor
final class StorageBrowserViewModel: ObservableObject {
    struct Breadcrumb: Identifiable, Hashable {
        let title: String
        let path: String
        var id: String { path }
    }

    @Published private(set) var connection: StorageConnection?
    @Published private(set) var currentPath: String = ""
    @Published private(set) var items: [StorageItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var loadedOnce = false

    private let registry: ProviderRegistry
    private var activeRequestID = UUID()
    private var lastErrorWasCredentialUnavailable = false

    init(registry: ProviderRegistry) {
        self.registry = registry
    }

    var remoteName: String? { connection?.remoteName }
    var accountDisplayName: String? { connection?.displayName }
    var providerID: ProviderID? { connection?.providerID }
    var providerDisplayName: String {
        guard let providerID else { return L10n.t("Storage") }
        return registry.provider(for: providerID)?.displayName ?? providerID.rawValue
    }
    var canGoBack: Bool { !currentPath.isEmpty }

    var breadcrumbs: [Breadcrumb] {
        var result = [
            Breadcrumb(title: connection?.displayName ?? L10n.t("Storage"), path: "")
        ]
        var accumulated: [String] = []

        for component in currentPath.split(separator: "/", omittingEmptySubsequences: true) {
            accumulated.append(String(component))
            result.append(
                Breadcrumb(
                    title: String(component),
                    path: accumulated.joined(separator: "/")
                )
            )
        }
        return result
    }

    var parentPath: String {
        var components = currentPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return "" }
        components.removeLast()
        return components.joined(separator: "/")
    }

    func selectConnection(_ connection: StorageConnection?) {
        let changed = self.connection?.id != connection?.id
        if !changed {
            // Повторный выбор того же подключения не должен отменять
            // уже идущую первоначальную загрузку.
            self.connection = connection
            return
        }
        self.connection = connection
        activeRequestID = UUID()
        isLoading = false
        currentPath = ""
        items = []
        errorMessage = nil
        loadedOnce = false
        lastErrorWasCredentialUnavailable = false
    }

    /// Обновляет подпись/статус подключения, не сбрасывая открытую папку.
    func updateConnection(_ connection: StorageConnection) {
        guard self.connection?.id == connection.id else { return }
        self.connection = connection
    }

    func loadIfNeeded() async {
        guard !loadedOnce, !isLoading, connection != nil else { return }
        await load(path: currentPath)
    }

    /// Первоначальная загрузка при появлении экрана. Если первый запрос
    /// отменён/упал из-за гонки с подключением аккаунта, выполняется одна
    /// автоматическая повторная попытка — без ручного «Обновить».
    func loadInitial() async {
        guard connection != nil else { return }
        if loadedOnce { return }
        if isLoading { return }

        await load(path: currentPath)
        guard !loadedOnce,
              errorMessage != nil,
              !lastErrorWasCredentialUnavailable,
              !Task.isCancelled else {
            return
        }
        try? await Task.sleep(for: .milliseconds(450))
        guard !Task.isCancelled else { return }
        await load(path: currentPath)
    }

    /// Принудительная перезагрузка после добавления/переподключения
    /// аккаунта: старые items и признак loadedOnce больше не актуальны.
    func reloadAfterAccountChange() async {
        activeRequestID = UUID()
        loadedOnce = false
        errorMessage = nil
        items = []
        isLoading = false
        lastErrorWasCredentialUnavailable = false
        await loadInitial()
    }

    /// Сбрасывает состояние загруженности, не выполняя запрос (аккаунт не
    /// выбран). Следующее открытие загрузит свежие данные.
    func invalidateLoadedState() {
        activeRequestID = UUID()
        loadedOnce = false
        errorMessage = nil
        items = []
        isLoading = false
        lastErrorWasCredentialUnavailable = false
    }

    func prepareNavigation(to path: String) {
        invalidateLoadedState()
        currentPath = path
    }

    func load() async {
        await load(path: currentPath)
    }

    func refresh() async {
        await load(path: currentPath)
    }

    func retry() async {
        await load(path: currentPath)
    }

    func goBack() async {
        guard canGoBack else { return }
        await load(path: parentPath)
    }

    func goToRoot() async {
        guard !currentPath.isEmpty else { return }
        await load(path: "")
    }

    func navigate(to breadcrumb: Breadcrumb) async {
        guard breadcrumb.path != currentPath else { return }
        await load(path: breadcrumb.path)
    }

    func open(_ item: StorageItem) async {
        guard item.isDirectory else { return }
        await load(path: item.path)
    }

    func load(path: String) async {
        guard let connection else {
            items = []
            loadedOnce = false
            errorMessage = L10n.t("No storage selected.")
            return
        }

        guard let adapter = registry.browserAdapter(for: connection.providerID) else {
            items = []
            loadedOnce = false
            errorMessage = L10n.f("Provider “%@” does not support file browsing yet.", connection.providerID.rawValue)
            return
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath != currentPath {
            currentPath = normalizedPath
            items = []
        }

        let requestID = UUID()
        activeRequestID = requestID
        isLoading = true
        errorMessage = nil
        lastErrorWasCredentialUnavailable = false

        do {
            let loadedItems = try await adapter.list(connection: connection, path: normalizedPath)
            guard activeRequestID == requestID else { return }

            items = loadedItems.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            loadedOnce = true
            isLoading = false
            lastErrorWasCredentialUnavailable = false
        } catch is CancellationError {
            guard activeRequestID == requestID else { return }
            isLoading = false
        } catch {
            guard activeRequestID == requestID else { return }
            lastErrorWasCredentialUnavailable = (error is CloudCredentialUnavailableError)
            items = []
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }
}
