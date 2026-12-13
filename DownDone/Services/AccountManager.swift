import Combine
import Foundation

@MainActor
final class AccountManager: ObservableObject {
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var appAccounts: [AppAccountRecord] = []
    /// Активные состояния exponential backoff после неудачных preflight-попыток (B-3).
    @Published private(set) var preflightBackoffStates: [UUID: CloudPreflightBackoffState] = [:]

    var executableURL: URL?

    private var rcloneRemotes: [RemoteConnection] = []
    // Платформенная абстракция SecretStore: macOS — KeychainStore,
    // будущая Windows-версия — Credential Manager / DPAPI.
    private let credentialStore: any SecretStore
    private let metadataStore: AppAccountStore
    /// Координатор OAuth-credentials облачных подключений (этапы 7A.1/7A.2):
    /// generations + версии + single-flight preflight refresh через
    /// реальный лёгкий rclone-процесс (`rclone about`).
    private let cloudCredentials: CloudCredentialCoordinator
    /// Ленивый кеш токенов Яндекс-аккаунтов: после первого чтения операции
    /// и переключение разделов не обращаются к Keychain повторно
    /// (этап 8.1: меньше обращений — меньше поводов для системных запросов).
    private var yandexTokenCache: [UUID: String] = [:]
    /// Защита от повторной миграции Keychain в одном запуске.
    private var hasMigratedKeychain = false
    private let migrationGate = KeychainMigrationGate(defaults: .standard)
    /// Диагностика неполной миграции Keychain (этап 8.1). Показывается в
    /// настройках; токены и секреты в сообщение не попадают.
    @Published private(set) var keychainMigrationWarning: String?

    init(
        credentialStore: any SecretStore = KeychainStore(),
        metadataStore: AppAccountStore = AppAccountStore(),
        cleanupRuntimeConfigs: Bool = true
    ) {
        self.credentialStore = credentialStore
        self.metadataStore = metadataStore

        // Preflight-провайдер: лёгкий одноразовый rclone-процесс; rclone
        // выполняет OAuth-refresh перед `about` и перезаписывает токен
        // во временном конфиге. Ссылка на менеджер — слабая через box,
        // присваивается после инициализации всех полей.
        let box = WeakManagerBox()
        let refreshProvider: CloudCredentialCoordinator.RefreshProvider = { appAccountID, credentials in
            guard let manager = box.manager() else {
                return .failed(.network)
            }
            return await manager.performPreflightRefresh(
                appAccountID: appAccountID,
                credentials: credentials
            )
        }
        let onBackoffStateChanged: @Sendable (UUID, CloudPreflightBackoffState?) -> Void = { appAccountID, state in
            Task { @MainActor in
                guard let manager = box.manager() else { return }
                manager.applyBackoffStateChange(appAccountID: appAccountID, state: state)
            }
        }
        self.cloudCredentials = CloudCredentialCoordinator(
            store: credentialStore,
            refreshProvider: refreshProvider,
            onBackoffStateChanged: onBackoffStateChanged
        )
        self.appAccounts = metadataStore.load()
        rebuildAccounts()

        if cleanupRuntimeConfigs {
            RcloneRuntimeSession.prepare()
        }

        box.set(self)

        // Этап 8.1: миграция Keychain запускается не здесь, а из AppModel.start()
        // в реальном .app-процессе — тестовые CLI-бинарники не должны читать
        // реальный пользовательский Keychain (это вызывало бы системный диалог).
    }

