import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    @Published var selection: SidebarDestination? {
        didSet {
            guard case .storage(let id) = selection else { return }
            guard id != selectedConnectionID else { return }
            selectedConnectionID = id
            persistSelectedConnection()
        }
    }

    /// Текущий экран в Bento-интерфейсе (главный экран `.home` + внутренние экраны).
    @Published var activeRoute: AppRoute = .home {
        didSet {
            #if DEBUG
            if activeRoute != .share { pendingSpaceInvite = nil }
            #endif
        }
    }
    @Published private(set) var routeHistory: [AppRoute] = []

    /// Недавно открытые облачные хранилища (ID в порядке последнего посещения).
    @Published private(set) var recentStorageIDs: [UUID] = []

    /// Файлы и папки, перетащенные или выбранные на главном экране в карточке «Поделиться».
    @Published var pendingShareURLs: [URL] = []
    #if DEBUG
    @Published var pendingSpaceInvite: SharedSpaceInviteLink?
    #endif

    /// Целевой раздел при программном переходе в «Настройки».
    @Published var pendingSettingsFocusSection: String? = nil

    /// Настройка темы оформления (перенесена в раздел «Настройки»).
    @Published var themePreference: AppThemePreference {
        didSet {
            UserDefaults.standard.set(themePreference.rawValue, forKey: Self.themePreferenceKey)
        }
    }

    @Published var closeBehavior: CloseBehavior {
        didSet {
            closeBehavior.save()
            AppTrayController.shared?.closeBehavior = closeBehavior
        }
    }

    @Published private(set) var selectedConnectionID: UUID?

    @Published private(set) var rclonePath: String?
    @Published private(set) var rcloneVersion: String?
    @Published private(set) var isDiscoveringRclone = false
    @Published private(set) var isRefreshingRemotes = false
    @Published private(set) var remotes: [RemoteConnection] = []

    @Published private(set) var aria2Path: String?
    @Published private(set) var aria2Version: String?
    @Published private(set) var isDiscoveringAria2 = false

    // Состояние встроенных компонентов (rclone, aria2) для настроек.
    @Published private(set) var components: [ComponentStatus] = []
    @Published private(set) var isDiscoveringComponents = false
    @Published private(set) var ytdlpUpdateStatus: String?
    @Published private(set) var availableYTDLPVersion: String?
    @Published private(set) var isCheckingYTDLPUpdate = false
    @Published private(set) var availableComponentUpdates: [DependencyComponentID: ComponentUpdateOffer] = [:]
    @Published private(set) var isCheckingComponentUpdates = false
    @Published private(set) var isUpdatingComponents = false
    @Published private(set) var componentUpdatesMessage: String?

    private static let lastComponentUpdateCheckKey = "DownDone.components.lastUpdateCheck"
    private static let lastManifestRevisionKey = "DownDone.components.lastManifestRevision"
    private static let componentUpdateCheckInterval: TimeInterval = 24 * 60 * 60

    @Published var showingComponentSetupPrompt = false
    @Published var showingTorrentAssociationPrompt = false
    @Published var showingClosePrompt = false

    @Published var rcloneError: String?
    @Published var remotesError: String?
    @Published var aria2Error: String?

    /// Этап 8: компактное окно «Скачать по ссылке» (кнопка «Вставить»).
    /// Состояние живёт здесь, чтобы его могли открыть и меню, и toolbar, и сайдбар.
    @Published var showingLinkSheet = false {
        didSet {
            if !showingLinkSheet {
                linkSheetSeedText = nil
                linkSheetSeedFileURL = nil
                // Подсказки показываем только после закрытия листа и с
                // небольшой задержкой, чтобы не столкнуться с анимацией.
                if startupFinished { scheduleStartupPrompts() }
            }
        }
    }
    /// Ревизия открытия окна: позволяет обновить LinkDownloadSheet, если новая
    /// ссылка (например, `downdone://share?...`) пришла при уже открытом окне.
    @Published private(set) var linkSheetRevision = UUID()
    /// URL, прочитанный из буфера в момент нажатия «Вставить».
    /// Чтение выполняется только по действию пользователя; фонового
    /// мониторинга буфера нет.
    @Published private(set) var linkSheetSeedText: String?
    /// Локальный .torrent, выбранный через меню или перетащенный в окно.
    @Published private(set) var linkSheetSeedFileURL: URL?

    /// Открывает окно «Скачать по ссылке», читая системный буфер ровно
    /// в этот момент (повторное нажатие всегда проверяет буфер заново).
    /// `pasteboard` параметризован только для автономных проверок.
    func openLinkSheet(from pasteboard: NSPasteboard = .general) {
        linkSheetSeedFileURL = nil
        if let magnet = LinkClipboardExtractor.torrentLink(from: pasteboard) {
            linkSheetSeedText = magnet
        } else {
            linkSheetSeedText = LinkClipboardExtractor.url(from: pasteboard)?.absoluteString
        }
        linkSheetRevision = UUID()
        if showingComponentSetupPrompt || showingTorrentAssociationPrompt || showingClosePrompt {
            presentLinkSheet()
        } else {
            showingLinkSheet = true
        }
    }

    /// Тестовая точка подмены системного диалога. В обычном запуске nil —
    /// показывается NSOpenPanel. Буфер обмена здесь не читается.
    var torrentOpenPanel: (() -> URL?)?

    /// Системный диалог выбора .torrent. Приложение не становится
    /// обработчиком по умолчанию и не изменяет исходный файл.
    func chooseTorrentFile() {
        let url: URL?
        if let torrentOpenPanel {
            url = torrentOpenPanel()
        } else {
            url = Self.presentTorrentOpenPanel()
        }
        guard let url else { return }
        openTorrentFile(url)
    }

    private static func presentTorrentOpenPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.title = L10n.t("Open torrent file")
        panel.prompt = L10n.t("Open")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        if let type = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    func openTorrentFile(_ url: URL) {
        guard url.pathExtension.lowercased() == "torrent",
              FileManager.default.fileExists(atPath: url.path) else { return }
        linkSheetSeedText = nil
        linkSheetSeedFileURL = url
        linkSheetRevision = UUID()
        presentLinkSheet()
    }

    func openP2PShareLink(_ url: URL) {
        guard P2PShareLink.isShareURL(url) else { return }
        linkSheetSeedFileURL = nil
        linkSheetSeedText = url.absoluteString
        linkSheetRevision = UUID()
        presentLinkSheet()
    }

    /// Последний обработанный URL: одно и то же событие может прийти и через
    /// application(_:open:), и через SwiftUI onOpenURL.
    private var lastIncomingURL: (url: URL, date: Date)?

    /// Маршрутизация URL, открытых через Finder/LaunchServices или onOpenURL:
    /// `.torrent`, одноразовые P2P-ссылки и списки файлов из `downdone://`.
    func handleIncomingURLs(_ urls: [URL]) {
        let now = Date()
        let fresh = urls.filter { url in
            guard let lastIncomingURL else { return true }
            return lastIncomingURL.url != url || now.timeIntervalSince(lastIncomingURL.date) >= 1.5
        }
        guard !fresh.isEmpty else { return }
        if let lastURL = fresh.last, !SpaceLaunchRoute.matches(lastURL) {
            lastIncomingURL = (lastURL, now)
        }
        for url in fresh {
            // Keep malformed or disabled space invitations out of the ordinary
            // download sheet and history, including the launch-time URL path.
            if SpaceLaunchRoute.matches(url) {
                #if DEBUG
                if let link = SpaceLaunchRoute.invitation(url) {
                    pendingSpaceInvite = link
                    navigate(to: .share)
                }
                #endif
                continue
            }
            if P2PShareLink.isShareURL(url) {
                openP2PShareLink(url)
            } else if url.scheme == "downdone", url.host == "share-files",
                      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      (1...100).contains(items.count) {
                let files = items.compactMap { item -> URL? in
                    guard item.name == "file", let path = item.value, path.hasPrefix("/"),
                          !path.utf8.contains(0) else { return nil }
                    return URL(fileURLWithPath: path)
                }
                if files.count == items.count { openShare(with: files) }
            } else if url.scheme == "downdone", url.host == "open",
                      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let targetRaw = items.first(where: { $0.name == "url" })?.value,
                      let targetURL = LinkClipboardExtractor.urlFromText(targetRaw)
                          ?? URL(string: targetRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
                      HTTPURLPolicy.isPotentiallyAllowed(targetURL) {
                linkSheetSeedFileURL = nil
                linkSheetSeedText = targetURL.absoluteString
                linkSheetRevision = UUID()
                presentLinkSheet()
            } else if url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https" {
                linkSheetSeedFileURL = nil
                linkSheetSeedText = url.absoluteString
                linkSheetRevision = UUID()
                presentLinkSheet()
            } else if url.isFileURL, url.pathExtension.lowercased() == "torrent" {
                openTorrentFile(url)
            }
        }
    }

    /// Окно загрузки по ссылке открывается поверх запуска приложения: SwiftUI
    /// не показывает два листа одновременно, а окно из трея должно успеть
    /// выйти вперёд. Поэтому закрываем стартовые подсказки и показываем лист
    /// следующим тактом — после того как окно видимо и чужой лист исчез.
    private func presentLinkSheet() {
        if showingComponentSetupPrompt {
            showingComponentSetupPrompt = false
            hasEvaluatedComponentPrompt = false
        }
        if showingTorrentAssociationPrompt {
            showingTorrentAssociationPrompt = false
            hasEvaluatedTorrentPrompt = false
        }
        if showingClosePrompt {
            showingClosePrompt = false
        }
        startupPromptsTask?.cancel()
        presentLinkSheetTask?.cancel()
        presentLinkSheetTask = Task { @MainActor [weak self] in
            // Ждём завершения анимации закрытия листа (обычно < 400 мс) и
            // убеждаемся, что на окне не осталось другого листа.
            for _ in 0..<12 {
                guard let self, !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(100))
                guard !self.showingComponentSetupPrompt,
                      !self.showingTorrentAssociationPrompt,
                      !self.showingClosePrompt else { continue }
                self.showingLinkSheet = true
                return
            }
            self?.showingLinkSheet = true
        }
    }

    let registry: ProviderRegistry
    let accountManager: AccountManager
    let browserManager: BrowserSessionManager
    let downloads: DownloadManager
    let shareManager: P2PShareSessionManager
    let sharedSpacesManager: SharedSpacesManager
    let lanShareManager: LANShareManager
    let torrentShareManager: TorrentShareSessionManager
    let dependencyManager: DependencyManager
    let componentInstaller: ComponentInstaller
    let previewService: PreviewService

    private let browsers: BrowserStore
    private var hasStarted = false
    private var startTask: Task<Void, Never>?
    private var startupFinished = false
    private var startupPromptsTask: Task<Void, Never>?
    private var presentLinkSheetTask: Task<Void, Never>?
    private var hasEvaluatedComponentPrompt = false
    private var hasEvaluatedTorrentPrompt = false
    private static let selectedConnectionKey = "selectedStorageConnectionID"
    private static let recentStoragesKey = "DownDone.recentStorageIDs"
    private static let themePreferenceKey = "DownDone.themePreference"
    private static let componentSetupPromptDismissedKey = "DownDone.componentSetupPromptDismissed"

    init() {
        let accountManager = AccountManager()
        self.accountManager = accountManager

        let registry = ProviderRegistry()
        registry.registerBrowserAdapter(for: .yandexDisk) {
            YandexRcloneStorageAdapter(accountManager: accountManager)
        }
        registry.registerBrowserAdapter(for: .iCloudDrive) {
            ICloudStorageAdapter(accountManager: accountManager)
        }
        for providerID: ProviderID in [.googleDrive, .dropbox, .oneDrive] {
            registry.registerBrowserAdapter(for: providerID) {
                ProviderRcloneStorageAdapter(
                    providerID: providerID,
                    accountManager: accountManager
                )
            }
        }
        self.registry = registry
        self.browsers = BrowserStore(registry: registry)

        let browserManager = BrowserSessionManager()
        self.browserManager = browserManager
        self.dependencyManager = DependencyManager.shared
        self.componentInstaller = ComponentInstaller()

        // Этап 7B: движок публичных ссылок облачных провайдеров.
        // При каждом запуске задания повторно разрешает исходную публичную
        // ссылку через реестр провайдеров и делегирует скачивание aria2.
        let cloudPublicEngine = CloudPublicDownloadEngine(
            aria2: Aria2DownloadEngine(),
            resolve: { url in
                guard let resolver = registry.resolver(for: url) else {
                    throw CloudPublicLinkError.invalidLink
                }
                return try await resolver.resolve(url)
            }
        )
        self.shareManager = P2PShareSessionManager()
        self.sharedSpacesManager = SharedSpacesManager()
        let lanShareManager = LANShareManager()
        self.lanShareManager = lanShareManager
        let torrentShareManager = TorrentShareSessionManager()
        self.torrentShareManager = torrentShareManager
        self.previewService = PreviewService(
            reader: RemoteFileReader(accountProvider: accountManager),
            cache: .shared
        )
        self.downloads = DownloadManager(
            iCloudEngine: ICloudDownloadEngine(accountManager: accountManager),
            cloudPublicEngine: cloudPublicEngine,
            webKitEngine: WebKitDownloadEngine(coordinator: browserManager),
            ytdlpEngine: YTDLPDownloadEngine(),
            p2pEngine: P2PDownloadEngine(),
            archiveExtractEngine: ArchiveExtractionDownloadEngine(
                reader: RemoteFileReader(accountProvider: accountManager),
                planStore: .shared,
                indexCache: .shared,
                mountedDisks: LocalStorage.mountedDisks
            ),
            leaseAwareServiceProvider: { accountID, failedVersion in
                let resolved = try await accountManager.serviceWithLeaseAsync(
                    forAccountID: accountID,
                    forceRefreshIfVersion: failedVersion
                )
                return (resolved.service, resolved.leaseVersion)
            },
            serviceProvider: { accountID in
                try await accountManager.serviceAsync(forAccountID: accountID)
            }
        )
        self.selectedConnectionID = UserDefaults.standard
            .string(forKey: Self.selectedConnectionKey)
            .flatMap(UUID.init(uuidString:))
        self.recentStorageIDs = (UserDefaults.standard.stringArray(forKey: Self.recentStoragesKey) ?? [])
            .compactMap(UUID.init(uuidString:))
        self.themePreference = UserDefaults.standard
            .string(forKey: Self.themePreferenceKey)
            .flatMap(AppThemePreference.init(rawValue:)) ?? .system
        self.closeBehavior = CloseBehavior.load()

        let downloads = self.downloads
        lanShareManager.onAccepted = { [weak downloads, weak lanShareManager] id, offer, directory in
            downloads?.beginLANReceive(id: id, offer: offer, directory: directory) { [weak lanShareManager] in
                await lanShareManager?.cancelAndWait(id)
            }
        }
        lanShareManager.onProgress = { [weak downloads] id, progress in
            downloads?.updateLANReceive(id: id, progress: progress)
        }
        lanShareManager.onFinished = { [weak downloads] id, result in
            downloads?.finishLANReceive(id: id, result: result)
        }
    }

    var service: RcloneService? {
        guard let rclonePath else { return nil }
        return RcloneService(executableURL: URL(fileURLWithPath: rclonePath))
    }

    var isRcloneAvailable: Bool { rclonePath != nil }

    var accounts: [Account] { accountManager.accounts }

    var storageConnections: [StorageConnection] {
        accountManager.storageConnections
    }

    var selectedConnection: StorageConnection? {
        guard let selectedConnectionID else { return nil }
        return accountManager.storageConnection(forID: selectedConnectionID)
    }

    var selectedAccount: Account? {
        selectedConnection.flatMap(accountManager.account(for:))
    }

    /// Браузер выбранного хранилища. У каждого подключения есть собственный
    /// экземпляр состояния, поэтому пути и файлы не смешиваются.
    var browser: StorageBrowserViewModel {
        browsers.browser(for: selectedConnection)
    }

    func browser(for connection: StorageConnection) -> StorageBrowserViewModel {
        browsers.browser(for: connection)
    }

    func storageConnection(forID id: UUID) -> StorageConnection? {
        accountManager.storageConnection(forID: id)
    }

    // MARK: - Bento navigation & recent storages

    var canGoBack: Bool {
        activeRoute != .home
    }

    var backButtonTitle: String {
        guard activeRoute != .home else { return L10n.t("Back") }
        let target = routeHistory.last(where: { route in
            if case .storage(let id) = route {
                return storageConnection(forID: id) != nil
            }
            return true
        }) ?? .home
        switch target {
        case .home:
            return L10n.t("Home")
        case .storages:
            return L10n.t("Clouds")
        case .storage(let id):
            return storageConnection(forID: id)?.displayName ?? target.defaultTitle
        default:
            return target.defaultTitle
        }
    }

    var currentRouteTitle: String {
        switch activeRoute {
        case .storage(let id):
            storageConnection(forID: id)?.displayName ?? activeRoute.defaultTitle
        default:
            activeRoute.defaultTitle
        }
    }

    func navigate(to route: AppRoute) {
        guard route != activeRoute else { return }
        if route == .home {
            routeHistory.removeAll()
            activeRoute = .home
            return
        }

        if let existingIndex = routeHistory.firstIndex(of: route) {
            routeHistory.removeSubrange(existingIndex...)
        } else {
            routeHistory.append(activeRoute)
        }
        activeRoute = route
        syncSelection(for: route)

        if case .storage(let id) = route {
            recordStorageVisit(id)
            if let connection = storageConnection(forID: id) {
                selectedConnectionID = connection.id
                persistSelectedConnection()
                let browser = browsers.browser(for: connection)
                Task {
                    await browser.loadIfNeeded()
                }
            }
        }
    }

    func openP2PConnectivitySettings() {
        pendingSettingsFocusSection = "p2pConnectivity"
        navigate(to: .settings)
    }

    func goBack() {
        guard activeRoute != .home else { return }
        while let previous = routeHistory.popLast() {
            if case .storage(let id) = previous, storageConnection(forID: id) == nil {
                continue
            }
            activeRoute = previous
            syncSelection(for: previous)
            return
        }
        activeRoute = .home
    }

    func goHome() {
        routeHistory.removeAll()
        activeRoute = .home
    }

    func openStorage(_ connection: StorageConnection) {
        navigate(to: .storage(connection.id))
    }

    func sourceStorage(for job: DownloadJob) -> StorageConnection? {
        storageConnections.first {
            $0.configurationIdentifier == job.accountID
                && (job.engineID == .iCloudDrive
                    ? $0.type == .localFolder
                    : $0.remoteName == job.remoteName)
        }
    }

    func openSourceFolder(_ path: String, in connection: StorageConnection) {
        browser(for: connection).prepareNavigation(to: path)
        openStorage(connection)
    }

    func recordStorageVisit(_ id: UUID) {
        recentStorageIDs.removeAll { $0 == id }
        recentStorageIDs.insert(id, at: 0)
        if recentStorageIDs.count > 12 {
            recentStorageIDs = Array(recentStorageIDs.prefix(12))
        }
        UserDefaults.standard.set(recentStorageIDs.map(\.uuidString), forKey: Self.recentStoragesKey)
    }

    /// Последние посещённые хранилища; если история короче `limit`, добираем из подключённых.
    func recentStorages(limit: Int = 4) -> [StorageConnection] {
        let available = storageConnections
        guard !available.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })

        var result: [StorageConnection] = []
        var seen: Set<UUID> = []
        for id in recentStorageIDs {
            guard result.count < limit, let connection = byID[id], seen.insert(id).inserted else {
                continue
            }
            result.append(connection)
        }
        for connection in available where result.count < limit {
            if seen.insert(connection.id).inserted {
                result.append(connection)
            }
        }
        return result
    }

    func openShare(with urls: [URL]) {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.standardizedFileURL.path) }
        if !existing.isEmpty {
            pendingShareURLs.append(contentsOf: existing)
        }
        navigate(to: .share)
    }

    func consumePendingShareURLs() -> [URL] {
        let urls = pendingShareURLs
        pendingShareURLs.removeAll()
        return urls
    }

    private func syncSelection(for route: AppRoute) {
        switch route {
        case .home, .storages, .localFiles:
            break
        case .storage(let id):
            selection = .storage(id)
        case .activeDownloads:
            selection = .activeDownloads
        case .completedDownloads:
            selection = .completedDownloads
        case .share:
            selection = .share
        case .addStorage:
            selection = .addStorage
        case .settings:
            selection = .settings
        }
    }

    // MARK: - Lifecycle

    func startInBackground(onComplete: (@MainActor () -> Void)? = nil) {
        guard startTask == nil, !hasStarted else { return }
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.start()
            onComplete?()
        }
    }

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        lanShareManager.start()

        // Migrate compatible credential entries once, off MainActor so a
        // system permission prompt does not block the interface.
        await accountManager.migrateLegacyKeychainIfNeeded()

        // Этап 9A.1: убрать cookies-файлы, оставшиеся после аварийного
        // завершения прошлого запуска. Активные процессы и частичные
        // медиафайлы не затрагиваются.
        await Task.detached(priority: .utility) {
            MediaCookieStore.cleanupStaleTemporaryFiles()
            TorrentSessionStore.cleanupStaleRuntimeDirectories()
            TorrentShareSessionManager.cleanupStaleRuntimeDirectories()
            P2PResumeStore.cleanupExpired()
        }.value

        let torrentRetentionDays = TorrentSettings.load().cacheRetentionDays
        if torrentRetentionDays > 0 {
            _ = downloads.cleanupCompletedTorrentMetadata(olderThanDays: torrentRetentionDays)
        }

        await validateComponents()
        await refreshRemotes()
        finishInitialSelection()
        await loadSelectedBrowserIfNeeded()
        startupFinished = true
        // Небольшая задержка: если приложение запущено открытием .torrent или
        // ссылки, URL успевает прийти в onOpenURL и стартовые подсказки не
        // перекрывают лист загрузки.
        scheduleStartupPrompts()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.checkComponentUpdatesIfDue()
        }
    }

    // MARK: - Startup Prompts

    var missingDownloadableComponents: [ComponentStatus] {
        components.filter { !$0.isAvailable && ComponentInstaller.isDownloadable($0.id) }
    }

    private func scheduleStartupPrompts(after delay: Duration = .milliseconds(500)) {
        startupPromptsTask?.cancel()
        startupPromptsTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.evaluateStartupPrompts()
        }
    }

    private func evaluateStartupPrompts() {
        guard !showingClosePrompt else { return }
        // Приложение могло быть запущено двойным кликом по .torrent: пока открыт
        // лист загрузки, подсказки откладываются до его закрытия.
        guard !showingLinkSheet else { return }
        guard !hasEvaluatedComponentPrompt else {
            // Компоненты уже проверены; осталась подсказка об ассоциации.
            evaluateTorrentAssociationPromptIfNeeded()
            return
        }
        hasEvaluatedComponentPrompt = true

        let dismissed = UserDefaults.standard.bool(forKey: Self.componentSetupPromptDismissedKey)
        let unavailableComponents = components.filter { !$0.isAvailable }
        guard !unavailableComponents.isEmpty else {
            evaluateTorrentAssociationPromptIfNeeded()
            return
        }
        // Прежде чем объявлять компоненты отсутствующими или просить скачать их,
        // ещё раз проверяем все недоступные (включая aria2): первая проверка могла
        // споткнуться о временный сбой при холодном запуске.
        Task { @MainActor [weak self] in
            guard let self else { return }
            for status in unavailableComponents {
                await self.dependencyManager.validate(status.id, waitForCurrent: true)
            }
            self.syncPublishersFromDependencies()
            if self.missingDownloadableComponents.isEmpty || dismissed {
                self.evaluateTorrentAssociationPromptIfNeeded()
            } else if self.showingLinkSheet {
                self.hasEvaluatedComponentPrompt = false
            } else {
                self.showingComponentSetupPrompt = true
            }
        }
    }

    func downloadMissingComponents() async {
        await componentInstaller.installMissing()
        await validateComponents()
        if isRcloneAvailable {
            await refreshRemotes()
            finishInitialSelection()
        }
        if showingComponentSetupPrompt && missingDownloadableComponents.isEmpty {
            showingComponentSetupPrompt = false
            scheduleTorrentAssociationPromptIfNeeded()
        }
    }

    func dismissComponentSetupPrompt(dontAskAgain: Bool) {
        if dontAskAgain {
            UserDefaults.standard.set(true, forKey: Self.componentSetupPromptDismissedKey)
        }
        showingComponentSetupPrompt = false
        scheduleTorrentAssociationPromptIfNeeded()
    }

    func scheduleTorrentAssociationPromptIfNeeded() {
        guard !hasEvaluatedTorrentPrompt else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            self.evaluateTorrentAssociationPromptIfNeeded()
        }
    }

    private func evaluateTorrentAssociationPromptIfNeeded() {
        // Пока открыт другой лист, подсказки не показываем: SwiftUI не
        // отображает два листа одновременно, и подсказка «перекрыла» бы лист.
        guard !hasEvaluatedTorrentPrompt,
              !showingLinkSheet,
              !showingComponentSetupPrompt,
              !showingClosePrompt else { return }
        hasEvaluatedTorrentPrompt = true
        guard !TorrentAssociationManager.shared.isDefaultTorrentHandler(),
              !TorrentAssociationManager.shared.isPromptDismissed else {
            return
        }
        showingTorrentAssociationPrompt = true
    }

    func dismissTorrentAssociationPrompt(dontAskAgain: Bool) {
        if dontAskAgain {
            TorrentAssociationManager.shared.isPromptDismissed = true
        }
        showingTorrentAssociationPrompt = false
    }

    // MARK: - Components (DependencyManager)

    /// Полная проверка всех компонентов: встроенные rclone/aria2,
    /// затем пользовательские и системные, если встроенные недоступны.
    func validateComponents() async {
        isDiscoveringComponents = true
        isDiscoveringAria2 = true
        isDiscoveringRclone = true
        defer {
            isDiscoveringComponents = false
            isDiscoveringAria2 = false
            isDiscoveringRclone = false
        }

        await dependencyManager.validateAll()
        syncPublishersFromDependencies()
    }

    func revalidateComponents() async {
        await validateComponents()
    }

    func revalidateComponent(_ id: DependencyComponentID) async {
        switch id {
        case .rclone:
            isDiscoveringRclone = true
        case .aria2:
            isDiscoveringAria2 = true
        default:
            break
        }
        defer {
            switch id {
            case .rclone:
                isDiscoveringRclone = false
            case .aria2:
                isDiscoveringAria2 = false
            default:
                break
            }
        }

        await dependencyManager.validate(id)
        syncPublishersFromDependencies()
    }

    func isDiscoveringComponent(_ id: DependencyComponentID) -> Bool {
        switch id {
        case .rclone: isDiscoveringRclone
        case .aria2: isDiscoveringAria2
        default: false
        }
    }

    func checkComponentUpdatesIfDue() async {
        let lastCheck = UserDefaults.standard.double(forKey: Self.lastComponentUpdateCheckKey)
        if lastCheck > 0, Date().timeIntervalSince1970 - lastCheck < Self.componentUpdateCheckInterval {
            return
        }
        await checkAllComponentUpdates(manual: false)
    }

    func checkAllComponentUpdates(manual: Bool = true) async {
        guard !isCheckingComponentUpdates, !isUpdatingComponents else { return }
        isCheckingComponentUpdates = true
        if manual { componentUpdatesMessage = nil }
        defer { isCheckingComponentUpdates = false }

        let minRevision = max(1, UserDefaults.standard.integer(forKey: Self.lastManifestRevisionKey))
        async let manifestResult: Result<ComponentsManifest, Error> = {
            do {
                return .success(try await ComponentsManifestUpdater().fetchVerifiedManifest(minimumRevision: minRevision))
            } catch {
                return .failure(error)
            }
        }()
        async let ytdlpResult: Result<String, Error> = {
            do {
                return .success(try await MediaComponentUpdater().latestVersion())
            } catch {
                return .failure(error)
            }
        }()

        let (mRes, yRes) = await (manifestResult, ytdlpResult)
        let manifest = try? mRes.get()
        let officialYTDLP = try? yRes.get()

        if let manifest {
            UserDefaults.standard.set(manifest.revision, forKey: Self.lastManifestRevisionKey)
        }
        if manifest != nil || officialYTDLP != nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastComponentUpdateCheckKey)
        }

        let descriptors = Dictionary(uniqueKeysWithValues: dependencyManager.componentIDs().compactMap { id in
            dependencyManager.descriptor(for: id).map { (id, $0) }
        })
        let userOverridden = Set(dependencyManager.componentIDs().filter { hasUserPath(for: $0) })
        let offers = ComponentsManifestUpdater.availableUpdates(
            manifest: manifest,
            officialYTDLPVersion: officialYTDLP,
            statuses: components,
            descriptors: descriptors,
            userOverriddenIDs: userOverridden
        )
        availableComponentUpdates = offers
        if let ytdlpOffer = offers[.ytDlp] {
            availableYTDLPVersion = ytdlpOffer.availableVersion
        } else if officialYTDLP != nil {
            availableYTDLPVersion = nil
        }

        if manual {
            if manifest == nil && officialYTDLP == nil {
                componentUpdatesMessage = L10n.t("Could not check for component updates.")
            } else if offers.isEmpty {
                componentUpdatesMessage = L10n.t("All components are up to date.")
            } else {
                componentUpdatesMessage = nil
            }
        }
    }

    func installComponentUpdate(_ id: DependencyComponentID) async {
        guard !isUpdatingComponents, let offer = availableComponentUpdates[id] else { return }
        isUpdatingComponents = true
        componentUpdatesMessage = nil
        defer { isUpdatingComponents = false }
        await applyComponentUpdate(offer)
    }

    func installAllComponentUpdates() async {
        guard !isUpdatingComponents, !availableComponentUpdates.isEmpty else { return }
        isUpdatingComponents = true
        componentUpdatesMessage = nil
        defer { isUpdatingComponents = false }
        for id in ComponentInstaller.downloadableIDs {
            guard let offer = availableComponentUpdates[id] else { continue }
            await applyComponentUpdate(offer)
        }
    }

    private func applyComponentUpdate(_ offer: ComponentUpdateOffer) async {
        switch offer.source {
        case .ytdlpOfficial:
            let installer = componentInstaller
            installer.setProgress(.ytDlp, fraction: nil, message: L10n.t("Downloading…"), running: true)
            ytdlpUpdateStatus = L10n.t("Downloading update…")
            do {
                try await dependencyManager.installYTDLPUpdate(
                    version: offer.availableVersion,
                    onProgress: { stage in
                        Task { @MainActor in
                            switch stage {
                            case .downloading(let fraction):
                                installer.setProgress(.ytDlp, fraction: fraction, message: L10n.t("Downloading…"), running: true)
                            case .verifying:
                                installer.setProgress(.ytDlp, fraction: nil, message: L10n.t("Verifying…"), running: true)
                            }
                        }
                    }
                )
                availableComponentUpdates.removeValue(forKey: offer.id)
                availableYTDLPVersion = nil
                installer.setProgress(.ytDlp, fraction: 1, message: L10n.t("Updated"), running: false)
                ytdlpUpdateStatus = L10n.f("yt-dlp is up to date (%@).", offer.availableVersion)
            } catch {
                installer.setProgress(.ytDlp, fraction: nil, message: error.localizedDescription, running: false)
                componentUpdatesMessage = error.localizedDescription
                ytdlpUpdateStatus = error.localizedDescription
            }
        case .signedManifest(let entry):
            let ok = await componentInstaller.installManifestUpdate(offer.id, entry: entry)
            await dependencyManager.validate(offer.id, waitForCurrent: true)
            if ok {
                availableComponentUpdates.removeValue(forKey: offer.id)
                if [.ytDlp, .ffmpeg, .ffprobe, .quickJS].contains(offer.id) {
                    MediaMetadataCache.shared.invalidateAll()
                }
                if offer.id == .rclone && isRcloneAvailable {
                    await refreshRemotes()
                }
            }
        }
        syncPublishersFromDependencies()
    }

    func checkYTDLPUpdate() async {
        guard !isCheckingYTDLPUpdate else { return }
        isCheckingYTDLPUpdate = true
        defer { isCheckingYTDLPUpdate = false }
        availableYTDLPVersion = nil
        do {
            let latest = try await MediaComponentUpdater().latestVersion()
            let installed = dependencyManager.status(for: .ytDlp).version
                ?? DependencyCatalog.ytDlpDescriptor.pinnedVersion
            if MediaComponentUpdater.compare(latest, installed) == .orderedDescending {
                availableYTDLPVersion = latest
                ytdlpUpdateStatus = L10n.f("yt-dlp %@ is available.", latest)
            } else {
                ytdlpUpdateStatus = L10n.f("yt-dlp is up to date (%@).", installed)
            }
        } catch {
            ytdlpUpdateStatus = L10n.f("Failed to check for updates: %@", error.localizedDescription)
        }
    }

    func installYTDLPUpdate() async {
        guard !isCheckingYTDLPUpdate, let version = availableYTDLPVersion else { return }
        isCheckingYTDLPUpdate = true
        let installer = componentInstaller
        installer.setProgress(.ytDlp, fraction: nil, message: L10n.t("Downloading…"), running: true)
        ytdlpUpdateStatus = L10n.t("Downloading update…")
        defer { isCheckingYTDLPUpdate = false }
        do {
            try await dependencyManager.installYTDLPUpdate(
                version: version,
                onProgress: { stage in
                    Task { @MainActor in
                        switch stage {
                        case .downloading(let fraction):
                            installer.setProgress(.ytDlp, fraction: fraction, message: L10n.t("Downloading…"), running: true)
                        case .verifying:
                            installer.setProgress(.ytDlp, fraction: nil, message: L10n.t("Verifying…"), running: true)
                        }
                    }
                }
            )
            availableComponentUpdates.removeValue(forKey: .ytDlp)
            availableYTDLPVersion = nil
            installer.setProgress(.ytDlp, fraction: 1, message: L10n.t("Updated"), running: false)
            ytdlpUpdateStatus = L10n.f("yt-dlp is up to date (%@).", version)
        } catch {
            installer.setProgress(.ytDlp, fraction: nil, message: error.localizedDescription, running: false)
            ytdlpUpdateStatus = error.localizedDescription
        }
        syncPublishersFromDependencies()
    }

    func useBundledYTDLP() async {
        guard !isCheckingYTDLPUpdate else { return }
        isCheckingYTDLPUpdate = true
        defer { isCheckingYTDLPUpdate = false }
        do {
            try await dependencyManager.useBundledYTDLP()
            availableYTDLPVersion = nil
            ytdlpUpdateStatus = nil
        } catch {
            ytdlpUpdateStatus = error.localizedDescription
        }
        syncPublishersFromDependencies()
    }

    func hasUserPath(for id: DependencyComponentID) -> Bool {
        dependencyManager.userPath(for: id) != nil
    }

    /// Краткая подсказка, если компонент недоступен.
    func componentHint(for id: DependencyComponentID) -> String {
        switch id {
        case .rclone:
            L10n.t("Without rclone, cloud downloads are unavailable; HTTP/HTTPS downloads continue to work. Reinstall the app or select rclone manually.")
        case .aria2:
            L10n.t("Without aria2, direct HTTP/HTTPS downloads are unavailable; cloud and browser (WebKit) downloads continue to work.")
        case .ytDlp:
            L10n.t("Without yt-dlp, video and audio downloads are unavailable; cloud, HTTP, and browser downloads continue to work.")
        case .ffmpeg:
            L10n.t("Without FFmpeg, separate streams cannot be merged or audio converted. Single ready-made files can still be downloaded.")
        case .ffprobe:
            L10n.t("Without FFprobe, output media files cannot be verified; media downloads will stop with an error.")
        case .quickJS:
            L10n.t("Without QuickJS, some YouTube videos may require sign-in or be unavailable: modern extractors use JavaScript challenges.")
        default:
            L10n.t("Component is unavailable.")
        }
    }

    /// Системный диалог выбора стороннего исполняемого файла компонента.
    func chooseComponentExecutable(_ id: DependencyComponentID) {
        guard let descriptor = dependencyManager.descriptor(for: id) else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.f("Select %@", descriptor.displayName)
        panel.message = L10n.f("Choose the %@ executable. The app does not modify or move it.", descriptor.executableName)
        panel.prompt = L10n.t("Select")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = false

        let homebrewDirectory = URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true)
        if FileManager.default.fileExists(atPath: homebrewDirectory.path) {
            panel.directoryURL = homebrewDirectory
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            await adoptComponent(url, id: id)
        }
    }

    /// Отказ от стороннего файла: возврат к встроенному компоненту.
    func resetComponent(_ id: DependencyComponentID) async {
        dependencyManager.setUserPath(nil, for: id)
        if id == .ytDlp {
            await useBundledYTDLP()
            return
        }
        await revalidateComponent(id)
    }

    private func adoptComponent(_ url: URL, id: DependencyComponentID) async {
        dependencyManager.setUserPath(url, for: id)
        await revalidateComponent(id)

        // Пользовательский файл не подошёл — не оставляем битый выбор.
        let status = dependencyManager.status(for: id)
        if !status.isAvailable, status.source != .bundled {
            dependencyManager.setUserPath(nil, for: id)
            await revalidateComponent(id)
        }
    }

    /// Переносит результаты DependencyManager в опубликованные свойства,
    /// которые используют существующие экраны и диалоги.
    private func syncPublishersFromDependencies() {
        components = dependencyManager.allStatuses

        let rcloneStatus = dependencyManager.status(for: .rclone)
        let aria2Status = dependencyManager.status(for: .aria2)

        rclonePath = rcloneStatus.path
        rcloneVersion = rcloneStatus.version
        rcloneError = rcloneStatus.isAvailable ? nil : (rcloneStatus.message ?? L10n.t("rclone is unavailable"))

        aria2Path = aria2Status.path
        aria2Version = aria2Status.version
        aria2Error = aria2Status.isAvailable ? nil : (aria2Status.message ?? L10n.t("aria2 is unavailable"))

        if !rcloneStatus.isAvailable {
            remotes = []
            accountManager.updateExecutableURL(nil)
        } else if let path = rcloneStatus.path {
            accountManager.updateExecutableURL(URL(fileURLWithPath: path))
        }
    }

    // MARK: - rclone discovery

    func discoverRclone() async {
        isDiscoveringRclone = true
        defer { isDiscoveringRclone = false }

        await dependencyManager.validate(.rclone)
        syncPublishersFromDependencies()
    }

    func retryDiscovery() async {
        await validateComponents()
        await refreshRemotes()
        finishInitialSelection()
        await loadSelectedBrowserIfNeeded()
    }

    // MARK: - aria2 discovery

    var isAria2Available: Bool { aria2Path != nil }

    func discoverAria2() async {
        isDiscoveringAria2 = true
        defer { isDiscoveringAria2 = false }

        await dependencyManager.validate(.aria2)
        syncPublishersFromDependencies()
    }

    func retryAria2Discovery() async {
        await discoverAria2()
    }

    func chooseAria2Executable() {
        chooseComponentExecutable(.aria2)
    }

    /// Показывает системный диалог выбора исполняемого файла rclone.
    func chooseRcloneExecutable() {
        chooseComponentExecutable(.rclone)
    }

    // MARK: - Remotes

    func refreshRemotes() async {
        guard let service else {
            remotes = []
            accountManager.updateRcloneRemotes([])
            remotesError = nil
            ensureSelectedConnection()
            return
        }

        isRefreshingRemotes = true
        remotesError = nil
        defer { isRefreshingRemotes = false }

        do {
            let found = try await service.listRemotes()
            remotes = found
            accountManager.updateRcloneRemotes(found)

            if accountManager.accounts.isEmpty {
                remotesError = L10n.t("No connections found.")
            }

            ensureSelectedConnection()
        } catch is CancellationError {
            // Отмена пользователем или завершением задачи — не показываем ошибку.
        } catch {
            remotesError = error.localizedDescription
            ensureSelectedConnection()
        }
    }

    // MARK: - Connection selection

    func selectAccount(_ account: Account) async {
        await selectStorage(StorageConnection(account: account))
    }

    func selectStorage(_ connection: StorageConnection) async {
        let changed = selectedConnectionID != connection.id
        selectedConnectionID = connection.id
        persistSelectedConnection()

        if changed || selection == nil || selection == .addStorage {
            selection = .storage(connection.id)
        }

        let browser = browsers.browser(for: connection)
        await browser.loadIfNeeded()
    }

    func handleAccountAdded(_ account: Account) async {
        let connection = StorageConnection(account: account)
        selectedConnectionID = connection.id
        persistSelectedConnection()
        recordStorageVisit(connection.id)
        selection = .storage(connection.id)
        if activeRoute == .addStorage {
            activeRoute = .storage(connection.id)
        } else {
            navigate(to: .storage(connection.id))
        }
        let browser = browsers.browser(for: connection)
        // Новый аккаунт: принудительная загрузка корня без ручного обновления.
        await browser.reloadAfterAccountChange()
    }

    /// Переподключение облачного аккаунта: credentials заменены, поэтому
    /// загруженное содержимое устарело. Если аккаунт выбран — сразу
    /// перезагружаем; иначе сбрасываем признак загрузки, чтобы следующее
    /// открытие получило свежие данные.
    func handleAccountReconnected(_ account: Account) async {
        let connection = StorageConnection(account: account)
        browsers.update(connection)
        if selectedConnectionID == connection.id {
            let browser = browsers.browser(for: connection)
            await browser.reloadAfterAccountChange()
        } else {
            browsers.invalidate(connection.id)
        }
    }

    func handleAccountDeleted(_ account: Account) async {
        let connection = StorageConnection(account: account)
        browsers.remove(connection.id)
        recentStorageIDs.removeAll { $0 == connection.id }
        UserDefaults.standard.set(recentStorageIDs.map(\.uuidString), forKey: Self.recentStoragesKey)
        routeHistory.removeAll { $0 == .storage(connection.id) }
        if activeRoute == .storage(connection.id) {
            activeRoute = storageConnections.isEmpty ? .home : .storages
        }

        guard selectedConnectionID == connection.id else {
            ensureSelectedConnection()
            return
        }

        if let next = nextPreferredConnection() {
            selectedConnectionID = next.id
            persistSelectedConnection()
            if selection?.isStorage == true || selection == nil {
                selection = .storage(next.id)
            }
            let browser = browsers.browser(for: next)
            await browser.loadIfNeeded()
        } else {
            selectedConnectionID = nil
            persistSelectedConnection()
            if selection?.isStorage == true {
                selection = .addStorage
            }
        }
    }

    // MARK: - Selection persistence

    private func finishInitialSelection() {
        ensureSelectedConnection()

        guard selection == nil else { return }
        if let connection = selectedConnection {
            selection = .storage(connection.id)
        } else if accountManager.accounts.isEmpty {
            selection = .addStorage
        } else {
            selection = .settings
        }
    }

    private func ensureSelectedConnection() {
        let available = storageConnections

        guard !available.isEmpty else {
            selectedConnectionID = nil
            persistSelectedConnection()
            if selection?.isStorage == true {
                selection = .addStorage
            }
            return
        }

        if let selectedConnectionID,
           let current = available.first(where: { $0.id == selectedConnectionID }) {
            browsers.update(current)
            if selection == nil {
                selection = .storage(current.id)
            }
            return
        }

        let storedID = selectedConnectionID
            ?? UserDefaults.standard.string(forKey: Self.selectedConnectionKey)
                .flatMap(UUID.init(uuidString:))

        let preferredAccount = available.first { connection in
            guard connection.id == storedID else { return false }
            return accountManager.account(for: connection)?.isExistingRclone == true
        }?.configurationIdentifier

        let chosenAccount = accountManager.accounts.first { $0.id == preferredAccount }
            ?? accountManager.accounts.first { $0.remoteName == "YD" }
            ?? accountManager.accounts.first { $0.isExistingRclone }
            ?? accountManager.accounts.first

        guard let chosenAccount else {
            selectedConnectionID = nil
            persistSelectedConnection()
            return
        }

        let chosen = StorageConnection(account: chosenAccount)
        selectedConnectionID = chosen.id
        persistSelectedConnection()
        browsers.update(chosen)

        if selection == nil || selection?.isStorage == true || selection == .addStorage {
            selection = .storage(chosen.id)
        }
    }

    private func nextPreferredConnection() -> StorageConnection? {
        let available = storageConnections
        if let yd = available.first(where: { $0.remoteName == "YD" }) {
            return yd
        }
        return available.first
    }

    private func persistSelectedConnection() {
        if let selectedConnectionID {
            UserDefaults.standard.set(
                selectedConnectionID.uuidString,
                forKey: Self.selectedConnectionKey
            )
        } else {
            UserDefaults.standard.removeObject(forKey: Self.selectedConnectionKey)
        }
    }

    private func loadSelectedBrowserIfNeeded() async {
        guard let connection = selectedConnection else { return }
        let browser = browsers.browser(for: connection)
        await browser.loadIfNeeded()
    }
}

