import Foundation

/// Проверки этапа 7A.1: координатор OAuth-credentials, параллельные
/// операции, refresh при ошибках/отмене, защита от затирания переподключения
/// и восстановления секретов удалённого аккаунта, жизненный цикл временных
/// конфигураций. Все Keychain/OAuth — mocks; реальная авторизация не нужна.
@main
struct Verify7A1 {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        // Non-throwing обёртка: в тестах механики поколений/версий провайдер
        // отсутствует, beginOperation фактически не выбрасывает ошибок.
        func beginLease(
            _ coordinator: CloudCredentialCoordinator,
            appAccountID: UUID,
            initial: CloudAccountCredentials
        ) async -> CloudCredentialCoordinator.Lease {
            let lease = try? await coordinator.beginOperation(
                appAccountID: appAccountID,
                initial: initial
            )
            return lease ?? CloudCredentialCoordinator.Lease(
                appAccountID: appAccountID,
                generation: 0,
                version: 0,
                credentials: initial
            )
        }

        let tokenA = "{\"access_token\":\"a-token\",\"refresh_token\":\"a-refresh\"}"
        let tokenB = "{\"access_token\":\"b-token\",\"refresh_token\":\"b-refresh\"}"
        let tokenC = "{\"access_token\":\"c-token\",\"refresh_token\":\"c-refresh\"}"

        func makeCredentials(_ token: String = "{\"access_token\":\"seed\"}",
                             clientID: String? = "client-id",
                             options: [String: String] = ["drive_type": "personal"]) -> CloudAccountCredentials {
            CloudAccountCredentials(
                tokenJSON: token,
                clientID: clientID,
                clientSecret: "client-secret",
                options: options
            )
        }

        // =====================================================================
        print("— Параллельные операции одного аккаунта")

        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()

            let lease1 = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            let lease2 = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            check(lease1.generation == lease2.generation, "Обе операции одного аккаунта делят поколение")