    /// Одноразовая миграция Keychain: выполняется при старте приложения
    /// (AppModel.start) вне MainActor, чтобы возможный системный запрос
    /// разрешения не замораживал интерфейс. При успехе дальше используется
    /// только новый сервис; старые записи остаются резервом. Ошибки не
    /// удаляют данные и показываются в настройках.
    func migrateLegacyKeychainIfNeeded() async {
        guard !hasMigratedKeychain else { return }
        hasMigratedKeychain = true

        // Только реальный .app-процесс: harness-инструменты (CLI) не должны
        // провоцировать системные запросы к пользовательскому Keychain.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        guard let migrator = credentialStore as? any CredentialMigrating else { return }
        guard migrationGate.shouldAttempt() else { return }

        let records = appAccounts
        let outcomes: [(displayName: String, result: KeychainMigrationResult)] =
            await Task.detached(priority: .utility) {
                records.map { record in
                    (record.displayName, migrator.migrateLegacyTokenIfNeeded(for: record.id))
                }
            }.value

        var failures: [String] = []
        for outcome in outcomes {
            if case .failed(let details) = outcome.result {
                failures.append(L10n.f("“%@”: %@", outcome.displayName, details))
            }
        }

        if !failures.isEmpty {
            keychainMigrationWarning = L10n.f(
                "Some saved connections could not be migrated to the new Keychain. %@ Old entries are preserved; connections continue to work.",
                failures.joined(separator: " ")
            )
        } else {
            // Все записи либо уже были в новом сервисе, либо успешно
            // перенесены. Повторно legacy-сервис не читаем.
            migrationGate.markCompleted()
        }
    }

    /// Preflight refresh: единственный rclone-процесс, который может
    /// обновить токен прямо сейчас. Выполняется с временным конфигом,
    /// собранным из переданного снимка. Классифицирует отказы rclone
    /// (сеть/timeout/лимит/invalid_grant) для понятных сообщений.
    private func performPreflightRefresh(
        appAccountID: UUID,
        credentials: CloudAccountCredentials
    ) async -> PreflightOutcome {
        guard let executableURL else {
            return .failed(.network)
        }
        guard let account = account(forID: "app:\(appAccountID.uuidString)"),
              let profile = CloudProviderProfile.all.first(where: {
                  $0.providerID == account.providerID
              }) else {
            return .failed(.network)
        }

        var options = credentials.options
        if let clientID = credentials.clientID, !clientID.isEmpty {
            options["client_id"] = clientID
        }
        if let clientSecret = credentials.clientSecret, !clientSecret.isEmpty {
            options["client_secret"] = clientSecret
        }

        let config = RcloneRemoteConfig(
            providerID: account.providerID,
            remoteName: account.remoteName,
            backendType: profile.backendType,
            tokenJSON: credentials.tokenJSON,
            options: options
        )

        let collected = RefreshTokenCollector()
        let service = RcloneService(
            executableURL: executableURL,
            configMode: .remote(config, tokenSynchronizer: { token in
                collected.record(token)
            })
        )
        do {
            try await service.probeOAuth(
                remote: RemoteConnection(name: account.remoteName, type: profile.backendType)
            )
        } catch is CancellationError {
            return .failed(.timeout)
        } catch let error as RcloneError {
            return .failed(Self.classifyPreflightFailure(error))
        } catch {
            return .failed(.network)
        }

        guard let latest = collected.latest else {
            // rclone не обновлял токен: считает его действующим
            // (окно обновления rclone уже меньшего масштаба, чем наш margin).
            return .unchanged
        }
        return .refreshed(latest)
    }

    /// Классификация ошибок rclone для fail-closed сообщений.
    /// Тексты сверены с выводом oauthutil rclone 1.76.0
    /// («couldn't fetch token: …», «invalid_grant», «context deadline
    /// exceeded», 429/rate limit, сетевые диагнозы Go).
    static func classifyPreflightFailure(_ error: RcloneError) -> PreflightFailure {
        switch error {
        case .timedOut:
            return .timeout
        case .notFound, .launchFailed:
            return .network
        case .commandFailed(let rawMessage, _):
            let text = rawMessage.lowercased()
            if text.contains("invalid_grant")
                || text.contains("invalid refresh")
                || text.contains("token expired")
                || text.contains("unauthorized_client")
                || text.contains("config reconnect") {
                return .invalidGrant
            }
            if text.contains("429")
                || text.contains("rate limit")
                || text.contains("ratelimit")
                || text.contains("too many requests") {
                return .rateLimit
            }
            if text.contains("timed out")
                || text.contains("timeout")
                || text.contains("context deadline exceeded") {
                return .timeout
            }
            if text.contains("dial tcp")
                || text.contains("no such host")
                || text.contains("connection refused")
                || text.contains("connection reset")
                || text.contains("network is unreachable")
                || text.contains("client disconnected") {
                return .network
            }
            // Неизвестная ошибка rclone: честно относим к временным,
            // сообщение предлагают повторить попытку.
            return .network
        case .invalidOutput, .noYandexRemotes, .cancelled:
            return .network
        }
    }

