import Foundation

/// Автономная проверка этапа 7A: провайдеры Google Drive / Dropbox /
/// OneDrive, OAuth-механика, временные конфиги rclone и синхронизация
/// refresh-токенов. Реальная браузерная авторизация в тестах не выполняется:
/// используется формат вывода `rclone authorize` и mock-хранилища.
@main
struct Verify7A {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        // --- 1. Каталог провайдеров ---------------------------------------

        print("— Провайдеры")
        let registry = ProviderRegistry()
        for providerID in [ProviderID.googleDrive, .dropbox, .oneDrive] {
            let provider = registry.provider(for: providerID)
            check(provider != nil, "\(providerID.rawValue): зарегистрирован в ProviderRegistry")
            if let provider {
                let caps = provider.capabilities
                check(caps.contains(.accountConnection) && caps.contains(.browseFiles)
                    && caps.contains(.singleFileDownload) && caps.contains(.folderDownload)
                    && caps.contains(.authentication) && caps.contains(.metadata),
                    "\(providerID.rawValue): заявлены аккаунты, просмотр, скачивание файлов и папок")
                check(caps.contains(.publicLinks), "\(providerID.rawValue): публичные ссылки заявлены (реализованы на этапе 7B)")
            }
        }
        check(CloudProviderProfile.all.count == 3, "OAuth-профили: ровно три облачных провайдера")

        // --- 2. Опции авторизации (минимальные scopes) ------------------------

        print("— Опции авторизации и base64-блоб")
        let googleOptions = CloudProviderProfile.googleDrive.authorizeOptions(
            clientID: "test-client-id",
            clientSecret: "test-client-secret",
            driveType: nil
        )
        check(googleOptions["type"] == "drive", "Google: backend drive")
        check(googleOptions["scope"] == "drive", "Google: write-capable scope drive")
        check(googleOptions["client_id"] == "test-client-id", "Google: собственный client_id попадает в блоб")
        check(googleOptions["client_secret"] == "test-client-secret", "Google: client_secret попадает в блоб")

        let dropboxOptions = CloudProviderProfile.dropbox.authorizeOptions(
            clientID: nil, clientSecret: nil, driveType: nil
        )
        check(dropboxOptions["type"] == "dropbox" && dropboxOptions["client_id"] == nil,
              "Dropbox: без регистрации приложения (встроенный клиент rclone)")

        let oneOptions = CloudProviderProfile.oneDrive.authorizeOptions(
            clientID: nil, clientSecret: nil, driveType: "business"
        )
        check(oneOptions["drive_type"] == "business", "OneDrive: выбор личного/рабочего диска")
        check(oneOptions["access_scopes"] == "Files.ReadWrite Files.ReadWrite.All Sites.Read.All offline_access",
              "OneDrive: write-capable scopes из документации rclone")

        do {
            let blob = try CloudProviderProfile.googleDrive.authorizeBlob(
                clientID: "id", clientSecret: "secret", driveType: nil
            )
            check(!blob.contains("=") && !blob.isEmpty, "Base64-блоб без паддинга (декодер rclone)")
            let decoded = Data(base64Encoded: blob + String(repeating: "=", count: (4 - blob.count % 4) % 4))
            let json = decoded.flatMap { String(data: $0, encoding: .utf8) }
            check(json?.contains("\"scope\":\"drive\"") == true, "Блоб декодируется в JSON опций с write scope")
        } catch {
            check(false, "Не удалось собрать блоб Google Drive")
        }

        print("— Upload authorization state")
        check(
            CloudUploadCapability.state(providerID: .googleDrive, options: ["scope": "drive"]) == .available,
            "Google: сохранённый scope drive разрешает загрузку"
        )
        check(
            CloudUploadCapability.state(providerID: .googleDrive, options: ["scope": "drive.readonly"]) == .requiresReconnect,
            "Google: старый drive.readonly требует переподключения"
        )
        check(
            CloudUploadCapability.state(providerID: .googleDrive, options: [:]) == .unknown,
            "Google: отсутствие сохранённого scope не блокирует попытку"
        )
        check(
            CloudUploadCapability.state(
                providerID: .oneDrive,
                options: ["access_scopes": "Files.ReadWrite Files.ReadWrite.All offline_access"]
            ) == .available,
            "OneDrive: write scopes разрешают загрузку"
        )
        check(
            CloudUploadCapability.state(providerID: .oneDrive, options: ["access_scopes": "Files.Read"]) == .requiresReconnect,
            "OneDrive: старые read scopes требуют переподключения"
        )
        check(
            CloudUploadCapability.state(providerID: .dropbox, options: [:]) == .available,
            "Dropbox: встроенный клиент всегда разрешает загрузку"
        )
        check(
            CloudUploadCapability.state(providerID: .iCloudDrive, options: [:]) == .available,
            "iCloud Drive: локальная папка разрешает загрузку"
        )
        check(
            CloudUploadCapability.state(providerID: .http, options: [:]) == .unsupported,
            "Неподдерживаемый провайдер не предлагает загрузку"
        )