            // Коммит B поднимает версию; коммит C из той же версии отбрасывается
            // (этап 7A.2): операция со снимком V не перезаписывает V+1.
            await coordinator.endOperation(lease1, refreshedToken: tokenB)
            await coordinator.endOperation(lease2, refreshedToken: tokenC)

            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("b-refresh"), "Первый коммит версии применён, конкурирующий отброшен (b-refresh)")
            let restored = try? CloudAccountCredentials.deserialize(from: stored)
            check(restored?.clientID == "client-id", "Client ID не потерян при коммите")
            check(restored?.options["drive_type"] == "personal", "Опции конфигурации не потеряны")
        }

        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()
            _ = await beginLease(coordinator, appAccountID: appID, initial: makeCredentials(tokenA))
            let lease2 = await beginLease(coordinator, appAccountID: appID, initial: makeCredentials(tokenA))
            let lease3 = await beginLease(coordinator, appAccountID: appID, initial: makeCredentials(tokenA))
            await coordinator.endOperation(lease2, refreshedToken: tokenB)
            await coordinator.endOperation(lease3, refreshedToken: tokenC)
            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("b-refresh"), "Три операции: коммит первой версии применён, остальные отброшены")
        }

        print("— Параллельные операции разных аккаунтов")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let first = UUID()
            let second = UUID()

            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    let lease = await beginLease(coordinator, 
                        appAccountID: first, initial: makeCredentials(tokenA)
                    )
                    await coordinator.endOperation(lease, refreshedToken: tokenB)
                }
                group.addTask {
                    let lease = await beginLease(coordinator, 
                        appAccountID: second, initial: makeCredentials(tokenA)
                    )
                    await coordinator.endOperation(lease, refreshedToken: tokenC)
                }
            }

            let firstStored = (try? store.readToken(for: first)) ?? ""
            let secondStored = (try? store.readToken(for: second)) ?? ""
            check(firstStored.contains("b-refresh") && firstStored.contains("client-id"),
                  "Аккаунт 1: свой токен, без влияния второго аккаунта")
            check(secondStored.contains("c-refresh") && secondStored.contains("client-id"),
                  "Аккаунт 2: свой токен, без влияния первого аккаунта")
        }

        print("— Refresh во время активной операции: следующая операция берёт свежие credentials")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()

            // Операция 1 взяла lease и выполняется (обновит токен позже).
            let lease1 = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            // Операция 2 стартовала до коммита — тоже видит старый снимок.
            let lease2pre = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            check(lease2pre.credentials.tokenJSON == tokenA, "До коммита обе операции видят старый токен")

            // Операция 1 закоммитила refresh.
            await coordinator.endOperation(lease1, refreshedToken: tokenB)

            // Операция 3 началась после коммита — получает обновлённые credentials.
            let lease3 = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA) // initial игнорируется при существующем состоянии
            )
            check(lease3.credentials.tokenJSON == tokenB, "После refresh следующая операция использует обновлённый токен")
            let current = await coordinator.currentCredentials(appAccountID: appID)
            check(current?.tokenJSON == tokenB, "Актор отдаёт актуальный снимок после коммита")
        }

        print("— Одновременное завершение нескольких операций")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()
            let leases = await withTaskGroup(of: CloudCredentialCoordinator.Lease.self) { group in
                for _ in 0..<6 {
                    group.addTask {
                        await beginLease(coordinator, 
                            appAccountID: appID, initial: makeCredentials(tokenA)
                        )
                    }
                }
                var collected: [CloudCredentialCoordinator.Lease] = []
                for await lease in group { collected.append(lease) }
                return collected
            }

            await withTaskGroup(of: Void.self) { group in
                for lease in leases {
                    group.addTask {
                        await coordinator.endOperation(lease, refreshedToken: tokenB)
                    }
                }
            }

            let stored = (try? store.readToken(for: appID)) ?? ""
            let restored = try? CloudAccountCredentials.deserialize(from: stored)
            check(restored?.tokenJSON == tokenB, "Шесть параллельных коммитов: запись консистентна")
            check(restored?.clientSecret == "client-secret", "Поля конфигурации пережили параллельные коммиты")
        }

        // =====================================================================
        print("— Обработка refresh при ошибке, отмене и частичных ответах")

        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()
            let lease = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )

            // Успешный refresh.
            await coordinator.endOperation(lease, refreshedToken: tokenB)
            check(
                ((try? store.readToken(for: appID)) ?? "").contains("b-refresh"),
                "Успешный refresh сохранён"
            )

            // Частичный/битый ответ OAuth не должен затирать действующие поля.
            let lease2 = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenB)
            )
            await coordinator.endOperation(lease2, refreshedToken: "{\"refresh_token\":\"only\"}")
            await coordinator.endOperation(lease2, refreshedToken: "")
            await coordinator.endOperation(lease2, refreshedToken: nil)
            await coordinator.endOperation(lease2, refreshedToken: "не json")
            let afterPartial = (try? store.readToken(for: appID)) ?? ""
            check(afterPartial.contains("b-refresh"), "Частичный OAuth-ответ не перезаписал валидный токен")
        }

        do {
            // Отмена: rclone обновил токен в конфиге, затем операция отменена —
            // токен всё равно синхронизируется (через SecureRcloneConfig).
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()
            let initial = makeCredentials(tokenA)
            _ = await beginLease(coordinator, appAccountID: appID, initial: initial)

            let refreshedToken = "{\"access_token\":\"after-cancel\",\"refresh_token\":\"refreshed\"}"
            let committed = LockedStrings()
            let trap: @Sendable (String) async -> Void = { committed.append($0) }

            struct Cancelled: Error {}
            do {
                _ = try await SecureRcloneConfig.withRemoteConfig(
                    RcloneRemoteConfig(
                        providerID: .oneDrive,
                        remoteName: "OD_Cancel",
                        backendType: "onedrive",
                        tokenJSON: tokenA,
                        options: ["type": "onedrive"]
                    ),
                    tokenSynchronizer: trap,
                    operation: { configURL in
                        let rewritten = "[OD_Cancel]\ntype = onedrive\nrefresh_token = x\ntoken = \(refreshedToken)\n"
                        if let data = rewritten.data(using: .utf8) {
                            try data.write(to: configURL, options: .atomic)
                        }
                        throw Cancelled()
                    }
                )
                check(false, "Отмена не проброшена как ошибка")
            } catch {
                check(true, "Ошибка/отмена операции пробрасывается после синхронизации")
            }
            check(committed.values == [refreshedToken], "Токен, обновлённый до отмены, передан синхронизатору")
        }

        do {
            // Ошибка записи в Keychain: credentials остаются прежними.
            let failing = FailingSaveStore(seed: (try? makeCredentials(tokenA).serialized()) ?? "")
            let coordinator = CloudCredentialCoordinator(store: failing)
            let appID = UUID()
            let lease = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            await coordinator.endOperation(lease, refreshedToken: tokenB)
            check(
                ((try? failing.readToken(for: appID)) ?? "").contains("a-refresh"),
                "При ошибке записи в Keychain старые credentials не повреждены"
            )
        }

        // =====================================================================
        print("— Переподключение и удаление во время активной операции")

        do {
            // Переподключение: старая операция не должна затереть новые credentials.
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()

            let staleLease = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )

            let freshCredentials = makeCredentials(tokenC, clientID: "new-client")
            try? await coordinator.reconnect(appAccountID: appID, credentials: freshCredentials)

            // Старая операция завершилась обновлением токена (устаревшая сессия).
            await coordinator.endOperation(staleLease, refreshedToken: tokenB)

            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("c-refresh"), "Переподключение имеет приоритет: новые credentials не затёрты")
            check(!stored.contains("b-refresh"), "Результат старой OAuth-сессии отброшен")
            let current = await coordinator.currentCredentials(appAccountID: appID)
            check(current?.clientID == "new-client", "Client ID переподключения сохранён")

            // Новая операция после переподключения получает новые credentials.
            let nextLease = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            check(nextLease.generation == staleLease.generation + 1, "Поколение инкрементировано при переподключении")
            check(nextLease.credentials.tokenJSON == tokenC, "Новая операция работает с новыми credentials")
        }

        do {
            // Удаление во время операции: секреты не восстанавливаются.
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let appID = UUID()

            let lease = await beginLease(coordinator, 
                appAccountID: appID, initial: makeCredentials(tokenA)
            )
            try? store.saveToken(makeCredentials(tokenA).serialized(), for: appID)

            try? await coordinator.delete(appAccountID: appID)

            // Отложенный коммит старой операции пытается восстановить секреты.
            await coordinator.endOperation(lease, refreshedToken: tokenB)

            check((try? store.readToken(for: appID)) == nil, "Удалённый аккаунт не восстановлен коммитом старой операции")
        }

        do {
            // Перезагрузка приложения: новый координатор поднимает сохранённые
            // credentials из Keychain (initial snapshot засевает состояние).
            let store = InMemorySecretStore()
            let appID = UUID()
            try? store.saveToken(makeCredentials(tokenB).serialized(), for: appID)

            let relaunched = CloudCredentialCoordinator(store: store)
            let lease = await beginLease(
                relaunched,
                appAccountID: appID, initial: makeCredentials(tokenB)
            )
            check(lease.credentials.tokenJSON.contains("b-refresh"), "После перезапуска операции используют сохранённый токен")
            await relaunched.endOperation(lease, refreshedToken: tokenC)
            check(
                ((try? store.readToken(for: appID)) ?? "").contains("c-refresh"),
                "Коммит после перезапуска сохраняется"
            )
        }

        // =====================================================================
        print("— Менеджер аккаунтов: переподключение и удаление через координатор")

        do {
            let secretStore = InMemorySecretStore()
            let metadataDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("dd-verify-7a1-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
            let metadataURL = metadataDirectory.appendingPathComponent("accounts.json")
            let manager = AccountManager(
                credentialStore: secretStore,
                metadataStore: AppAccountStore(fileURL: metadataURL),
                cleanupRuntimeConfigs: false
            )

            let account = try manager.addCloudAccount(
                providerID: .oneDrive,
                displayName: "OD Coordinated",
                credentials: makeCredentials(tokenA)
            )
            let appID = account.appAccountID!

            // Переподключение через менеджер.
            try await manager.reconnectAccount(account, credentials: makeCredentials(tokenB))
            check(
                ((try? secretStore.readToken(for: appID)) ?? "").contains("b-refresh"),
                "Менеджер: reconnect обновил секреты"
            )
            check(manager.account(forID: account.id)?.displayName == "OD Coordinated",
                  "Менеджер: идентификатор и название сохранены")

            // Удаление через менеджер: секреты и метаданные удалены.
            try await manager.deleteAccount(account)
            check((try? secretStore.readToken(for: appID)) == nil, "Менеджер: удаление стёрло секреты")
            check(manager.account(forID: account.id) == nil, "Менеджер: удаление убрало подключение")
            check(manager.accounts.isEmpty, "Менеджер: другие подключения не затронуты (здесь их нет)")
            let metadataContents = (try? String(contentsOf: metadataURL, encoding: .utf8)) ?? ""
            check(!metadataContents.contains("b-refresh") && !metadataContents.contains("client-secret"),
                  "accounts.json не содержит секретов и после операций координатора")

            try? FileManager.default.removeItem(at: metadataDirectory)
        } catch {
            check(false, "Операции менеджера через координатор упали: \(error.localizedDescription)")
        }

        // =====================================================================
        print("— Временные конфигурации: изоляция и очистка")

        do {
            // Права 0700/0600, изоляция каталогов разных операций, удаление после.
            let firstProbe = ConfigProbe()
            let secondProbe = ConfigProbe()

            do {
                _ = try await SecureRcloneConfig.withRemoteConfig(
                    RcloneRemoteConfig(
                        providerID: .dropbox,
                        remoteName: "DBX_Isolation",
                        backendType: "dropbox",
                        tokenJSON: tokenA,
                        options: ["type": "dropbox"]
                    ),
                    operation: { configURL in
                        let permissions = (try? FileManager.default.attributesOfItem(
                            atPath: configURL.path
                        )[.posixPermissions] as? Int) ?? nil
                        firstProbe.record(path: configURL.path, permissions: permissions)
                        return true
                    }
                )
            } catch {
                check(false, "Первая операция временного конфига упала: \(error.localizedDescription)")
            }
            do {
                _ = try await SecureRcloneConfig.withRemoteConfig(
                    RcloneRemoteConfig(
                        providerID: .dropbox,
                        remoteName: "DBX_Isolation2",
                        backendType: "dropbox",
                        tokenJSON: tokenA,
                        options: ["type": "dropbox"]
                    ),
                    operation: { configURL in
                        let permissions = (try? FileManager.default.attributesOfItem(
                            atPath: configURL.path
                        )[.posixPermissions] as? Int) ?? nil
                        secondProbe.record(path: configURL.path, permissions: permissions)
                        return true
                    }
                )
            } catch {
                check(false, "Вторая операция временного конфига упала: \(error.localizedDescription)")
            }

            check(firstProbe.path != secondProbe.path, "Каталоги конфигураций разных операций не смешиваются")
            check((firstProbe.permissions ?? 0o644) <= 0o600, "Временный rclone.conf имеет права 0600")
            check((secondProbe.permissions ?? 0o644) <= 0o600, "Второй конфиг тоже 0600")
            if let firstPath = firstProbe.path {
                check(!FileManager.default.fileExists(atPath: firstPath), "Конфиг первой операции удалён после завершения")
            }
            if let secondPath = secondProbe.path {
                check(!FileManager.default.fileExists(atPath: secondPath), "Конфиг второй операции удалён после завершения")
            }
        }

        do {
            // Аварийное завершение: ошибка/отмена — конфиг всё равно удаляется.
            struct Boom: Error {}
            let probe = ConfigProbe()
            do {
                _ = try await SecureRcloneConfig.withRemoteConfig(
                    RcloneRemoteConfig(
                        providerID: .dropbox,
                        remoteName: "DBX_Crash",
                        backendType: "dropbox",
                        tokenJSON: tokenA,
                        options: [:] as [String: String]
                    ),
                    operation: { configURL in
                        probe.record(path: configURL.path, permissions: nil)
                        throw Boom()
                    }
                )
            } catch {}
            if let path = probe.path {
                check(!FileManager.default.fileExists(atPath: path), "Конфиг удалён и при ошибке операции")
            } else {
                check(false, "Путь конфига не передан в операцию")
            }
        }

        print("— Секреты одного аккаунта не попадают другому")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store)
            let first = UUID()
            let second = UUID()

            let lease = await beginLease(coordinator, 
                appAccountID: first, initial: makeCredentials(tokenA)
            )
            await coordinator.endOperation(lease, refreshedToken: tokenB)
            check((try? store.readToken(for: second)) == nil,
                  "Коммит первого аккаунта не создал записи у второго")
        }

        // =====================================================================
        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 7A.1 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }
}

/// Потокобезопасный сбор строк для @Sendable-замыканий.
private final class LockedStrings: @unchecked Sendable {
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

/// Проба параметров временного конфига изнутри @Sendable-операции.
private final class ConfigProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPath: String?
    private var storedPermissions: Int?

    func record(path: String, permissions: Int?) {
        lock.lock()
        defer { lock.unlock() }
        storedPath = path
        storedPermissions = permissions
    }

    var path: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedPath
    }

    var permissions: Int? {
        lock.lock()
        defer { lock.unlock() }
        return storedPermissions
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

/// Keychain, запись в который всегда падает (эмулирует отказ Keychain).
private final class FailingSaveStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var seed: String

    init(seed: String) {
        self.seed = seed
    }

    func saveToken(_ token: String, for accountID: UUID) throws {
        throw AccountError.credentialStore("отказ записи (тест)")
    }

    func readToken(for accountID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return seed
    }

    func deleteToken(for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        seed = ""
    }
}