    func updateExecutableURL(_ url: URL?) {
        executableURL = url
    }

    func updateRcloneRemotes(_ remotes: [RemoteConnection]) {
        rcloneRemotes = remotes
        rebuildAccounts()
    }

    func account(forID id: String) -> Account? {
        accounts.first { $0.id == id }
    }

    var storageConnections: [StorageConnection] {
        accounts.map { StorageConnection(account: $0) }
    }

    func storageConnection(forID id: UUID) -> StorageConnection? {
        storageConnections.first { $0.id == id }
    }

    func storageConnection(forAccount account: Account) -> StorageConnection {
        StorageConnection(account: account)
    }

    func account(for connection: StorageConnection) -> Account? {
        account(forID: connection.configurationIdentifier)
    }

    /// Возвращает сохранённые Client ID / Client Secret облачного аккаунта
    /// для предзаполнения формы переподключения (без повторного ручного ввода).
    func existingClientCredentials(for account: Account) async -> (clientID: String, clientSecret: String)? {
        guard account.source == .oauthToken,
              let appID = account.appAccountID,
              CloudProviderProfile.all.contains(where: { $0.providerID == account.providerID }) else {
            return nil
        }

        let credentials: CloudAccountCredentials?
        if let cached = await cloudCredentials.currentCredentials(appAccountID: appID) {
            credentials = cached
        } else {
            let store = credentialStore
            let serialized = await Task.detached(priority: .userInitiated) {
                try? store.readToken(for: appID)
            }.value
            credentials = serialized.flatMap { try? CloudAccountCredentials.deserialize(from: $0) }
        }

        guard let clientID = credentials?.clientID, !clientID.isEmpty,
              let clientSecret = credentials?.clientSecret, !clientSecret.isEmpty else {
            return nil
        }
        return (clientID, clientSecret)
    }

    /// Whether the saved authorization for this account can write to the
    /// cloud. Derived from stored options, so a token connected with an old
    /// read-only scope still reports `requiresReconnect` after an app update.
    func uploadAuthorizationState(for account: Account) async -> CloudUploadAuthorizationState {
        if account.source == .localFolder || account.source == .rcloneConfig {
            return .available
        }
        guard let appID = account.appAccountID else { return .unknown }
        guard CloudProviderProfile.all.contains(where: { $0.providerID == account.providerID })
                || account.providerID == .yandexDisk else {
            return .unsupported
        }
        if account.providerID == .yandexDisk {
            return .available
        }

        let credentials: CloudAccountCredentials?
        if let cached = await cloudCredentials.currentCredentials(appAccountID: appID) {
            credentials = cached
        } else {
            let store = credentialStore
            let serialized = await Task.detached(priority: .userInitiated) {
                try? store.readToken(for: appID)
            }.value
            credentials = serialized.flatMap { try? CloudAccountCredentials.deserialize(from: $0) }
        }
        guard let credentials else { return .requiresReconnect }
        return CloudUploadCapability.state(
            providerID: account.providerID,
            options: credentials.options
        )
    }

    func uploadAuthorizationState(forAccountID id: String) async -> CloudUploadAuthorizationState {
        guard let account = account(forID: id) else { return .unsupported }
        return await uploadAuthorizationState(for: account)
    }

    /// Возвращает активное состояние exponential backoff для аккаунта (nil, если окно истекло).
    func preflightBackoff(for account: Account, now: Date = Date()) -> CloudPreflightBackoffState? {
        guard let appID = account.appAccountID,
              let state = preflightBackoffStates[appID],
              state.isActive(at: now) else {
            return nil
        }
        return state
    }

    /// Возвращает активное состояние exponential backoff по ID аккаунта (nil, если окно истекло).
    func preflightBackoff(forAccountID id: String, now: Date = Date()) -> CloudPreflightBackoffState? {
        guard let account = account(forID: id) else { return nil }
        return preflightBackoff(for: account, now: now)
    }