        // --- 3. Временный конфиг -----------------------------------------------

        print("— RcloneRemoteConfig: INI-конфиг и защита")
        let config = RcloneRemoteConfig(
            providerID: .dropbox,
            remoteName: "DBX_Main",
            backendType: "dropbox",
            tokenJSON: "{\"access_token\":\"a1\"}",
            options: ["type": "dropbox"]
        )
        let contents = try? config.configContents()
        let contentsText = contents ?? ""
        check(contentsText.contains("[DBX_Main]"), "Секция remote сформирована")
        check(contentsText.contains("type = dropbox"), "Тип backend указан")
        check(contentsText.contains("token = {\"access_token\":\"a1\"}"), "Токен в конфиге")
        check(contentsText.filter { $0 == "[" }.count == 1, "Структура секции не сломана (один заголовок)")

        let invalidConfig = RcloneRemoteConfig(
            providerID: .dropbox,
            remoteName: "Bad[Name]",
            backendType: "dropbox",
            tokenJSON: "{}",
            options: [:]
        )
        check((try? invalidConfig.configContents()) == nil, "Имя remote с недопустимыми символами отклоняется")

        let invalidToken = RcloneRemoteConfig(
            providerID: .dropbox,
            remoteName: "DBX_Main",
            backendType: "dropbox",
            tokenJSON: "not-json",
            options: [:]
        )
        check((try? invalidToken.configContents()) == nil, "Токен без JSON отклоняется")

        // Парсинг обновлённого токена (rclone перезаписывает строку token).
        let updatedConfig = """
        [DBX_Main]
        type = dropbox
        token = {"access_token":"new","refresh_token":"r1","expiry":"2026-11-25T00:00:00Z"}

        """
        check(
            RcloneRemoteConfig.tokenJSON(
                fromConfigContents: updatedConfig,
                remoteName: "DBX_Main"
            )?.contains("new") == true,
            "Обновлённый токен извлекается из конфига после операции"
        )
        check(
            RcloneRemoteConfig.tokenJSON(
                fromConfigContents: updatedConfig,
                remoteName: "Other"
            ) == nil,
            "Токен чужой секции не извлекается"
        )

        // --- 4. Credentials: Keychain-формат ------------------------------------

        print("— CloudAccountCredentials")
        let credentials = CloudAccountCredentials(
            tokenJSON: "{\"access_token\":\"a\",\"refresh_token\":\"r\"}",
            clientID: "cid",
            clientSecret: "csecret",
            options: ["drive_type": "personal"]
        )
        do {
            let serialized = try credentials.serialized()
            check(serialized.contains("client_secret"), "Client Secret сериализуется в Keychain-значение")
            let roundTrip = try CloudAccountCredentials.deserialize(from: serialized)
            check(roundTrip.tokenJSON == credentials.tokenJSON, "Токен survives round-trip")
            check(roundTrip.options["drive_type"] == "personal", "Опции survive round-trip")
            check((try? CloudAccountCredentials.deserialize(from: "not json")) == nil,
                  "Битое Keychain-значение отклоняется")
        } catch {
            check(false, "Сериализация credentials упала: \(error)")
        }

        // --- 5. Синхронизация refresh-токена -------------------------------------

        print("— withRemoteConfig: сохранение обновлённого токена")
        let syncConfig = RcloneRemoteConfig(
            providerID: .oneDrive,
            remoteName: "OD_Sync",
            backendType: "onedrive",
            tokenJSON: "{\"access_token\":\"old\"}",
            options: [:]
        )
        let refreshedToken = "{\"access_token\":\"newer\",\"refresh_token\":\"rotated\"}"
        let collected = Collector()
        let synchronizer: @Sendable (String) -> Void = { collected.append($0) }
        _ = try? await SecureRcloneConfig.withRemoteConfig(
            syncConfig,
            tokenSynchronizer: synchronizer,
            operation: { configURL in
                // Имитация rclone: файл конфига перезаписывается новым токеном.
                let rewritten = """
                [OD_Sync]
                type = onedrive
                token = \(refreshedToken)

                """
                .data(using: .utf8)
                if let rewritten {
                    try rewritten.write(to: configURL, options: .atomic)
                }
                return true
            }
        )
        check(collected.values == [refreshedToken], "Обновлённый токен передан синхронизатору при изменении")

