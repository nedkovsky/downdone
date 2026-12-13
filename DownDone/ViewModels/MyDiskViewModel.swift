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

    func scanDownloadPlan(_ roots: [StorageItem]) async throws -> CloudDownloadPlan {
        guard let connection, roots.allSatisfy({ $0.connectionID == connection.id }),
              let adapter = registry.browserAdapter(for: connection.providerID) else {
            throw CloudPlanError.unavailable
        }
        return try await CloudDownloadPlan.scan(roots) { path in
            try await adapter.list(connection: connection, path: path)
        }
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

struct CloudDownloadPlan {
    struct Entry: Identifiable {
        let item: StorageItem
        let components: [String]
        let isLeaf: Bool

        var id: String { components.joined(separator: "/") }
    }

    let entries: [Entry]

    @MainActor
    static func scan(
        _ roots: [StorageItem],
        list: (String) async throws -> [StorageItem]
    ) async throws -> Self {
        var pending = roots.reversed().map { ($0, [String]()) }
        var entries: [Entry] = []
        var seen = Set<String>()
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while let (item, parent) = pending.popLast() {
            try Task.checkCancellation()
            let path = parent + [item.name]
            let foldedPath = path.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
            guard entries.count + pending.count < 5_000,
                  path.count <= 32, ContinuousClock.now < deadline,
                  Self.isValidName(item.name), seen.insert(foldedPath).inserted else {
                throw CloudPlanError.unavailable
            }
            let children = item.isDirectory ? try await list(item.path) : []
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline,
                  children.count + entries.count + pending.count < 5_000,
                  children.allSatisfy({
                      $0.path == RcloneService.joinedRemotePath(parent: item.path, child: $0.name)
                  }) else { throw CloudPlanError.unavailable }
            entries.append(Entry(item: item, components: path, isLeaf: children.isEmpty))
            pending.append(contentsOf: children.reversed().map { ($0, path) })
        }
        try Task.checkCancellation()
        return Self(entries: entries)
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
    }

    func selected(excluding excluded: Set<String>) -> [Entry] {
        entries.filter { $0.isLeaf && !Self.isExcluded($0, by: excluded) }
    }

    static func isExcluded(_ entry: Entry, by excluded: Set<String>, parentOnly: Bool = false) -> Bool {
        let components = parentOnly ? entry.components.dropLast() : entry.components[...]
        return components.indices.contains { index in
            excluded.contains(entry.components.prefix(index + 1).joined(separator: "/"))
        }
    }

    static func hasCapacity(required: Int64?, available: Int64?) -> Bool {
        guard let required, let available else { return false }
        return required <= available
    }

    static func requiredBytes(for entries: [Entry]) -> Int64? {
        var total: Int64 = 0
        for entry in entries where !entry.item.isDirectory {
            guard let size = entry.item.size, size >= 0 else { return nil }
            let result = total.addingReportingOverflow(size)
            guard !result.overflow else { return nil }
            total = result.partialValue
        }
        return total
    }
}

enum CloudPlanError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        L10n.t("Could not prepare a complete download plan.")
    }
}