    private func applyBackoffStateChange(appAccountID: UUID, state: CloudPreflightBackoffState?) {
        if let state {
            if preflightBackoffStates[appAccountID] != state {
                preflightBackoffStates[appAccountID] = state
            }
        } else if preflightBackoffStates[appAccountID] != nil {
            preflightBackoffStates.removeValue(forKey: appAccountID)
        }
    }

    /// Асинхронно получает сервис. Чтение Keychain выполняется вне MainActor,
    /// чтобы системный запрос доступа не блокировал отрисовку интерфейса.
    func serviceAsync(forAccountID id: String) async throws -> RcloneService {
        try await serviceWithLeaseAsync(forAccountID: id, forceRefreshIfVersion: nil).service
    }

    /// Extracts only the current OAuth `access_token` for direct read-only provider
    /// thumbnail API requests. Never logs tokens or stores them in preview cache.
    func oauthAccessToken(forAccountID id: String) async -> (token: String, providerID: ProviderID)? {
        guard let account = account(forID: id),
              account.source == .oauthToken,
              let appID = account.appAccountID else {
            return nil
        }

        if CloudProviderProfile.all.contains(where: { $0.providerID == account.providerID }) {
            let serialized: String?
            if let cached = await cloudCredentials.currentCredentials(appAccountID: appID) {
                serialized = try? cached.serialized()
            } else {
                let store = credentialStore
                serialized = await Task.detached(priority: .userInitiated) {
                    try? store.readToken(for: appID)
                }.value
            }
            guard let serialized,
                  let credentials = try? CloudAccountCredentials.deserialize(from: serialized),
                  let lease = try? await cloudCredentials.beginOperation(
                      appAccountID: appID,
                      initial: credentials,
                      forceRefreshIfVersion: nil
                  ),
                  let accessToken = Self.extractAccessToken(fromTokenJSON: lease.credentials.tokenJSON) else {
                return nil
            }
            return (accessToken, account.providerID)
        }

        if account.providerID == .yandexDisk {
            let rawToken: String?
            if let cached = yandexTokenCache[appID] {
                rawToken = cached
            } else {
                let store = credentialStore
                rawToken = await Task.detached(priority: .userInitiated) {
                    try? store.readToken(for: appID)
                }.value
                if let rawToken {
                    yandexTokenCache[appID] = rawToken
                }
            }
            guard let rawToken,
                  let accessToken = Self.extractAccessToken(fromTokenJSON: rawToken) else {
                return nil
            }
            return (accessToken, .yandexDisk)
        }

        return nil
    }

