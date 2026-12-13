import AppKit
import Combine
import Foundation

/// Состояние компактного окна «Скачать по ссылке» (этапы 8 и 9A).
///
/// Пользователь открывает кнопкой «Вставить», URL подставляется из буфера
/// (или вводится вручную), провайдер определяется существующими resolver'ами,
/// загрузка создаётся только после подтверждения.
/// Без мониторинга буфера: единственная точка чтения — `prefillFromPasteboard`
/// по действию пользователя.
@MainActor
final class LinkDownloadViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case resolving
        case resolved
        case failed(String)
    }

    @Published var linkText: String = "" {
        didSet {
            guard linkText != oldValue else { return }
            // Изменение URL делает предыдущий результат неактуальным:
            // карточка старого файла не показывается для новой ссылки.
            invalidateResolvedState()
        }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var resolvedLink: ResolvedLink?
    @Published private(set) var yandexFolder: YandexFolderInfo?
    @Published private(set) var errorMessage: String?
    @Published private(set) var webPageLink: ResolvedLink?
    @Published private(set) var resolutionDisposition: CloudLinkResolutionDisposition?
    @Published var destinationDirectory: URL = LinkDownloadViewModel.defaultDestination

    // MARK: BitTorrent (этап 10)

    @Published private(set) var torrentMetadata: TorrentMetadata?
    @Published private(set) var torrentSelectedIndices: Set<Int> = []
    @Published private(set) var torrentWarnings: [String] = []
    @Published private(set) var torrentStatusText: String?
    @Published private(set) var existingTorrentSession: TorrentExistingSessionMatch?
    @Published var confirmResumeExternalTorrentSession = false
    @Published private(set) var extraTrackers: [String] = []
    @Published private(set) var extraWebSeeds: [String] = []
    @Published var extraNetworkInputError: String? = nil
    /// Исходные байты .torrent для сохранения в приватный каталог при
    /// подтверждении. В историю не попадают.
    private var torrentData: Data?
    private var torrentFetchTask: Task<Void, Never>?
    private let torrentService: any TorrentMetadataFetching
    private let torrentPolicy: TorrentNetworkPolicy

    var isTorrent: Bool { torrentMetadata != nil }
    var canAddExtraTorrentSources: Bool { torrentMetadata?.isPrivate == false }

    var currentTorrentNetworkOverrides: TorrentNetworkOverrides? {
        guard canAddExtraTorrentSources else { return nil }
        let overrides = TorrentNetworkOverrides(
            extraTrackers: extraTrackers,
            extraWebSeeds: extraWebSeeds
        )
        return overrides.isEmpty ? nil : overrides
    }

    // MARK: Медиа (этап 9A)

    @Published private(set) var mediaCollection: MediaCollection?
    @Published var selectedMediaIDs = Set<String>()
    @Published private(set) var collectionPageLoading = false
    @Published private(set) var collectionPageError: String?
    @Published private(set) var mediaMetadata: MediaMetadata?
    @Published private(set) var mediaSelection: MediaFormatSelection?
    @Published private(set) var mediaSelectionError: String?
    @Published private(set) var mediaNotice: String?
    @Published private(set) var thumbnailImage: NSImage?
    @Published private(set) var cookieStatus: String?
    @Published private(set) var hasCookies = false
    @Published var mediaOptions = MediaDownloadOptions() {
        didSet {
            guard mediaOptions != oldValue else { return }
            validateMediaOptions(changedFrom: oldValue)
        }
    }

    private let registry: ProviderRegistry
    private let api: any YandexPublicAPIProtocol
    private let cookieStore: any MediaCookieStoreProtocol
    /// Идентификатор актуального запроса: защита от устаревших результатов.
    private var activeRequestID = UUID()
    /// Уникальные имена локальных файлов в пределах одного открытия окна.
    private var usedNames: Set<String> = []
    private var thumbnailTask: Task<Void, Never>?
    /// Последний замер анализа ссылки (9A.1). Только названия этапов и
    /// длительности; секреты и URL сюда не попадают.
    private(set) var lastTrace: MediaPerformanceTrace?

    struct YandexFolderInfo: Equatable, Sendable {
        let publicKey: String
        let name: String
    }

    init(
        registry: ProviderRegistry,
        api: any YandexPublicAPIProtocol = YandexPublicAPI.shared,
        initialText: String? = nil,
        cookieStore: (any MediaCookieStoreProtocol)? = nil,
        torrentService: (any TorrentMetadataFetching)? = nil,
        torrentPolicy: TorrentNetworkPolicy = .appDefault
    ) {
        self.registry = registry
        self.api = api
        self.cookieStore = cookieStore ?? MediaCookieStore()
        self.torrentService = torrentService ?? TorrentMetadataService(policy: torrentPolicy)
        self.torrentPolicy = torrentPolicy
        if let initialText, !initialText.isEmpty {
            self.linkText = initialText
        }
    }

    static var defaultDestination: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    // MARK: - Открытие окна / буфер

    /// Читает буфер обмена при нажатии «Вставить» и подставляет первый
    /// корректный URL. Пустой буфер не считается ошибкой.
    func prefillFromPasteboard() {
        guard linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        if let url = LinkClipboardExtractor.urlFromGeneralPasteboard() {
            linkText = url.absoluteString
        }
    }

    /// Сбрасывает состояние перед показом окна (повторное открытие всегда
    /// проверяет буфер заново).
    func prepareForPresentation() {
        reset(clearText: true)
        prefillFromPasteboard()
        if !linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task { await resolveCurrentLink() }
        }
    }

    func reset(clearText: Bool) {
        activeRequestID = UUID()
        thumbnailTask?.cancel()
        torrentFetchTask?.cancel()
        phase = .idle
        resolvedLink = nil
        yandexFolder = nil
        webPageLink = nil
        resolutionDisposition = nil
        errorMessage = nil
        clearMediaState()
        clearTorrentState()
        usedNames = []
        if clearText {
            linkText = ""
        }
    }

    func invalidateResolvedState() {
        activeRequestID = UUID()
        thumbnailTask?.cancel()
        torrentFetchTask?.cancel()
        phase = .idle
        resolvedLink = nil
        yandexFolder = nil
        webPageLink = nil
        resolutionDisposition = nil
        errorMessage = nil
        clearMediaState()
        clearTorrentState()
    }

    private func clearTorrentState() {
        torrentMetadata = nil
        torrentSelectedIndices = []
        torrentWarnings = []
        torrentStatusText = nil
        torrentData = nil
        existingTorrentSession = nil
        confirmResumeExternalTorrentSession = false
        extraTrackers = []
        extraWebSeeds = []
        extraNetworkInputError = nil
    }

    func loadMoreMedia() async {
        guard var collection = mediaCollection, let start = collection.nextIndex,
              let url = resolvedLink?.normalizedURL,
              let resolver = registry.resolver(for: url) as? MediaLinkResolver, !collectionPageLoading else { return }
        let requestID = activeRequestID
        collectionPageLoading = true
        collectionPageError = nil
        defer { if activeRequestID == requestID { collectionPageLoading = false } }
        do {
            let page = try await resolver.collectionPage(for: url, start: start)
            guard activeRequestID == requestID else { return }
            var existing = Set(collection.items.map(\.id))
            let additions = page.items.filter { existing.insert($0.id).inserted }
            collection.items += additions
            collection.nextIndex = page.nextIndex
            selectedMediaIDs.formUnion(additions.map(\.id))
            mediaCollection = collection
        } catch {
            if activeRequestID == requestID { collectionPageError = error.localizedDescription }
        }
    }

    private func clearMediaState() {
        mediaCollection = nil
        selectedMediaIDs.removeAll()
        collectionPageLoading = false
        collectionPageError = nil
        mediaMetadata = nil
        mediaSelection = nil
        mediaSelectionError = nil
        mediaNotice = nil
        thumbnailImage = nil
        cookieStatus = nil
        hasCookies = false
    }

    var canDownload: Bool {
        guard phase == .resolved else { return false }
        if torrentMetadata != nil {
            return !torrentSelectedIndices.isEmpty
        }
        if mediaCollection != nil { return !selectedMediaIDs.isEmpty }
        if mediaMetadata != nil {
            return mediaSelection != nil && mediaSelectionError == nil
        }
        if yandexFolder != nil { return true }
        return resolvedLink?.resourceType == .file
    }

    var isResolving: Bool { phase == .resolving }
    var isMedia: Bool { mediaMetadata != nil }

    // MARK: - Резолв

    /// Разбирает текущий URL через реестр провайдеров.
    /// Устаревший ответ (пользователь успел изменить ссылку) игнорируется
    /// по `activeRequestID`.
    func resolveCurrentLink() async {
        let trimmed = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            invalidateResolvedState()
            return
        }

        if trimmed.lowercased().hasPrefix("magnet:?") {
            await resolveMagnet(trimmed)
            return
        }

        let hasExplicitScheme: Bool = {
            guard let colon = trimmed.firstIndex(of: ":") else { return false }
            let scheme = String(trimmed[..<colon])
            return !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
        }()
        let candidate = (trimmed.contains("://") || hasExplicitScheme) ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate) else {
            fail(L10n.t("The link is empty or has an invalid format."), disposition: .policyBlocked(message: L10n.t("The link is empty or has an invalid format.")))
            return
        }

        do {
            _ = try HTTPURLPolicy.normalizedURL(
                from: url.absoluteString,
                allowLoopbackForTesting: HTTPURLPolicy.debugAllowsLoopbackForTesting
            )
        } catch {
            let disposition = CloudLinkErrorClassifier.classify(error: error, url: url)
            fail(disposition.userMessage, disposition: disposition)
            return
        }

        let requestID = UUID()
        activeRequestID = requestID
        phase = .resolving
        errorMessage = nil
        resolvedLink = nil
        yandexFolder = nil
        webPageLink = nil
        resolutionDisposition = nil
        clearMediaState()
        clearTorrentState()

        let trace = MediaPerformanceTrace(name: "link-analysis")
        lastTrace = trace
        defer {
            trace.record("viewModel.total")
            trace.logSummary()
        }

        do {
            let resolveStart = trace.checkpoint()
            let resolved = try await MediaPerformanceTrace.$current.withValue(trace) {
                try await registry.resolve(url)
            }
            guard let resolved else {
                guard activeRequestID == requestID else { return }
                trace.record("resolver.registry", since: resolveStart)
                let fallbackURL = CloudLinkErrorClassifier.sanitizePageURL(url)
                if let fallbackURL {
                    let webLink = ResolvedLink(
                        providerID: .http,
                        originalURL: fallbackURL,
                        normalizedURL: fallbackURL,
                        resourceType: .webPage,
                        name: fallbackURL.host ?? fallbackURL.absoluteString,
                        size: nil,
                        metadata: [
                            "domain": fallbackURL.host ?? "",
                            "browserReason": CloudBrowserRequiredReason.unsupportedShareForm.rawValue,
                            "browserMessage": CloudLinkErrorClassifier.defaultBrowserGuidance
                        ],
                        availableActions: [],
                        payload: ["kind": "webPage", "browserReason": CloudBrowserRequiredReason.unsupportedShareForm.rawValue]
                    )
                    webPageLink = webLink
                    resolvedLink = webLink
                    resolutionDisposition = CloudLinkErrorClassifier.classify(resolved: webLink)
                    phase = .resolved
                    trace.record("card.ready")
                } else {
                    fail(
                        L10n.t("Unsupported link. Supported links include public cloud storage links, direct HTTP/HTTPS links, and video/audio from popular platforms."),
                        disposition: .policyBlocked(message: L10n.t("This link is blocked by the URL security policy."))
                    )
                }
                return
            }
            trace.record("resolver.registry", since: resolveStart)
            guard activeRequestID == requestID else { return }

            if let collection = resolved.mediaCollection {
                resolvedLink = resolved
                mediaCollection = collection
                selectedMediaIDs = Set(collection.items.map(\.id))
                resolutionDisposition = .directFile
                phase = .resolved
                trace.record("card.ready")
                return
            }
            if let metadata = resolved.mediaMetadata {
                resolutionDisposition = .directFile
                try await applyMedia(metadata, resolved: resolved, requestID: requestID, trace: trace)
                return
            }

            if resolved.providerID == .yandexDisk {
                try await resolveYandex(resolved, requestID: requestID)
                if activeRequestID == requestID {
                    resolutionDisposition = .directFile
                    trace.record("card.ready")
                }
                return
            }

            if resolved.resourceType == .webPage {
                let disposition = CloudLinkErrorClassifier.classify(resolved: resolved)
                if case .policyBlocked(let message) = disposition {
                    fail(message, disposition: disposition)
                    return
                }
                webPageLink = resolved
                self.resolvedLink = resolved
                self.resolutionDisposition = disposition
                phase = .resolved
                trace.record("card.ready")
                return
            }

            guard resolved.resourceType == .file else {
                let fallbackMessage = L10n.t("This resource type is not supported for downloading yet.")
                fail(fallbackMessage)
                return
            }

            self.resolvedLink = resolved
            self.resolutionDisposition = .directFile
            phase = .resolved
            trace.record("card.ready")
        } catch is CancellationError {
            // Запрос заменён новым: ничего не показываем.
        } catch {
            guard activeRequestID == requestID else { return }
            let disposition = CloudLinkErrorClassifier.classify(error: error, url: url)
            if case .browserRequired(let reason, let pageURL, let message) = disposition {
                let webLink = ResolvedLink(
                    providerID: registry.resolver(for: url)?.providerID ?? .http,
                    originalURL: pageURL,
                    normalizedURL: pageURL,
                    resourceType: .webPage,
                    name: pageURL.host ?? L10n.t("Cloud Page"),
                    size: nil,
                    metadata: [
                        "domain": pageURL.host ?? "",
                        "browserReason": reason.rawValue,
                        "browserMessage": message
                    ],
                    availableActions: [],
                    payload: [
                        "kind": "webPage",
                        "browserReason": reason.rawValue
                    ]
                )
                webPageLink = webLink
                resolvedLink = webLink
                resolutionDisposition = disposition
                phase = .resolved
                trace.record("card.ready")
            } else {
                fail(disposition.userMessage, disposition: disposition)
            }
        }
    }

    private func resolveYandex(_ resolved: ResolvedLink, requestID: UUID) async throws {
        guard let publicKey = resolved.payload["publicKey"] else {
            fail(L10n.t("Failed to resolve the Yandex public resource."))
            return
        }
        let resource = try await api.resource(publicKey: publicKey, path: "/")
        guard activeRequestID == requestID else { return }

        var updatedMetadata = resolved.metadata
        if let md5 = resource.md5, !md5.isEmpty, updatedMetadata["md5"] == nil {
            updatedMetadata["md5"] = md5
        }
        if let sha256 = resource.sha256, !sha256.isEmpty, updatedMetadata["sha256"] == nil {
            updatedMetadata["sha256"] = sha256
        }
        if updatedMetadata != resolved.metadata {
            self.resolvedLink = ResolvedLink(
                providerID: resolved.providerID,
                originalURL: resolved.originalURL,
                normalizedURL: resolved.normalizedURL,
                resourceType: resolved.resourceType,
                name: resolved.name,
                size: resolved.size,
                metadata: updatedMetadata,
                availableActions: resolved.availableActions,
                payload: resolved.payload,
                mediaCollection: resolved.mediaCollection,
                mediaMetadata: resolved.mediaMetadata
            )
        } else {
            self.resolvedLink = resolved
        }
        if resource.isDirectory {
            yandexFolder = YandexFolderInfo(publicKey: publicKey, name: resource.name)
        }
        phase = .resolved
    }

    private func applyMedia(
        _ metadata: MediaMetadata,
        resolved: ResolvedLink,
        requestID: UUID,
        trace: MediaPerformanceTrace
    ) async throws {
        guard activeRequestID == requestID else { return }
        self.resolvedLink = resolved
        self.mediaMetadata = metadata
        self.mediaOptions = MediaDownloadOptions()
        // Keychain cookies читаются только по явному действию пользователя
        // (кнопка «Cookies…»), а не при каждом анализе ссылки.
        hasCookies = false
        cookieStatus = nil
        let selectionStart = trace.checkpoint()
        validateMediaOptions(changedFrom: nil)
        trace.record("card.prepare", since: selectionStart)
        phase = .resolved
        trace.record("card.ready")
        loadThumbnail(from: metadata.thumbnailURL, trace: trace)
    }

    private func fail(_ message: String, disposition: CloudLinkResolutionDisposition? = nil) {
        phase = .failed(message)
        errorMessage = message
        resolutionDisposition = disposition
        resolvedLink = nil
        yandexFolder = nil
        webPageLink = nil
        clearMediaState()
        clearTorrentState()
    }

    // MARK: - BitTorrent

    /// Запускает анализ в фоне: окно остаётся отзывчивым, отмена доступна.
    func startResolve() {
        torrentFetchTask?.cancel()
        torrentFetchTask = Task { [weak self] in
            await self?.resolveCurrentLink()
        }
    }

    func cancelTorrentFetch() {
        torrentFetchTask?.cancel()
        if phase == .resolving {
            phase = .idle
            torrentStatusText = nil
            errorMessage = nil
            clearTorrentState()
        }
    }

    func retryTorrentFetch() {
        startResolve()
    }

    /// Открывает локальный .torrent: разбор выполняется без сети и без
    /// запуска aria2. Исходный файл только читается.
    func loadTorrentFile(_ url: URL) {
        torrentFetchTask?.cancel()
        activeRequestID = UUID()
        let requestID = activeRequestID
        phase = .resolving
        torrentStatusText = L10n.t("Reading torrent file…")
        resolvedLink = nil
        yandexFolder = nil
        webPageLink = nil
        resolutionDisposition = nil
        errorMessage = nil
        clearMediaState()
        clearTorrentState()

        guard url.pathExtension.lowercased() == "torrent" else {
            fail(L10n.t("Select a file with the .torrent extension."))
            return
        }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            fail(L10n.t("Failed to read the torrent file."))
            return
        }
        guard data.count <= BencodeParser.maxBytes else {
            fail(L10n.f("Torrent file is larger than %lld MB.", BencodeParser.maxBytes / 1024 / 1024))
            return
        }

        do {
            let metadata = try TorrentMetadataParser.parse(
                data: data,
                sourceKind: .torrentFile,
                policy: torrentPolicy
            )
            guard activeRequestID == requestID else { return }
            applyTorrentMetadata(metadata, data: data)
        } catch {
            guard activeRequestID == requestID else { return }
            fail(error.localizedDescription)
        }
    }

    private func resolveMagnet(_ raw: String) async {
        let requestID = UUID()
        activeRequestID = requestID
        phase = .resolving
        errorMessage = nil
        resolvedLink = nil
        yandexFolder = nil
        webPageLink = nil
        clearMediaState()
        clearTorrentState()
        torrentStatusText = L10n.t("Fetching torrent metadata…")

        let trace = MediaPerformanceTrace(name: "torrent-analysis")
        lastTrace = trace
        defer {
            trace.record("viewModel.total")
            trace.logSummary()
        }

        do {
            let magnet = try TorrentMagnet.parse(raw, policy: torrentPolicy)
            guard activeRequestID == requestID else { return }
            let start = trace.checkpoint()
            let result = try await torrentService.fetch(magnet: magnet, timeout: 120)
            trace.record("torrent.metadata", since: start)
            guard activeRequestID == requestID else { return }
            var warnings = result.metadata.warnings + magnet.warnings
            if !magnet.trackers.isEmpty {
                warnings.append(L10n.t("Using trackers from the magnet link."))
            }
            let metadata = result.metadata
            applyTorrentMetadata(metadata, data: result.torrentData, extraWarnings: warnings)
        } catch is CancellationError {
            guard activeRequestID == requestID else { return }
            if phase == .resolving {
                phase = .idle
                torrentStatusText = nil
            }
        } catch {
            guard activeRequestID == requestID else { return }
            fail(error.localizedDescription)
        }
    }

    private func applyTorrentMetadata(
        _ metadata: TorrentMetadata,
        data: Data,
        extraWarnings: [String] = []
    ) {
        torrentMetadata = metadata
        torrentData = data
        torrentSelectedIndices = Set(metadata.files.map(\.index))
        torrentWarnings = Array(Set(metadata.warnings + extraWarnings)).sorted()
        torrentStatusText = nil
        phase = .resolved
    }

    var torrentTree: [TorrentTreeNode] {
        guard let torrentMetadata else { return [] }
        return TorrentTreeBuilder.build(metadata: torrentMetadata)
    }

    var torrentSelectedSize: Int64 {
        guard let torrentMetadata else { return 0 }
        let selected = torrentSelectedIndices
        return torrentMetadata.files.reduce(into: Int64(0)) { sum, file in
            guard selected.contains(file.index) else { return }
            let (value, overflow) = sum.addingReportingOverflow(file.length)
            sum = overflow ? Int64.max : value
        }
    }

    var torrentSelectedCount: Int { torrentSelectedIndices.count }

    func isTorrentFileSelected(_ index: Int) -> Bool {
        torrentSelectedIndices.contains(index)
    }

    func toggleTorrentFile(_ index: Int) {
        guard let metadata = torrentMetadata,
              metadata.file(at: index) != nil else { return }
        if torrentSelectedIndices.contains(index) {
            torrentSelectedIndices.remove(index)
        } else {
            torrentSelectedIndices.insert(index)
        }
    }

    func toggleTorrentNode(_ node: TorrentTreeNode) {
        let indices = node.fileIndices
        guard !indices.isEmpty else { return }
        let allSelected = indices.allSatisfy { torrentSelectedIndices.contains($0) }
        if allSelected {
            torrentSelectedIndices.subtract(indices)
        } else {
            torrentSelectedIndices.formUnion(indices)
        }
    }

    func selectAllTorrentFiles() {
        torrentSelectedIndices = Set(torrentMetadata?.files.map(\.index) ?? [])
    }

    func selectNoTorrentFiles() {
        torrentSelectedIndices = []
    }

    func nodeSelectionState(_ node: TorrentTreeNode) -> TorrentNodeSelection {
        let indices = node.fileIndices
        guard !indices.isEmpty else { return .none }
        let count = indices.filter { torrentSelectedIndices.contains($0) }.count
        if count == 0 { return .none }
        if count == indices.count { return .all }
        return .partial
    }

    /// Проверяет, есть ли в выбранной папке незавершённая сессия этого торрента
    /// или сторонний `.aria2` control-файл.
    func refreshExistingTorrentSession(using downloads: DownloadManager) {
        let updated: TorrentExistingSessionMatch?
        if let metadata = torrentMetadata {
            updated = downloads.findExistingTorrentSession(
                infoHash: metadata.infoHash,
                controlName: metadata.controlName,
                destinationDirectory: destinationDirectory
            )
        } else {
            updated = nil
        }
        if updated != existingTorrentSession {
            existingTorrentSession = updated
            confirmResumeExternalTorrentSession = false
        }
    }

    @discardableResult
    func addExtraTracker(_ raw: String, policy: TorrentNetworkPolicy = .appDefault) -> Bool {
        extraNetworkInputError = nil
        guard canAddExtraTorrentSources else {
            extraNetworkInputError = L10n.t("Extra trackers and web seeds cannot be added to a private torrent.")
            return false
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            extraNetworkInputError = L10n.t("Enter a tracker URL (http://, https://, or udp://).")
            return false
        }
        guard !trimmed.contains(","), !trimmed.contains("\r"), !trimmed.contains("\n"),
              let url = URL(string: trimmed),
              policy.validateTracker(url) else {
            extraNetworkInputError = L10n.t("Invalid or disallowed tracker URL. Use a public http://, https://, or udp://tracker:port address.")
            return false
        }
        guard !extraTrackers.contains(trimmed) else {
            extraNetworkInputError = L10n.t("This tracker has already been added.")
            return false
        }
        guard extraTrackers.count < 32 else {
            extraNetworkInputError = L10n.t("Maximum number of extra trackers reached.")
            return false
        }
        extraTrackers.append(trimmed)
        return true
    }

    @discardableResult
    func addExtraWebSeed(_ raw: String, policy: TorrentNetworkPolicy = .appDefault) -> Bool {
        extraNetworkInputError = nil
        guard canAddExtraTorrentSources else {
            extraNetworkInputError = L10n.t("Extra trackers and web seeds cannot be added to a private torrent.")
            return false
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            extraNetworkInputError = L10n.t("Enter a web seed URL (http:// or https://).")
            return false
        }
        guard !trimmed.contains("\r"), !trimmed.contains("\n"),
              let url = URL(string: trimmed),
              policy.validateWebSeed(url) else {
            extraNetworkInputError = L10n.t("Invalid or disallowed web seed URL. Use a public http:// or https:// address.")
            return false
        }
        guard !extraWebSeeds.contains(trimmed) else {
            extraNetworkInputError = L10n.t("This web seed has already been added.")
            return false
        }
        guard extraWebSeeds.count < 16 else {
            extraNetworkInputError = L10n.t("Maximum number of extra web seeds reached.")
            return false
        }
        extraWebSeeds.append(trimmed)
        return true
    }

    func removeExtraTracker(_ tracker: String) {
        extraTrackers.removeAll { $0 == tracker }
        extraNetworkInputError = nil
    }

    func removeExtraWebSeed(_ webSeed: String) {
        extraWebSeeds.removeAll { $0 == webSeed }
        extraNetworkInputError = nil
    }

    // MARK: - Медиапараметры

    var mediaQualityOptions: [MediaQualityOption] {
        mediaMetadata?.videoQualityOptions(options: mediaOptions) ?? []
    }

    var availableContainers: [MediaContainer] {
        guard let mediaMetadata else { return [] }
        return mediaOptions.availableContainers(for: mediaMetadata)
    }

    /// Токен выбора для Picker: Optional<Int> в SwiftUI иногда не совпадает
    /// с тегом nil и показывает пустое значение. Строковый токен надёжнее.
    var selectedQualityToken: String {
        mediaOptions.videoQualityHeight.map(String.init) ?? "best"
    }

    func selectQualityToken(_ token: String) {
        selectQuality(token == "best" ? nil : Int(token))
    }

    /// Выбор качества. Значения берутся только из реальных потоков.
    func selectQuality(_ height: Int?) {
        var updated = mediaOptions
        updated.videoQualityHeight = height
        mediaOptions = updated
    }

    func selectContainer(_ container: MediaContainer) {
        var updated = mediaOptions
        updated.container = container
        mediaOptions = updated
    }

    func selectAudioFormat(_ format: MediaAudioFormat) {
        var updated = mediaOptions
        updated.audioFormat = format
        mediaOptions = updated
    }

    func selectMP3Bitrate(_ bitrate: Int) {
        var updated = mediaOptions
        updated.mp3Bitrate = bitrate
        mediaOptions = updated
    }

    private func validateMediaOptions(changedFrom old: MediaDownloadOptions?) {
        guard let metadata = mediaMetadata else { return }
        var options = mediaOptions

        // Контейнер, недоступный для выбранного качества, заменяется на «Авто»
        // с явным сообщением. Качество при этом не снижается.
        if options.mode == .video,
           !availableContainers(for: options, metadata: metadata).contains(options.container) {
            let unavailable = options.container
            options.container = .auto
            mediaNotice = L10n.f("Container %@ is unavailable for the selected quality — switched to Auto.", unavailable.title)
            mediaOptions = options
            return
        }

        // Если выбранное разрешение исчезло (метаданные обновились) —
        // не подменяем его: показываем ошибку.
        if let height = options.videoQualityHeight,
           !metadata.videoFormats.contains(where: { $0.effectiveHeight == height }) {
            mediaSelection = nil
            mediaSelectionError = MediaError.qualityUnavailable(height).localizedDescription
            return
        }

        do {
            let selection = try MediaFormatSelector.select(metadata: metadata, options: options)
            mediaSelection = selection
            mediaSelectionError = nil
        } catch {
            mediaSelection = nil
            mediaSelectionError = error.localizedDescription
        }
        _ = old
    }

    private func availableContainers(
        for options: MediaDownloadOptions,
        metadata: MediaMetadata
    ) -> [MediaContainer] {
        options.availableContainers(for: metadata)
    }

    var mediaWarnings: [String] {
        mediaSelection?.warnings ?? []
    }

    var estimatedSizeText: String? {
        guard let selection = mediaSelection else { return nil }
        guard let size = selection.estimatedSize else {
            return selection.isLimitedMetadata ? L10n.t("Unknown") : nil
        }
        return (selection.sizeIsApproximate ? "≈ " : "") + FileSizeFormatter.string(for: size)
    }

    // MARK: - Обложка

    private func loadThumbnail(from url: URL?, trace: MediaPerformanceTrace?) {
        thumbnailTask?.cancel()
        thumbnailImage = nil
        guard let url else { return }

        let start = trace?.checkpoint()
        thumbnailTask = Task { [weak self] in
            let image = await Self.fetchThumbnail(url)
            guard !Task.isCancelled, let self else { return }
            self.thumbnailImage = image
            if let start {
                trace?.record("thumbnail.load", since: start)
                trace?.logSummary()
            }
        }
    }

    /// Обложка загружается независимо: карточка с метаданными появляется
    /// раньше и не ждёт сетевого запроса изображения.
    static func fetchThumbnail(_ url: URL) async -> NSImage? {
        guard MediaURLPolicy.isPublicHTTPS(url) else { return nil }
        guard (try? await MediaURLPolicy.validatePublicHTTPS(url)) != nil else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("DownDone/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              data.count <= 5 * 1024 * 1024,
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.mimeType?.hasPrefix("image/") == true else {
            return nil
        }
        return NSImage(data: data)
    }

    // MARK: - Cookies (опционально, только по действию пользователя)

    /// Читает состояние cookies из Keychain только по действию пользователя.
    func refreshCookieState() {
        guard let platform = mediaMetadata?.platform else { return }
        hasCookies = cookieStore.hasCookies(for: platform)
        cookieStatus = hasCookies
            ? L10n.f("Cookies for %@ are saved in Keychain.", platform.title)
            : L10n.f("Cookies for %@ are not saved.", platform.title)
    }

    func importCookies(from url: URL) {
        guard let platform = mediaMetadata?.platform else { return }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= MediaCookieStore.maxBytes else {
                throw MediaError.cookiesInvalid(L10n.f("file is larger than %lld KB.", MediaCookieStore.maxBytes / 1024))
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw MediaError.cookiesInvalid(L10n.t("file is not UTF-8 text."))
            }
            try cookieStore.save(cookies: text, for: platform)
            hasCookies = true
            cookieStatus = L10n.f("Cookies for %@ saved in Keychain (for this platform only).", platform.title)
        } catch {
            cookieStatus = error.localizedDescription
        }
    }

    func removeCookies() {
        guard let platform = mediaMetadata?.platform else { return }
        do {
            try cookieStore.delete(for: platform)
            hasCookies = false
            cookieStatus = L10n.f("Cookies for %@ removed.", platform.title)
        } catch {
            cookieStatus = error.localizedDescription
        }
    }

    // MARK: - Подтверждение загрузки

    /// Создаёт задания только по нажатию «Скачать».
    /// Пустой массив = создавать нечего (кнопка неактивна).
    func buildDownloadRequests() -> [DownloadRequest] {
        guard phase == .resolved else { return [] }

        if let torrent = torrentMetadata {
            guard !torrentSelectedIndices.isEmpty else { return [] }
            let selected = torrentSelectedIndices.sorted()
            let isExternalResume: Bool
            if case .externalControlFile = existingTorrentSession,
               confirmResumeExternalTorrentSession {
                isExternalResume = true
            } else {
                isExternalResume = false
            }

            let (plan, jobName): (TorrentOutputPlan, String)
            if isExternalResume {
                plan = directTorrentPlan(for: torrent)
                jobName = plan.rootName
            } else {
                (plan, jobName) = uniqueTorrentPlan(for: torrent)
            }
            let selectedSize = torrent.files.reduce(into: Int64(0)) { sum, file in
                guard torrentSelectedIndices.contains(file.index) else { return }
                let (value, overflow) = sum.addingReportingOverflow(file.length)
                sum = overflow ? Int64.max : value
            }
            let info = TorrentJobInfo(
                metadata: torrent,
                selectedIndices: selected,
                output: plan
            )
            var safeMetadata: [String: String] = [
                "torrentName": jobName,
                "infoHash": torrent.infoHash,
                "torrentSource": torrent.sourceKind.rawValue,
                "selectedFiles": String(selected.count),
                "selectedBytes": String(selectedSize)
            ]
            if torrent.isPrivate {
                safeMetadata["private"] = "true"
            }
            if isExternalResume {
                safeMetadata["torrentResume"] = "true"
            }
            let destination = destinationDirectory.appendingPathComponent(
                plan.rootName,
                isDirectory: plan.isDirectory
            )
            return [
                DownloadRequest(
                    accountID: "torrent",
                    remoteName: "",
                    publicKey: nil,
                    providerID: .torrent,
                    engineID: .torrent,
                    resourceType: .torrent,
                    sourcePath: torrent.sanitizedMagnet ?? "torrent:\(torrent.infoHash)",
                    name: jobName,
                    isDirectory: plan.isDirectory,
                    expectedSize: selectedSize,
                    destinationURL: destination,
                    allowOverwrite: isExternalResume,
                    metadata: safeMetadata,
                    torrent: info,
                    torrentData: torrentData,
                    torrentNetworkOverrides: currentTorrentNetworkOverrides
                )
            ]
        }

        if let collection = mediaCollection {
            return collection.items.compactMap { item in
                guard selectedMediaIDs.contains(item.id), let platform = MediaPlatform.detect(from: item.pageURL) else { return nil }
                let base = MediaFileNaming.safeBaseName(item.title)
                let destination = MediaFileNaming.uniqueDestination(baseName: base, extension: item.photoIndex == nil ? "mp4" : "jpg",
                                                                   in: destinationDirectory, usedNames: &usedNames)
                var options = YTDLPDownloadEngine.metadataDictionary(options: MediaDownloadOptions())
                options["mediaCollectionEntry"] = "true"
                options["mediaTransferID"] = UUID().uuidString
                options["platform"] = platform.rawValue
                options["platformName"] = platform.title
                if let i = item.photoIndex { options["mediaPhotoIndex"] = String(i) }
                return DownloadRequest(accountID: "media", remoteName: "", publicKey: nil, providerID: .media, engineID: .ytdlp,
                                       resourceType: item.photoIndex == nil ? .video : .file, sourcePath: item.pageURL.absoluteString,
                                       name: base, isDirectory: false, expectedSize: nil, destinationURL: destination,
                                       allowOverwrite: false, metadata: options)
            }
        }

        if let metadata = mediaMetadata {
            guard let selection = mediaSelection, mediaSelectionError == nil else { return [] }
            let base = MediaFileNaming.safeBaseName(metadata.title)
            let destination = MediaFileNaming.uniqueDestination(
                baseName: base,
                extension: selection.expectedExtension,
                in: destinationDirectory,
                options: mediaOptions,
                usedNames: &usedNames
            )
            var safeMetadata = YTDLPDownloadEngine.metadataDictionary(options: mediaOptions)
            safeMetadata["mediaTransferID"] = UUID().uuidString
            if metadata.isLive { safeMetadata["mediaLiveMinutes"] = String(mediaOptions.boundedLiveMinutes) }
            safeMetadata["platform"] = metadata.platform.rawValue
            safeMetadata["platformName"] = metadata.platform.title
            if let duration = metadata.duration {
                safeMetadata["duration"] = String(Int(duration.rounded()))
            }
            if let author = metadata.author {
                safeMetadata["author"] = author
            }
            if let height = selection.videoFormat?.effectiveHeight {
                safeMetadata["height"] = String(height)
            }

            return [
                DownloadRequest(
                    accountID: "media",
                    remoteName: "",
                    publicKey: nil,
                    providerID: .media,
                    engineID: .ytdlp,
                    resourceType: .video,
                    sourcePath: metadata.webpageURL.absoluteString,
                    name: base,
                    isDirectory: false,
                    expectedSize: metadata.isLive ? nil : selection.estimatedSize,
                    destinationURL: destination,
                    allowOverwrite: false,
                    metadata: safeMetadata
                )
            ]
        }

        if let folder = yandexFolder {
            let destination = destinationDirectory.appendingPathComponent(
                PublicURLPolicy.uniqueLocalName(folder.name, usedNames: &usedNames),
                isDirectory: true
            )
            return [
                DownloadRequest(
                    accountID: "public",
                    remoteName: "",
                    publicKey: folder.publicKey,
                    providerID: .yandexDisk,
                    engineID: .publicHTTP,
                    resourceType: .folder,
                    sourcePath: "/",
                    name: folder.name,
                    isDirectory: true,
                    expectedSize: nil,
                    destinationURL: destination,
                    allowOverwrite: false
                )
            ]
        }

        guard let link = resolvedLink, link.resourceType == .file else { return [] }

        let providerID = link.providerID
        if providerID == .p2pShare {
            let prefix = link.metadata["p2pSessionPrefix"] ?? "share"
            let label = L10n.f("Direct transfer (%@)", prefix)
            let destination = destinationDirectory.appendingPathComponent(label, isDirectory: false)
            return [
                DownloadRequest(
                    accountID: "p2p",
                    remoteName: "",
                    publicKey: nil,
                    providerID: .p2pShare,
                    engineID: .p2pShare,
                    resourceType: .file,
                    sourcePath: link.normalizedURL.absoluteString,
                    name: link.name,
                    isDirectory: false,
                    expectedSize: nil,
                    destinationURL: destination,
                    allowOverwrite: false,
                    metadata: link.metadata,
                    transientSourceURL: link.originalURL
                )
            ]
        }

        let isHTTP = providerID == .http
        let isCloudPublic = [ProviderID.googleDrive, .dropbox, .oneDrive].contains(providerID)
        let isYandexPublic = providerID == .yandexDisk

        let localName = PublicURLPolicy.uniqueLocalName(link.name, usedNames: &usedNames)
        let destination = destinationDirectory.appendingPathComponent(localName, isDirectory: false)
        let publicKey = isYandexPublic
            ? (link.payload["publicKey"] ?? link.normalizedURL.absoluteString)
            : nil
        let sourcePath = isYandexPublic ? "/" : link.normalizedURL.absoluteString

        return [
            DownloadRequest(
                accountID: isHTTP ? "http" : "public",
                remoteName: "",
                publicKey: publicKey,
                providerID: providerID,
                engineID: isHTTP ? .aria2 : (isCloudPublic ? .cloudPublic : .publicHTTP),
                resourceType: .file,
                sourcePath: sourcePath,
                name: link.name,
                isDirectory: false,
                expectedSize: link.size,
                destinationURL: destination,
                allowOverwrite: false,
                metadata: link.metadata
            )
        ]
    }
    private func directTorrentPlan(for metadata: TorrentMetadata) -> TorrentOutputPlan {
        let rawFiles = metadata.files.map { file in
            (components: file.pathComponents, length: file.length)
        }
        if let made = try? TorrentPathPolicy.makePlan(
            torrentName: metadata.name,
            controlName: metadata.controlName,
            rawFiles: rawFiles,
            isMultiFile: metadata.isMultiFile
        ) {
            return made.plan
        }
        return TorrentOutputPlan(
            rootName: metadata.name,
            controlName: metadata.controlName,
            isDirectory: metadata.isMultiFile,
            relativePaths: [:],
            warnings: []
        )
    }

    private func uniqueTorrentPlan(for metadata: TorrentMetadata) -> (TorrentOutputPlan, String) {
        let rawFiles = metadata.files.map { file in
            (components: file.pathComponents, length: file.length)
        }
        var name = metadata.name
        var plan: TorrentOutputPlan
        var attempt = 2
        while true {
            let made = try? TorrentPathPolicy.makePlan(
                torrentName: name,
                controlName: metadata.controlName,
                rawFiles: rawFiles,
                isMultiFile: metadata.isMultiFile
            )
            guard let made else {
                // Метаданные уже проверены; сюда попадаем только при
                // невозможном состоянии. Возвращаем детерминированный план.
                return (
                    TorrentOutputPlan(
                        rootName: name,
                        controlName: metadata.controlName,
                        isDirectory: metadata.isMultiFile,
                        relativePaths: [:],
                        warnings: []
                    ),
                    name
                )
            }
            plan = made.plan
            let root = made.metadataName
            let key = root.lowercased()
            let destination = destinationDirectory.appendingPathComponent(root, isDirectory: metadata.isMultiFile)
            let control = destinationDirectory.appendingPathComponent(
                "\(metadata.controlName).aria2",
                isDirectory: false
            )
            _ = control
            let occupied = usedNames.contains(key)
                || FileManager.default.fileExists(atPath: destination.path)
            if !occupied, !root.isEmpty {
                usedNames.insert(key)
                return (plan, root)
            }
            name = TorrentPathPolicy.disambiguate(root, suffix: attempt)
            attempt += 1
        }
    }
}

enum TorrentNodeSelection: Equatable {
    case none
    case partial
    case all
}

/// Минимальный протокол хранилища cookies: упрощает подмену в verify-9a.
protocol MediaCookieStoreProtocol: Sendable {
    func hasCookies(for platform: MediaPlatform) -> Bool
    func save(cookies: String, for platform: MediaPlatform) throws
    func delete(for platform: MediaPlatform) throws
}

extension MediaCookieStore: MediaCookieStoreProtocol {}