        let untouched = Collector()
        let noopSynchronizer: @Sendable (String) -> Void = { untouched.append($0) }
        _ = try? await SecureRcloneConfig.withRemoteConfig(
            syncConfig,
            tokenSynchronizer: noopSynchronizer,
            operation: { _ in false }
        )
        check(untouched.values.isEmpty, "Без изменений токена синхронизатор не вызывается")

        // Синхронизация даже при ошибке операции.
        let afterError = Collector()
        let errorSynchronizer: @Sendable (String) -> Void = { afterError.append($0) }
        struct ExpectedFailure: Error {}
        do {
            _ = try await SecureRcloneConfig.withRemoteConfig(
                syncConfig,
                tokenSynchronizer: errorSynchronizer,
                operation: { configURL in
                    let rewritten = """
                    [OD_Sync]
                    type = onedrive
                    token = \(refreshedToken)

                    """
                    if let data = rewritten.data(using: .utf8) {
                        try data.write(to: configURL, options: .atomic)
                    }
                    throw ExpectedFailure()
                }
            )
            check(false, "Ожидаемая ошибка не проброшена")
        } catch {
            check(true, "Ошибка операции пробрасывается после синхронизации")
        }
        check(afterError.values.isEmpty == false, "Токен сохранён и при ошибке операции (refresh уже прошёл)")

        // --- 6. OAuth-парсеры и сообщения -----------------------------------------

        print("— CloudOAuthService: парсинг вывода authorize")
        let sampleOutput = """
        2026/11/24 03:00:00 NOTICE: Waiting for code...
        Got code

        Paste the following into your remote machine ---> 
        {"access_token":"ya29.a0","token_type":"Bearer","refresh_token":"1//0abc","expiry":"2026-11-24T04:00:00.000000Z"}
        <---End paste
        """
        let parsed = CloudOAuthService.parseToken(fromOutput: sampleOutput)
        check(parsed?.contains("access_token") == true, "Токен извлечён из вывода rclone authorize")
        check(CloudOAuthService.parseToken(fromOutput: "Waiting for code...") == nil,
              "Вывод без токена распознаётся как отсутствие токена")
        check(CloudOAuthService.parseToken(fromOutput: sampleOutput)?.contains("\n") == false,
              "Токен-строка не содержит мусора вне маркеров")
        check(CloudOAuthService.parseToken(fromOutput: """
        ---> 
        не json
        <---End paste
        """) == nil, "Невалидный JSON между маркерами отклоняется")

        print("— Ошибки → понятные сообщения")
        check(
            CloudOAuthError.fromProcessOutput(stdout: "", stderr: "Error: access_denied: user denied", timedOut: false)
                == .accessDenied(nil),
            "access_denied → «Доступ запрещён»"
        )
        check(
            CloudOAuthError.fromProcessOutput(stdout: "", stderr: "failed to refresh token: invalid_grant", timedOut: false)
                == .tokenRefreshFailed,
            "invalid_grant → «Не удалось обновить токен»"
        )
        check(
            CloudOAuthError.fromProcessOutput(stdout: "", stderr: "too many requests (429)", timedOut: false)
                == .rateLimited,
            "429 → «Превышен лимит API»"
        )
        check(
            CloudOAuthError.fromProcessOutput(stdout: "", stderr: "x", timedOut: true) == .timedOut,
            "Таймаут процесса → «Истёк срок ожидания»"
        )
        let secretLeak = CloudOAuthError.redacted("{\"access_token\":\"ya29.secret\",\"refresh_token\":\"1//secret\"}")
        check(!secretLeak.contains("ya29.secret") && !secretLeak.contains("1//secret"),
              "Секреты не попадают в пользовательские сообщения")

        // --- 7. AccountManager с mock-хранилищами ----------------------------------