    private static func extractAccessToken(fromTokenJSON tokenJSON: String) -> String? {
        guard let data = tokenJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["access_token"] as? String else {
            return nil
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Асинхронно получает сервис и версию OAuth lease (для облачных провайдеров).
    /// Передача `forceRefreshIfVersion` при повторе после auth-ошибки заставляет
    /// координатор выполнить принудительный single-flight preflight, если версия
    /// токена ещё не обновилась другим процессом (B-1).
    func serviceWithLeaseAsync(
        forAccountID id: String,
        forceRefreshIfVersion: UInt64? = nil
    ) async throws -> (service: RcloneService, leaseVersion: UInt64?) {
        guard let executableURL else {
            throw AccountError.rcloneUnavailable
        }
        guard let account = account(forID: id) else {
            throw AccountError.accountNotFound
        }

        switch account.source {
        case .localFolder:
            throw AccountError.accountNotFound
        case .rcloneConfig:
            return (RcloneService(executableURL: executableURL), nil)

        case .oauthToken:
            guard let appID = account.appAccountID else {
                throw AccountError.accountNotFound
            }

            if let profile = CloudProviderProfile.all.first(where: { $0.providerID == account.providerID }) {
                let result = try await cloudService(
                    account: account,
                    appID: appID,
                    profile: profile,
                    executableURL: executableURL,
                    forceRefreshIfVersion: forceRefreshIfVersion
                )
                return (result.service, result.leaseVersion)
            }

            let store = credentialStore
            let token: String?
            if let cached = yandexTokenCache[appID] {
                token = cached
            } else {
                do {
                    token = try await Task.detached(priority: .userInitiated) {
                        try store.readToken(for: appID)
                    }.value
                } catch {
                    throw AccountError.credentialStore(error.localizedDescription)
                }
                if let token {
                    yandexTokenCache[appID] = token
                }
            }

            guard let token, !token.isEmpty else {
                throw AccountError.tokenMissing
            }
            return (
                RcloneService(
                    executableURL: executableURL,
                    configMode: .temporary(remoteName: account.remoteName, token: token)
                ),
                nil
            )
        }
    }

    /// Сервис для облачных провайдеров (этап 7A + B-1/B-2): временный конфиг
    /// из RcloneRemoteConfig + периодическая и финальная синхронизация
    /// refresh-токенов в Keychain через checkpointOperation.
    private func cloudService(
        account: Account,
        appID: UUID,
        profile: CloudProviderProfile,
        executableURL: URL,
        forceRefreshIfVersion: UInt64? = nil
    ) async throws -> (service: RcloneService, leaseVersion: UInt64) {
        // Этап 8.1: сначала состояние координатора — если credentials уже
        // загружены в этом запуске, Keychain повторно не читается.
        let serialized: String?
        if let cached = await cloudCredentials.currentCredentials(appAccountID: appID) {
            serialized = (try? cached.serialized()) ?? nil
        } else {
            let store = credentialStore
            do {
                serialized = try await Task.detached(priority: .userInitiated) {
                    try store.readToken(for: appID)
                }.value
            } catch {
                throw AccountError.credentialStore(error.localizedDescription)
            }
        }

        guard let serialized, !serialized.isEmpty else {
            throw AccountError.tokenMissing
        }

        let credentials: CloudAccountCredentials
        do {
            credentials = try CloudAccountCredentials.deserialize(from: serialized)
        } catch {
            throw AccountError.invalidToken
        }

        // Координатор выдаёт свежий снимок и поколение; commit обновления
        // токена будет принят только если за время операции не произошло
        // переподключения/удаления этого подключения. Fail-closed:
        // истёкший токен не выдаётся — пробрасываем понятную ошибку.
        let lease = try await cloudCredentials.beginOperation(
            appAccountID: appID,
            initial: credentials,
            forceRefreshIfVersion: forceRefreshIfVersion
        )

        var options = lease.credentials.options
        if let clientID = lease.credentials.clientID, !clientID.isEmpty {
            options["client_id"] = clientID
        }
        if let clientSecret = lease.credentials.clientSecret, !clientSecret.isEmpty {
            options["client_secret"] = clientSecret
        }

        let config = RcloneRemoteConfig(
            providerID: profile.providerID,
            remoteName: account.remoteName,
            backendType: profile.backendType,
            tokenJSON: lease.credentials.tokenJSON,
            options: options
        )

        // Синхронизация refresh-токенов (B-2): поддерживает как периодические
        // in-flight checkpoint'ы во время длительных загрузок, так и финальный commit.
        let coordinator = cloudCredentials
        let leaseBox = LeaseBox(lease)
        let synchronizer: @Sendable (String) async -> Void = { updatedToken in
            let currentLease = leaseBox.get()
            if let updatedLease = await coordinator.checkpointOperation(
                currentLease,
                refreshedToken: updatedToken
            ) {
                leaseBox.set(updatedLease)
            }
        }

        let service = RcloneService(
            executableURL: executableURL,
            configMode: .remote(config, tokenSynchronizer: synchronizer)
        )
        return (service, lease.version)
    }

    func check(_ account: Account) async throws {
        if account.source == .localFolder {
            guard let folder = account.folderURL else { throw AccountError.accountNotFound }
            try await Task.detached { _ = try ICloudFolder.entries(in: ICloudFolder.root(folder)) }.value
            return
        }
        let backendType = CloudProviderProfile.all
            .first(where: { $0.providerID == account.providerID })?.backendType ?? "yandex"
        let remote = RemoteConnection(name: account.remoteName, type: backendType)

        let first = try await serviceWithLeaseAsync(forAccountID: account.id)
        do {
            try await first.service.checkConnection(remote: remote)
        } catch let error as RcloneError
            where error.isAuthorizationFailure && first.leaseVersion != nil && !Task.isCancelled {
            let retry = try await serviceWithLeaseAsync(
                forAccountID: account.id,
                forceRefreshIfVersion: first.leaseVersion
            )
            try await retry.service.checkConnection(remote: remote)
        }
    }

    /// Проверяет введённый токен через одноразовую защищённую конфигурацию.
    /// Токен не сохраняется.
    func validateToken(_ token: String) async throws {
        guard let executableURL else {
            throw AccountError.rcloneUnavailable
        }

        let remoteName = "YD_TokenCheck_\(UUID().uuidString.prefix(8))"
        let service = RcloneService(
            executableURL: executableURL,
            configMode: .temporary(remoteName: remoteName, token: token)
        )
        try await service.checkConnection(
            remote: RemoteConnection(name: remoteName, type: "yandex")
        )
    }

    @discardableResult
    func addAccount(displayName: String, token: String) throws -> Account {
        try addYandexAccount(displayName: displayName, token: token)
    }

    func addICloudFolder(_ folder: URL) throws -> Account {
        let root = try ICloudFolder.root(folder, resolveSymlinks: true)
        let connected = appAccounts.filter { $0.providerID == .iCloudDrive }
        if let existing = connected.first(where: { $0.folderPath == root.path }) {
            return Account(record: existing)
        }
        let title = ProviderRegistry.iCloudDriveProvider.displayName
        let record = AppAccountRecord(
            id: UUID(),
            displayName: connected.isEmpty ? title : "\(title) · \(root.lastPathComponent)",
            remoteName: "",
            createdAt: Date(),
            providerID: .iCloudDrive,
            folderPath: root.path
        )
        let updated = appAccounts + [record]
        try metadataStore.save(updated)
        appAccounts = updated
        rebuildAccounts()
        return Account(record: record)
    }

    // MARK: - Облачные провайдеры (этап 7A)

    /// Проверяет учётные данные облачного провайдера одноразовым конфигом.
    /// Использует минимальную операцию чтения корня (lsjson).
    func validateCloudCredentials(
        providerID: ProviderID,
        credentials: CloudAccountCredentials
    ) async throws {
        guard let executableURL else {
            throw AccountError.rcloneUnavailable
        }
        guard let profile = CloudProviderProfile.all.first(where: { $0.providerID == providerID }) else {
            throw AccountError.accountNotFound
        }

        let remoteName = "DD_Check_\(UUID().uuidString.prefix(8))"
        var options = credentials.options
        if let clientID = credentials.clientID, !clientID.isEmpty {
            options["client_id"] = clientID
        }
        if let clientSecret = credentials.clientSecret, !clientSecret.isEmpty {
            options["client_secret"] = clientSecret
        }

        let config = RcloneRemoteConfig(
            providerID: providerID,
            remoteName: remoteName,
            backendType: profile.backendType,
            tokenJSON: credentials.tokenJSON,
            options: options
        )
        let service = RcloneService(
            executableURL: executableURL,
            configMode: .remote(config, tokenSynchronizer: nil)
        )
        try await service.listDirectory(
            remote: RemoteConnection(name: remoteName, type: profile.backendType),
            path: ""
        )
    }

    /// Добавляет подключённый облачный аккаунт. Токен уже получен
    /// CloudOAuthService и здесь не логируется и не отображается.
    @discardableResult
    func addCloudAccount(
        providerID: ProviderID,
        displayName: String,
        credentials: CloudAccountCredentials
    ) throws -> Account {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw AccountError.invalidName
        }
        guard let profile = CloudProviderProfile.all.first(where: { $0.providerID == providerID }) else {
            throw AccountError.accountNotFound
        }
        if profile.requiresClientCredentials {
            guard let clientID = credentials.clientID, !clientID.isEmpty,
                  let clientSecret = credentials.clientSecret, !clientSecret.isEmpty else {
                throw AccountError.clientCredentialsMissing(profile.displayName)
            }
        }

        let serializedCredentials: String
        do {
            serializedCredentials = try credentials.serialized()
        } catch {
            throw AccountError.invalidToken
        }

        let remoteName = makeRemoteName(prefix: Self.remotePrefix(for: providerID), from: name)
        let id = UUID()
        let record = AppAccountRecord(
            id: id,
            displayName: name,
            remoteName: remoteName,
            createdAt: Date(),
            providerID: providerID
        )

        do {
            try credentialStore.saveToken(serializedCredentials, for: id)
        } catch {
            throw AccountError.credentialStore(error.localizedDescription)
        }

        var updated = appAccounts
        updated.append(record)
        do {
            try metadataStore.save(updated)
        } catch {
            try? credentialStore.deleteToken(for: id)
            throw AccountError.metadataStore(error.localizedDescription)
        }

        appAccounts = updated
        rebuildAccounts()

        guard let account = account(forID: "app:\(id.uuidString)") else {
            throw AccountError.accountNotFound
        }
        return account
    }

    /// Переподключение: заменяет секреты существующего аккаунта, сохраняя
    /// идентификатор подключения, название и историю загрузок. Идёт через
    /// координатор с инкрементом поколения: активные операции этого
    /// подключения не смогут перезаписать новые credentials своими
    /// устаревшими результатами. При активных загрузках блокируется
    /// на уровне интерфейса (см. ConnectionsView).
    func reconnectAccount(_ account: Account, credentials: CloudAccountCredentials) async throws {
        guard account.isDeletable, let appID = account.appAccountID else {
            throw AccountError.notDeletable
        }

        try await cloudCredentials.reconnect(appAccountID: appID, credentials: credentials)
    }

    /// Переименование подключения приложения (Яндекс, Google Drive,
    /// Dropbox, OneDrive). Имя remote rclone не меняется.
    func renameAccount(_ account: Account, to newDisplayName: String) throws {
        guard account.isDeletable, let appID = account.appAccountID,
              let index = appAccounts.firstIndex(where: { $0.id == appID }) else {
            throw AccountError.notDeletable
        }

        let name = newDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw AccountError.invalidName
        }

        var updated = appAccounts
        updated[index].displayName = name
        do {
            try metadataStore.save(updated)
        } catch {
            throw AccountError.metadataStore(error.localizedDescription)
        }
        appAccounts = updated
        rebuildAccounts()
    }