/// Кэш независимых браузеров по идентификатору подключения.
@MainActor
private final class BrowserStore {
    private let registry: ProviderRegistry
    private let fallback: StorageBrowserViewModel
    private var models: [UUID: StorageBrowserViewModel] = [:]

    init(registry: ProviderRegistry) {
        self.registry = registry
        self.fallback = StorageBrowserViewModel(registry: registry)
        fallback.selectConnection(nil)
    }

    func browser(for connection: StorageConnection?) -> StorageBrowserViewModel {
        guard let connection else {
            fallback.selectConnection(nil)
            return fallback
        }

        if let existing = models[connection.id] {
            return existing
        }

        let model = StorageBrowserViewModel(registry: registry)
        model.selectConnection(connection)
        models[connection.id] = model
        return model
    }

    func update(_ connection: StorageConnection) {
        models[connection.id]?.updateConnection(connection)
    }

    func remove(_ id: UUID) {
        models.removeValue(forKey: id)
    }

    func invalidate(_ id: UUID) {
        models[id]?.invalidateLoadedState()
    }
}

enum SpaceLaunchRoute {
    static func matches(_ url: URL) -> Bool {
        let host = url.host?.lowercased()
        if url.scheme?.lowercased() == "downdone" { return host == "space" }
        guard host == P2PShareConstants.productionHost || host == P2PShareConstants.legacyHost else { return false }
        return url.path == "/space" || url.path.hasPrefix("/space/")
    }

    #if DEBUG
    /// Accept only the two canonical invite forms. Reject extra query fields,
    /// duplicate IDs, embedded credentials, custom origins and noncanonical keys.
    static func invitation(_ url: URL) -> SharedSpaceInviteLink? {
        guard matches(url), url.absoluteString.utf8.count <= 512,
              let link = try? SharedSpaceInviteLink.parse(url, allowLoopback: false),
              link.secretBytes.count == 32, P2PCrypto.base64UrlEncode(link.secretBytes) == link.secretString,
              link.originURL == P2PShareConstants.defaultBaseURL ||
                link.originURL.absoluteString == "https://\(P2PShareConstants.legacyHost)" else { return nil }
        let canonical = url.scheme == "downdone" ? link.deepLinkURL : link.shareableURL
        return url.absoluteString == canonical.absoluteString ? link : nil
    }
    #endif
}