        print("— AccountManager: облачные аккаунты (mock)")
        let secretStore = InMemorySecretStore()
        let metadataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dd-verify-7a-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        let metadataURL = metadataDirectory.appendingPathComponent("accounts.json")
        let manager = AccountManager(
            credentialStore: secretStore,
            metadataStore: AppAccountStore(fileURL: metadataURL),
            cleanupRuntimeConfigs: false
        )
        check(manager.accounts.isEmpty, "Новый менеджер без подключений")

        let gdCredentials = CloudAccountCredentials(
            tokenJSON: "{\"access_token\":\"g-token\",\"refresh_token\":\"g-refresh\"}",
            clientID: "gd-client-id",
            clientSecret: "gd-client-secret",
            options: ["scope": "drive.readonly"]
        )
        let gdAccount = try? manager.addCloudAccount(
            providerID: .googleDrive,
            displayName: "Личный Drive",
            credentials: gdCredentials
        )
        check(gdAccount != nil, "Google Drive: аккаунт добавлен")
        check(gdAccount?.providerID == .googleDrive, "Account знает провайдера")
        check(gdAccount?.id.hasPrefix("app:") == true, "Идентификатор подключения стабилен")
        check(gdAccount?.remoteName.hasPrefix("GD_") == true, "Имя remote: префикс GD_")

        _ = try? manager.addCloudAccount(
            providerID: .dropbox,
            displayName: "Основной Dropbox",
            credentials: CloudAccountCredentials(
                tokenJSON: "{\"access_token\":\"d-token\",\"refresh_token\":\"d-refresh\"}"
            )
        )
        let dbxAccount = try? manager.addCloudAccount(
            providerID: .dropbox,
            displayName: "Рабочий Dropbox",
            credentials: CloudAccountCredentials(
                tokenJSON: "{\"access_token\":\"d2\",\"refresh_token\":\"d2r\"}"
            )
        )
        check(dbxAccount?.remoteName.hasPrefix("DBX_") == true, "Второй Dropbox: уникальное имя remote")
        check(dbxAccount?.remoteName != gdAccount?.remoteName, "Имена remote не конфликтуют")

        let odAccount = try? manager.addCloudAccount(
            providerID: .oneDrive,
            displayName: "Microsoft",
            credentials: CloudAccountCredentials(
                tokenJSON: "{\"access_token\":\"o\",\"refresh_token\":\"or\"}",
                options: [
                    "drive_type": "personal",
                    "access_scopes": "Files.Read Files.Read.All Sites.Read.All offline_access"
                ]
            )
        )
        check(odAccount?.remoteName.hasPrefix("OD_") == true, "OneDrive: префикс OD_")

        if let gdAccount {
            check(
                await manager.uploadAuthorizationState(for: gdAccount) == .requiresReconnect,
                "Сохранённый read-only Google-токен требует переподключения"
            )
        }
        if let dbxAccount {
            check(
                await manager.uploadAuthorizationState(for: dbxAccount) == .available,
                "Dropbox-аккаунт разрешает загрузку"
            )
        }
        if let odAccount {
            check(
                await manager.uploadAuthorizationState(for: odAccount) == .requiresReconnect,
                "Сохранённые read-only OneDrive scopes требуют переподключения"
            )
        }

        // Google без client_id отклоняется.
        do {
            _ = try manager.addCloudAccount(
                providerID: .googleDrive,
                displayName: "Без клиента",
                credentials: CloudAccountCredentials(tokenJSON: "{\"access_token\":\"x\"}")
            )
            check(false, "Google без Client ID должен отклоняться")
        } catch let error as AccountError {
            check(
                { if case .clientCredentialsMissing = error { return true }; return false }(),
                "Google без Client ID: понятная ошибка"
            )
        } catch {
            check(false, "Неожиданный тип ошибки")
        }

        // Два одинаковых display-имени не ломают уникальность remote.
        let duplicateOne = try? manager.addCloudAccount(
            providerID: .oneDrive,
            displayName: "Microsoft",
            credentials: CloudAccountCredentials(tokenJSON: "{\"access_token\":\"o2\"}")
        )
        check(duplicateOne?.remoteName != odAccount?.remoteName, "Дубликат имени получает другой remote")

        // Метаданные: providerID сохранился, токен в accounts.json отсутствует.
        let metadataText = (try? String(contentsOf: metadataURL, encoding: .utf8)) ?? ""
        check(metadataText.contains("google-drive"), "providerID сохраняется в accounts.json")
        check(!metadataText.contains("g-refresh") && !metadataText.contains("gd-client-secret"),
              "Токены и секреты не попадают в accounts.json")