    /// Отображаемое имя провайдера для интерфейса.
    func providerDisplayName(for providerID: ProviderID) -> String {
        switch providerID {
        case .yandexDisk:
            return ProviderRegistry.yandexDiskProvider.displayName
        case .googleDrive:
            return ProviderRegistry.googleDriveProvider.displayName
        case .dropbox:
            return ProviderRegistry.dropboxProvider.displayName
        case .oneDrive:
            return ProviderRegistry.oneDriveProvider.displayName
        case .iCloudDrive:
            return ProviderRegistry.iCloudDriveProvider.displayName
        default:
            return providerID.rawValue
        }
    }

    private static func remotePrefix(for providerID: ProviderID) -> String {
        switch providerID {
        case .yandexDisk: return "YD"
        case .googleDrive: return "GD"
        case .dropbox: return "DBX"
        case .oneDrive: return "OD"
        default: return "DD"
        }
    }

    // MARK: - Яндекс (существующее поведение)

    @discardableResult
    private func addYandexAccount(displayName: String, token: String) throws -> Account {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw AccountError.invalidName
        }

        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw AccountError.invalidToken
        }
        do {
            _ = try SecureRcloneConfig.normalizedTokenJSON(trimmedToken)
        } catch {
            throw AccountError.invalidToken
        }

        let remoteName = makeRemoteName(from: name)
        let id = UUID()
        let record = AppAccountRecord(
            id: id,
            displayName: name,
            remoteName: remoteName,
            createdAt: Date()
        )

        do {
            try credentialStore.saveToken(trimmedToken, for: id)
            yandexTokenCache[id] = trimmedToken
        } catch {
            throw AccountError.credentialStore(error.localizedDescription)
        }

        var updated = appAccounts
        updated.append(record)
        do {
            try metadataStore.save(updated)
        } catch {
            try? credentialStore.deleteToken(for: id)
            throw AccountError.metadataStore(error.localizedDescription)
        }

        appAccounts = updated
        rebuildAccounts()

        guard let account = account(forID: "app:\(id.uuidString)") else {
            throw AccountError.accountNotFound
        }
        return account
    }

    func deleteAccount(_ account: Account) async throws {
        guard account.isDeletable, let appID = account.appAccountID else {
            throw AccountError.notDeletable
        }

        // Через координатор: окружение удаляется из состояния, секреты
        // стираются из Keychain, а отложенные commit'ы этого подключения
        // больше не могут восстановить секреты удалённого аккаунта.
        if account.source == .oauthToken {
            do {
                try await cloudCredentials.delete(appAccountID: appID)
            } catch {
                throw AccountError.credentialStore(error.localizedDescription)
            }
            yandexTokenCache.removeValue(forKey: appID)
        }

        var updated = appAccounts
        updated.removeAll { $0.id == appID }
        do {
            try metadataStore.save(updated)
        } catch {
            throw AccountError.metadataStore(error.localizedDescription)
        }

        appAccounts = updated
        rebuildAccounts()
        await PreviewCache.shared.clearAccount(accountID: account.id)
        await ArchiveIndexCache.shared.clearAccount(accountID: account.id)
    }

    // MARK: - Account list

    private func rebuildAccounts() {
        let existing = rcloneRemotes
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(Account.init(remote:))

        let application = appAccounts
            .sorted { $0.createdAt < $1.createdAt }
            .map(Account.init(record:))

        accounts = existing + application
    }

    // MARK: - Remote name

    private func makeRemoteName(from displayName: String) -> String {
        makeRemoteName(prefix: "YD", from: displayName)
    }

    private func makeRemoteName(prefix: String, from displayName: String) -> String {
        let transliterated = Self.transliterate(displayName)
        var slug = transliterated
            .replacingOccurrences(of: "[^a-z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))

        if slug.isEmpty {
            slug = "Account"
        }
        if slug.count > 32 {
            slug = String(slug.prefix(32))
            slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        }

        let base = "\(prefix)_\(slug)"
        var used = Set(rcloneRemotes.map(\.name))
        used.formUnion(appAccounts.map(\.remoteName))

        var candidate = base
        var counter = 2
        while used.contains(candidate) {
            candidate = "\(base)_\(counter)"
            counter += 1
        }
        return candidate
    }

    private static func transliterate(_ text: String) -> String {
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e",
            "ж": "zh", "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m",
            "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
            "ф": "f", "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch",
            "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya"
        ]

        var result = ""
        for character in text.lowercased() {
            if let replacement = map[character] {
                result += replacement
            } else if character.isASCII, character.isLetter || character.isNumber {
                result.append(character)
            } else if character == " " || character == "-" || character == "_" {
                result.append("_")
            } else {
                result.append("_")
            }
        }
        return result
    }
}