        // Секреты в Keychain: deserialize и проверка содержимого.
        if let appID = gdAccount?.appAccountID,
           let stored = try? secretStore.readToken(for: appID) {
            check(stored.contains("gd-client-id"), "Keychain: сохранён Client ID Google")
            check((try? CloudAccountCredentials.deserialize(from: stored))?.clientSecret == "gd-client-secret",
                  "Keychain: Client Secret восстанавливается")
        } else {
            check(false, "Keychain: секреты Google не найдены")
        }

        // StorageConnection: провайдер доезжает до UI.
        let connections = manager.storageConnections
        check(connections.contains { $0.providerID == .googleDrive }, "StorageConnection для Google Drive")
        check(connections.contains { $0.providerID == .dropbox }, "StorageConnection для Dropbox")
        check(connections.contains { $0.providerID == .oneDrive }, "StorageConnection для OneDrive")

        // Переименование.
        if let odAccount {
            try? manager.renameAccount(odAccount, to: "Microsoft личный")
            check(
                manager.account(forID: odAccount.id)?.displayName == "Microsoft личный",
                "Переименование обновляет displayName"
            )
            check(
                manager.account(forID: odAccount.id)?.remoteName == odAccount.remoteName,
                "Переименование не меняет remote (история привязана к подключению)"
            )
        } else {
            check(false, "OneDrive-аккаунт для переименования не создан")
        }

        // Переподключение: секреты заменяются, идентификатор остаётся.
        if let odAccount {
            try? await manager.reconnectAccount(
                odAccount,
                credentials: CloudAccountCredentials(
                    tokenJSON: "{\"access_token\":\"fresh\",\"refresh_token\":\"fresh-r\"}",
                    options: [
                        "drive_type": "personal",
                        "access_scopes": "Files.ReadWrite Files.ReadWrite.All Sites.Read.All offline_access"
                    ]
                )
            )
            let refreshed = (try? secretStore.readToken(for: odAccount.appAccountID!)) ?? ""
            check(refreshed.contains("fresh-r"), "Переподключение заменяет секреты в Keychain")
            check(manager.account(forID: odAccount.id) != nil, "Идентификатор подключения сохранён")
            if let reconnected = manager.account(forID: odAccount.id) {
                check(
                    await manager.uploadAuthorizationState(for: reconnected) == .available,
                    "Переподключение с write scopes разрешает загрузку"
                )
            }
        }

        // Перезагрузка менеджера: аккаунты восстанавливаются из accounts.json.
        let reloaded = AccountManager(
            credentialStore: secretStore,
            metadataStore: AppAccountStore(fileURL: metadataURL),
            cleanupRuntimeConfigs: false
        )
        check(
            reloaded.accounts.count == manager.accounts.count,
            "Аккаунты восстанавливаются после перезапуска (\(reloaded.accounts.count))"
        )
        check(
            reloaded.accounts.contains { $0.providerID == .googleDrive },
            "Провайдер восстановленного аккаунта определён"
        )
        check(
            reloaded.accounts.filter { $0.providerID == .oneDrive }.count == manager.accounts.filter { $0.providerID == .oneDrive }.count,
            "OneDrive: все аккаунты восстановлены"
        )

        // Удаление: секреты удаляются, метаданные остаются без них.
        if let odAccount {
            try? await manager.deleteAccount(odAccount)
            check(manager.account(forID: odAccount.id) == nil, "Удаление убирает подключение")
            if let appID = odAccount.appAccountID {
                check((try? secretStore.readToken(for: appID)) == nil, "Удаление удаляет секреты из Keychain")
            }
        }

        // --- 8. Информация о schema ---------------------------------------------

        check(
            connections.allSatisfy { $0.status == StorageConnectionStatus.unknown || $0.status == .available },
            "Новые подключения не приносят ложных статусов"
        )

        try? FileManager.default.removeItem(at: metadataDirectory)

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 7A ПРОЙДЕНЫ")
            print("Замечание: end-to-end авторизация Google Drive/Dropbox/OneDrive")
            print("не выполнялась (нет реальных аккаунтов); формат вывода rclone")
            print("authorize, блобы, конфиги и синхронизация проверены на mock-данных.")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}

/// Потокобезопасный сбор значений для @Sendable-замыканий.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        items.append(value)
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: String] = [:]

    func saveToken(_ token: String, for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        tokens[accountID] = token
    }

    func readToken(for accountID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[accountID]
    }

    func deleteToken(for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        tokens.removeValue(forKey: accountID)
    }
}