/// Слабая ссылка на AccountManager для preflight-провайдера координатора:
/// провайдер — @Sendable-замыкание вне MainActor и не удерживает менеджер.
private final class WeakManagerBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: AccountManager?

    func set(_ manager: AccountManager) {
        lock.lock()
        defer { lock.unlock() }
        stored = manager
    }

    func manager() -> AccountManager? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Потокобезопасная ячейка текущего Lease для последовательных in-flight
/// checkpoint'ов во время длительной операции rclone (B-2).
private final class LeaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: CloudCredentialCoordinator.Lease

    init(_ lease: CloudCredentialCoordinator.Lease) {
        self.lease = lease
    }

    func get() -> CloudCredentialCoordinator.Lease {
        lock.lock()
        defer { lock.unlock() }
        return lease
    }

    func set(_ newLease: CloudCredentialCoordinator.Lease) {
        lock.lock()
        defer { lock.unlock() }
        lease = newLease
    }
}

extension AccountManager: RemoteAccountServiceProvider {
    func resolveRcloneService(accountID: String, forceRefreshIfVersion: UInt64?) async throws -> (service: RcloneService, leaseVersion: UInt64?) {
        try await serviceWithLeaseAsync(forAccountID: accountID, forceRefreshIfVersion: forceRefreshIfVersion)
    }

    func resolveOAuthAccessToken(accountID: String) async -> (token: String, providerID: ProviderID)? {
        await oauthAccessToken(forAccountID: accountID)
    }
}
