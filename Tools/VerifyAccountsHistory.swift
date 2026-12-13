import Foundation
import Darwin

@main
struct VerifyAccountsHistory {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        func waitUntil(
            timeout: TimeInterval = 60,
            _ condition: () -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }

        // MARK: - Runtime config session cleanup

        let cleanupBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-runtime-cleanup-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cleanupBase, withIntermediateDirectories: true)

        let currentSession = cleanupBase.appendingPathComponent("session-current", isDirectory: true)
        let deadSession = cleanupBase.appendingPathComponent("session-dead", isDirectory: true)
        let liveSession = cleanupBase.appendingPathComponent("session-live", isDirectory: true)
        let inUseSession = cleanupBase.appendingPathComponent("session-in-use", isDirectory: true)
        let legacySession = cleanupBase.appendingPathComponent(UUID().uuidString, isDirectory: true)

        for directory in [currentSession, deadSession, liveSession, inUseSession, legacySession] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try? Data("999999\n".utf8).write(to: deadSession.appendingPathComponent("owner.pid"))
        try? Data("\(getpid())\n".utf8).write(to: liveSession.appendingPathComponent("owner.pid"))
        try? Data("999998\n".utf8).write(to: inUseSession.appendingPathComponent("owner.pid"))
        try? Data("secret-config-content".utf8).write(to: deadSession.appendingPathComponent("rclone.conf"))

        RcloneRuntimeSession.cleanup(
            baseURL: cleanupBase,
            currentSessionName: currentSession.lastPathComponent,
            isPIDAlive: { $0 == getpid() },
            isPathInUse: { $0.contains("session-in-use") }
        )

        check(FileManager.default.fileExists(atPath: currentSession.path), "очистка не трогает текущую сессию")
        check(FileManager.default.fileExists(atPath: liveSession.path), "очистка не трогает сессию живого PID")
        check(FileManager.default.fileExists(atPath: inUseSession.path), "очистка не трогает конфиг активного процесса")
        check(!FileManager.default.fileExists(atPath: deadSession.path), "очистка удаляет сессию завершённого PID")
        check(!FileManager.default.fileExists(atPath: legacySession.path), "очистка удаляет legacy-каталог без активного процесса")

        _ = RcloneRuntimeSession.sessionDirectory
        check(
            RcloneRuntimeSession.sessionDirectory.path.contains("RuntimeConfigs/session-"),
            "временные конфиги находятся в отдельной сессии приложения"
        )

        guard let executablePath = RcloneLocator.candidates(customPath: nil).first else {
            print("FAIL: rclone не найден")
            exit(1)
        }
        let executableURL = URL(fileURLWithPath: executablePath)
        let rcloneService = RcloneService(executableURL: executableURL)

        // MARK: - Legacy Application Support migration

        do {
            let fm = FileManager.default
            let migrationRoot = fm.temporaryDirectory
                .appendingPathComponent("dd-migration-test-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: migrationRoot) }

            // Case 1: an older data directory exists; migrate without losing its contents.
            let case1Base = migrationRoot.appendingPathComponent("case1", isDirectory: true)
            let case1Legacy = case1Base.appendingPathComponent("YandexDownloader", isDirectory: true)
            let case1New = case1Base.appendingPathComponent("DownDone", isDirectory: true)
            try fm.createDirectory(at: case1Legacy, withIntermediateDirectories: true)
            try Data("legacy-accounts".utf8).write(to: case1Legacy.appendingPathComponent("accounts.json"))

            SecureFiles.migrateLegacyApplicationSupportIfNeeded(in: case1Base)
            check(!fm.fileExists(atPath: case1Legacy.path), "migration: older data directory moved")
            check(fm.fileExists(atPath: case1New.path), "миграция: новый каталог DownDone создан")
            check(
                (try? String(contentsOf: case1New.appendingPathComponent("accounts.json"), encoding: .utf8)) == "legacy-accounts",
                "миграция: содержимое перенесено без потерь"
            )
            let migratedMode = (try? fm.attributesOfItem(atPath: case1New.path)[.posixPermissions] as? NSNumber)?.intValue
            check(migratedMode == 0o700, "миграция: каталог DownDone имеет права 0700")

            // Case 2: preserve the current directory when both data locations exist.
            let case2Base = migrationRoot.appendingPathComponent("case2", isDirectory: true)
            let case2Legacy = case2Base.appendingPathComponent("YandexDownloader", isDirectory: true)
            let case2New = case2Base.appendingPathComponent("DownDone", isDirectory: true)
            try fm.createDirectory(at: case2Legacy, withIntermediateDirectories: true)
            try fm.createDirectory(at: case2New, withIntermediateDirectories: true)
            try Data("old-data".utf8).write(to: case2Legacy.appendingPathComponent("accounts.json"))
            try Data("new-data".utf8).write(to: case2New.appendingPathComponent("accounts.json"))

            SecureFiles.migrateLegacyApplicationSupportIfNeeded(in: case2Base)
            check(
                (try? String(contentsOf: case2New.appendingPathComponent("accounts.json"), encoding: .utf8)) == "new-data",
                "миграция: существующий каталог DownDone не перезаписывается"
            )
            check(fm.fileExists(atPath: case2Legacy.path), "миграция: legacy-каталог не удаляется, если DownDone уже существует")

            // Case 3: ignore symbolic links at an older data location.
            let case3Base = migrationRoot.appendingPathComponent("case3", isDirectory: true)
            let case3Target = migrationRoot.appendingPathComponent("symlink-target", isDirectory: true)
            let case3Legacy = case3Base.appendingPathComponent("YandexDownloader", isDirectory: true)
            let case3New = case3Base.appendingPathComponent("DownDone", isDirectory: true)
            try fm.createDirectory(at: case3Base, withIntermediateDirectories: true)
            try fm.createDirectory(at: case3Target, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: case3Legacy, withDestinationURL: case3Target)

            SecureFiles.migrateLegacyApplicationSupportIfNeeded(in: case3Base)
            check(!fm.fileExists(atPath: case3New.path), "migration: older symbolic link is ignored")
        } catch {
            print("FAIL: миграция Application Support: \(error.localizedDescription)")
            failures += 1
        }

        // MARK: - Keychain

        let keychainService = "com.denbych.DownDone.test.\(UUID().uuidString)"
        let keychain = KeychainStore(service: keychainService)
        let keychainAccount = UUID()
        let keychainToken = "test-token-\(UUID().uuidString)"

        do {
            try keychain.saveToken(keychainToken, for: keychainAccount)
            check(try keychain.readToken(for: keychainAccount) == keychainToken, "Keychain сохраняет и читает токен")
            try keychain.deleteToken(for: keychainAccount)
            check(try keychain.readToken(for: keychainAccount) == nil, "Keychain удаляет токен")
        } catch {
            print("FAIL: Keychain: \(error.localizedDescription)")
            failures += 1
        }

        // MARK: - Secure temp config

        let fakeToken = "fake_access_token_\(UUID().uuidString)"
        let observation = ConfigObservation()

        do {
            try await SecureRcloneConfig.withConfig(
                remoteName: "YD_Test_Config",
                userToken: fakeToken
            ) { configURL in
                observation.capture(configURL: configURL)
            }
        } catch {
            print("FAIL: временный конфиг: \(error.localizedDescription)")
            failures += 1
        }

        check(observation.fileMode == 0o600, "временный rclone.conf имеет права 0600")
        check(observation.directoryMode == 0o700, "каталог временного rclone.conf имеет права 0700")
        check(observation.contents.contains("[YD_Test_Config]"), "временный конфиг содержит remote")
        check(observation.contents.contains("type = yandex"), "временный конфиг содержит тип yandex")
        check(observation.contents.contains("\"access_token\""), "временный конфиг содержит access token")
        check(observation.contents.contains("\"refresh_token\""), "временный конфиг содержит refresh-поле для rclone")
        if let configURL = observation.configURL, let directoryURL = observation.directoryURL {
            check(
                configURL.path.contains("Application Support/DownDone"),
                "временный конфиг находится в приватном каталоге приложения, а не в /tmp"
            )
            check(!FileManager.default.fileExists(atPath: configURL.path), "временный конфиг удалён после использования")
            check(!FileManager.default.fileExists(atPath: directoryURL.path), "каталог временного конфига удалён")
        } else {
            check(false, "временный конфиг был создан")
        }

        let rawTokenJSON = try? SecureRcloneConfig.normalizedTokenJSON(fakeToken)
        check(rawTokenJSON?.contains("refresh_token") == true, "для готового access token добавляется refresh-заглушка")
        check(rawTokenJSON?.contains(fakeToken) == true, "access token попадает в конфиг")
        check((try? SecureRcloneConfig.configContents(remoteName: "Bad]Name", userToken: fakeToken)) == nil, "некорректное имя remote отклоняется")

        // MARK: - Account metadata and Keychain isolation

        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yd-accounts-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        let metadataURL = testRoot.appendingPathComponent("accounts.json")
        let metadataStore = AppAccountStore(fileURL: metadataURL)
        let memoryStore = InMemoryCredentialStore()
        let accountManager = AccountManager(
            credentialStore: memoryStore,
            metadataStore: metadataStore,
            cleanupRuntimeConfigs: false
        )
        accountManager.updateExecutableURL(executableURL)
        accountManager.updateRcloneRemotes([RemoteConnection(name: "YD", type: "yandex")])

        let existing = accountManager.accounts.first { $0.remoteName == "YD" }
        check(existing != nil, "существующий YD: отображается как аккаунт")
        check(existing?.isDeletable == false, "существующий YD: нельзя удалить из приложения")

        let appAccount: Account
        do {
            appAccount = try accountManager.addAccount(
                displayName: "Второй аккаунт",
                token: fakeToken
            )
            check(appAccount.source == .oauthToken, "аккаунт приложения помечен как OAuth-токен")
            check(appAccount.isDeletable, "аккаунт приложения можно удалить")
            check(appAccount.remoteName.hasPrefix("YD_"), "для аккаунта сгенерировано имя remote")
            check(memoryStore.token(for: appAccount.appAccountID!) == fakeToken, "токен сохранён в credential store")
        } catch {
            print("FAIL: добавление аккаунта: \(error.localizedDescription)")
            failures += 1
            exit(1)
        }

        let metadataData = (try? Data(contentsOf: metadataURL)) ?? Data()
        let metadataText = String(decoding: metadataData, as: UTF8.self)
        let metadataMode = (try? FileManager.default.attributesOfItem(atPath: metadataURL.path)[.posixPermissions] as? NSNumber)?.intValue
        check(metadataMode == 0o600, "accounts.json имеет права 0600")
        check(!metadataText.contains(fakeToken), "токен отсутствует в accounts.json")
        check(metadataText.contains(appAccount.displayName), "accounts.json содержит только метаданные")

        let reloadedManager = AccountManager(
            credentialStore: memoryStore,
            metadataStore: metadataStore,
            cleanupRuntimeConfigs: false
        )
        reloadedManager.updateExecutableURL(executableURL)
        reloadedManager.updateRcloneRemotes([RemoteConnection(name: "YD", type: "yandex")])
        check(
            reloadedManager.accounts.contains { $0.id == appAccount.id },
            "аккаунт приложения загружается после пересоздания менеджера"
        )

        let appService = try? await reloadedManager.serviceAsync(forAccountID: appAccount.id)
        if case .temporary(let remoteName, _) = appService?.configMode {
            check(remoteName == appAccount.remoteName, "OAuth-аккаунт получает временную конфигурацию rclone")
        } else {
            check(false, "OAuth-аккаунт использует временную конфигурацию")
        }

        let existingService = try? await reloadedManager.serviceAsync(forAccountID: existing!.id)
        check(existingService?.configMode.isStandard == true, "существующий YD: использует стандартный rclone.conf")

        do {
            try await reloadedManager.validateToken(fakeToken)
            check(false, "фиктивный токен не проходит проверку")
        } catch {
            let message = error.localizedDescription
            check(!message.contains(fakeToken), "сообщение проверки не содержит токен")
            check(!message.isEmpty, "ошибка проверки токена понятна")
            print("Ожидаемая ошибка проверки фиктивного токена: \(message)")
        }

        // MARK: - Switching stores

        let registry = ProviderRegistry()
        registry.registerBrowserAdapter(for: .yandexDisk) {
            YandexRcloneStorageAdapter(accountManager: reloadedManager)
        }
        let browser = StorageBrowserViewModel(registry: registry)

        if let existing {
            let existingConnection = StorageConnection(account: existing)
            browser.selectConnection(existingConnection)
            await browser.load()
            check(browser.errorMessage == nil && !browser.items.isEmpty, "YD: загружается после переключения")
            check(browser.connection?.configurationIdentifier == existing.id, "выбран существующий аккаунт")
            check(browser.providerID == .yandexDisk, "подключение знает своего провайдера")
        }

        let appConnection = StorageConnection(account: appAccount)
        browser.selectConnection(appConnection)
        check(browser.currentPath.isEmpty, "при переключении хранилища сбрасывается путь")
        check(browser.items.isEmpty, "при переключении хранилища не остаются чужие файлы")
        await browser.load()
        check(browser.errorMessage != nil, "фиктивный OAuth-аккаунт показывает ошибку авторизации")
        check(browser.items.isEmpty, "файлы YD: не смешиваются с другим аккаунтом")

        if let existing {
            let existingConnection = StorageConnection(account: existing)
            browser.selectConnection(existingConnection)
            await browser.load()
            check(browser.errorMessage == nil && !browser.items.isEmpty, "возврат к YD: восстанавливает файлы")
        }

        do {
            try await reloadedManager.deleteAccount(appAccount)
            check(!reloadedManager.accounts.contains { $0.id == appAccount.id }, "аккаунт удаляется из списка")
            check(memoryStore.token(for: appAccount.appAccountID!) == nil, "токен удаляется из credential store")
            let reloadedMetadata = (try? Data(contentsOf: metadataURL)) ?? Data()
            check(
                !String(decoding: reloadedMetadata, as: UTF8.self).contains(appAccount.id),
                "метаданные удалённого аккаунта удалены"
            )
        } catch {
            print("FAIL: удаление аккаунта: \(error.localizedDescription)")
            failures += 1
        }

        do {
            if let existing {
                try await reloadedManager.deleteAccount(existing)
                check(false, "существующий rclone-аккаунт нельзя удалить")
            }
        } catch {
            check(error as? AccountError == .notDeletable, "существующий rclone-аккаунт защищён от удаления")
        }

        // MARK: - Download history

        let planConnection = UUID()
        func planItem(_ path: String, size: Int64? = nil, folder: Bool = false) -> StorageItem {
            let components = path.split(separator: "/")
            return StorageItem(
                id: path, name: String(components.last ?? ""), path: path,
                parentPath: components.dropLast().joined(separator: "/"), type: folder ? .folder : .file,
                size: size, modified: nil, providerID: .yandexDisk,
                connectionID: planConnection, accountID: "test", remoteName: "Test"
            )
        }
        do {
            let plan = try await CloudDownloadPlan.scan([planItem("shoot", folder: true)]) { path in
                switch path {
                case "shoot": [planItem("shoot/final", folder: true), planItem("shoot/clip.mov", size: 40)]
                case "shoot/final": [planItem("shoot/final/cut.mov", size: 8)]
                default: throw CloudPlanError.unavailable
                }
            }
            let selected = plan.selected(excluding: ["shoot/final"])
            check(selected.map(\.id) == ["shoot/clip.mov"], "plan excludes the whole unchecked subtree")
            let bytes = CloudDownloadPlan.requiredBytes(for: selected)
            check(bytes == 40 && CloudDownloadPlan.hasCapacity(required: bytes, available: 40),
                  "plan counts the selected bytes against the destination")
            check(!CloudDownloadPlan.hasCapacity(required: bytes, available: 39)
                  && !CloudDownloadPlan.hasCapacity(required: nil, available: 100),
                  "plan blocks insufficient and unknown sizes")
        } catch {
            check(false, "cloud plan should scan a nested listing: \(error)")
        }

        let historyURL = testRoot.appendingPathComponent("download-history.json")
        let historyStore = DownloadHistoryStore(fileURL: historyURL)
        let now = Date()

        var completedJob = DownloadJob(
            accountID: "app:test",
            remoteName: "YD_Test",
            sourcePath: "file.bin",
            name: "file.bin",
            isDirectory: false,
            destinationURL: testRoot.appendingPathComponent("file.bin"),
            expectedSize: 100,
            allowOverwrite: false
        )
        completedJob.status = .completed
        completedJob.startedAt = now.addingTimeInterval(-10)
        completedJob.completedAt = now
        completedJob.bytesDownloaded = 100
        completedJob.totalBytes = 100

        var failedJob = DownloadJob(
            accountID: "rclone:YD",
            remoteName: "YD",
            sourcePath: "bad.bin",
            name: "bad.bin",
            isDirectory: false,
            destinationURL: testRoot.appendingPathComponent("bad.bin"),
            expectedSize: 50,
            allowOverwrite: false
        )
        failedJob.status = .failed
        failedJob.errorMessage = "network error"
        failedJob.completedAt = now.addingTimeInterval(1)

        var cancelledJob = DownloadJob(
            accountID: "rclone:YD",
            remoteName: "YD",
            sourcePath: "cancel.bin",
            name: "cancel.bin",
            isDirectory: false,
            destinationURL: testRoot.appendingPathComponent("cancel.bin"),
            expectedSize: 50,
            allowOverwrite: false
        )
        cancelledJob.status = .cancelled
        cancelledJob.completedAt = now.addingTimeInterval(2)

        var queuedJob = DownloadJob(
            accountID: "rclone:YD",
            remoteName: "YD",
            sourcePath: "queued.bin",
            name: "queued.bin",
            isDirectory: false,
            destinationURL: testRoot.appendingPathComponent("queued.bin"),
            expectedSize: 50,
            allowOverwrite: false
        )
        queuedJob.status = .downloading
        queuedJob.startedAt = now
        queuedJob.bytesDownloaded = 10
        queuedJob.totalBytes = 50

        do {
            try historyStore.save([completedJob, failedJob, cancelledJob, queuedJob])
            let fileMode = (try? FileManager.default.attributesOfItem(atPath: historyURL.path)[.posixPermissions] as? NSNumber)?.intValue
            check(fileMode == 0o600, "download-history.json имеет права 0600")

            let loaded = historyStore.load()
            check(loaded.count == 4, "история сохраняет все записи")
            check(loaded.first { $0.id == completedJob.id }?.status == .completed, "completed сохраняется")
            check(loaded.first { $0.id == failedJob.id }?.status == .failed, "failed сохраняется")
            check(loaded.first { $0.id == cancelledJob.id }?.status == .cancelled, "cancelled сохраняется")
            check(loaded.first { $0.id == queuedJob.id }?.status == .interrupted, "downloading превращается в interrupted")
            check(loaded.first { $0.id == queuedJob.id }?.bytesDownloaded == 10, "скачанный объём interrupted сохраняется")
            let historyText = String(decoding: (try? Data(contentsOf: historyURL)) ?? Data(), as: UTF8.self)
            check(!historyText.contains(fakeToken), "токен отсутствует в истории загрузок")

            check(
                loaded.first { $0.id == completedJob.id }?.providerID == .yandexDisk,
                "история сохраняет провайдера"
            )
            check(
                loaded.first { $0.id == completedJob.id }?.engineID == .rclone,
                "история сохраняет движок загрузки"
            )
            check(
                loaded.first { $0.id == completedJob.id }?.resourceType == .file,
                "история сохраняет тип ресурса"
            )
            check(loaded.first { $0.id == completedJob.id }?.historySource == .storageFolder(""),
                  "completed history can reopen the source storage root")
            check(loaded.first { $0.id == failedJob.id }?.historySource == nil,
                  "failed history has no source action")
        } catch {
            print("FAIL: история загрузок: \(error.localizedDescription)")
            failures += 1
        }

        var uploadShapedJob = DownloadJob(
            accountID: "app:test", remoteName: "YD_Test", sourcePath: completedJob.destinationURL.path,
            name: "file.bin", isDirectory: false, destinationURL: completedJob.destinationURL,
            expectedSize: nil, allowOverwrite: false
        )
        uploadShapedJob.status = .completed
        check(uploadShapedJob.historySource == nil, "a local upload path is not a cloud navigation target")
        check(DownloadHistorySource.websiteURL("https://example.com/file?signature=temporary") == nil,
              "signed direct URLs cannot open from history")
        check(DownloadHistorySource.websiteURL("https://user:secret@example.com/file") == nil,
              "embedded credentials cannot open from history")
        check(DownloadHistorySource.websiteURL("https://www.youtube.com/watch?v=clip&token=secret", engine: .ytdlp)?
            .absoluteString == "https://www.youtube.com/watch?v=clip", "media source retains only page parameters")
        check(DownloadHistorySource.websiteURL("https://drive.google.com/open?id=clip&resourcekey=shared&token=secret",
                                               engine: .cloudPublic)?.absoluteString
            == "https://drive.google.com/open?id=clip&resourcekey=shared", "cloud source retains public share parameters")

        // Старый JSON без providerID/engineID/schemaVersion должен читаться
        // с безопасными значениями по умолчанию.
        let legacyHistoryURL = testRoot.appendingPathComponent("legacy-history.json")
        let legacyID = UUID()
        let legacyRecord: [String: Any] = [
            "id": legacyID.uuidString,
            "accountID": "rclone:YD",
            "remoteName": "YD",
            "sourcePath": "legacy.bin",
            "name": "legacy.bin",
            "isDirectory": false,
            "localPath": testRoot.appendingPathComponent("legacy.bin").path,
            "allowOverwrite": false,
            "status": "completed",
            "addedAt": ISO8601DateFormatter().string(from: now),
            "bytesDownloaded": 1,
            "totalBytes": 1
        ]
        if let legacyData = try? JSONSerialization.data(withJSONObject: [legacyRecord], options: []) {
            try? legacyData.write(to: legacyHistoryURL)
            let legacyLoaded = DownloadHistoryStore(fileURL: legacyHistoryURL).load()
            check(legacyLoaded.count == 1, "старый формат истории загружается")
            check(legacyLoaded.first?.providerID == .yandexDisk, "старая запись получает провайдера Яндекс Диска")
            check(legacyLoaded.first?.engineID == .rclone, "старая запись получает rclone-движок")
            check(legacyLoaded.first?.resourceType == .file, "старая запись получает тип ресурса")
            check(
                legacyLoaded.first?.addedAt == ISO8601DateFormatter().date(from: legacyRecord["addedAt"] as! String),
                "дата добавления сохраняется без подмены текущим временем"
            )
        } else {
            check(false, "удалось подготовить старый формат истории")
        }

        // Старый accounts.json без providerID/schemaVersion.
        let legacyAccountsURL = testRoot.appendingPathComponent("legacy-accounts.json")
        let legacyAccountID = UUID()
        let legacyAccountRecord: [String: Any] = [
            "id": legacyAccountID.uuidString,
            "displayName": "Старый аккаунт",
            "remoteName": "YD_Legacy",
            "createdAt": ISO8601DateFormatter().string(from: now)
        ]
        if let legacyAccountsData = try? JSONSerialization.data(withJSONObject: [legacyAccountRecord], options: []) {
            try? legacyAccountsData.write(to: legacyAccountsURL)
            let legacyStore = AppAccountStore(fileURL: legacyAccountsURL)
            let records = legacyStore.load()
            check(records.count == 1, "старый accounts.json загружается")
            check(records.first?.providerID == .yandexDisk, "старый аккаунт получает провайдера Яндекс Диска")
            check(records.first?.schemaVersion == 1, "старая запись аккаунта помечается версией 1")
        } else {
            check(false, "удалось подготовить старый accounts.json")
        }

        // Corrupt one record, keep the valid ones.
        if let data = try? Data(contentsOf: historyURL),
           var array = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
           let validFirst = array.first {
            array.append(["broken": true])
            if let mixed = try? JSONSerialization.data(withJSONObject: array, options: []),
               let invalidData = try? JSONSerialization.data(withJSONObject: validFirst) {
                _ = invalidData
                try? mixed.write(to: historyURL)
                let loaded = historyStore.load()
                check(loaded.count == 4, "одна повреждённая запись не теряет остальную историю")
            }
        }

        // Corrupt entire file.
        try? Data("not-json".utf8).write(to: historyURL)
        let emptyLoad = historyStore.load()
        check(emptyLoad.isEmpty, "повреждённый JSON не приводит к падению")
        let backups = (try? FileManager.default.contentsOfDirectory(
            at: testRoot,
            includingPropertiesForKeys: nil
        ))?.filter { $0.lastPathComponent.hasPrefix("download-history.corrupt-") } ?? []
        check(!backups.isEmpty, "повреждённый файл истории сохраняется для диагностики")

        // MARK: - Persistent manager: launch recovery, in-place retry and clear

        let localSource = testRoot.appendingPathComponent("retry-source.txt")
        let localDestination = testRoot.appendingPathComponent("retry-destination.txt")
        try? Data("retry content".utf8).write(to: localSource)

        var recoverableUnfinished = DownloadJob(
            accountID: "local:test",
            remoteName: "",
            sourcePath: localSource.path,
            name: "retry-destination.txt",
            isDirectory: false,
            destinationURL: localDestination,
            expectedSize: 13,
            allowOverwrite: false
        )
        recoverableUnfinished.status = .downloading
        recoverableUnfinished.startedAt = Date()
        recoverableUnfinished.bytesDownloaded = 4
        recoverableUnfinished.totalBytes = 13

        var nonRecoverableUnfinished = DownloadJob(
            accountID: "browser",
            remoteName: "",
            providerID: .browser,
            engineID: .webkit,
            resourceType: .file,
            sourcePath: "https://example.test/session.bin",
            name: "session.bin",
            isDirectory: false,
            destinationURL: testRoot.appendingPathComponent("session.bin"),
            expectedSize: 10,
            allowOverwrite: false,
            metadata: ["browserDownload": "true", "webkitDownloadID": UUID().uuidString]
        )
        nonRecoverableUnfinished.status = .downloading
        nonRecoverableUnfinished.startedAt = Date()

        let previouslyInterruptedDest = testRoot.appendingPathComponent("prev-interrupted.txt")
        var previouslyInterrupted = DownloadJob(
            accountID: "local:test",
            remoteName: "",
            sourcePath: localSource.path,
            name: "prev-interrupted.txt",
            isDirectory: false,
            destinationURL: previouslyInterruptedDest,
            expectedSize: 13,
            allowOverwrite: false
        )
        previouslyInterrupted.status = .interrupted
        previouslyInterrupted.startedAt = Date()

        let integrationHistoryURL = testRoot.appendingPathComponent("integration-history.json")
        let integrationStore = DownloadHistoryStore(fileURL: integrationHistoryURL)
        try? integrationStore.save([recoverableUnfinished, nonRecoverableUnfinished, previouslyInterrupted])

        let manager = DownloadManager(
            maxConcurrentDownloads: 1,
            historyStore: integrationStore,
            serviceProvider: { _ in rcloneService }
        )
        check(manager.jobs.count == 3, "DownloadManager loads persisted history on launch")
        check(
            manager.jobs.first { $0.id == recoverableUnfinished.id }?.status == .paused,
            "recoverable unfinished rclone job is promoted to .paused on launch"
        )
        check(
            manager.jobs.first { $0.id == nonRecoverableUnfinished.id }?.status == .interrupted,
            "non-recoverable unfinished webkit job remains .interrupted on launch"
        )
        check(
            manager.jobs.first { $0.id == previouslyInterrupted.id }?.status == .interrupted,
            "previously .interrupted job is not promoted to .paused"
        )
        check(manager.activeJobs.isEmpty, "promoted .paused and .interrupted jobs do not auto-start")

        manager.resume(jobID: recoverableUnfinished.id)
        let resumedDone = await waitUntil(timeout: 30) {
            manager.jobs.first { $0.id == recoverableUnfinished.id }?.status.isTerminal == true
        }
        let resumedJob = manager.jobs.first { $0.id == recoverableUnfinished.id }
        check(resumedDone && resumedJob?.status == .completed, "resuming launch-recovered .paused job completes")
        check(FileManager.default.fileExists(atPath: localDestination.path), "resumed job creates file")
        check(
            (try? String(contentsOf: localDestination, encoding: .utf8)) == "retry content",
            "resumed job writes expected content"
        )

        let retryID = manager.retry(jobID: previouslyInterrupted.id)
        check(retryID == previouslyInterrupted.id, "retry of .interrupted job reuses the same UUID in place")
        if let retryID {
            let done = await waitUntil(timeout: 30) {
                manager.jobs.first { $0.id == retryID }?.status.isTerminal == true
            }
            let retryJob = manager.jobs.first { $0.id == retryID }
            check(done && retryJob?.status == .completed, "in-place retry of .interrupted job completes")
            check(
                manager.jobs.filter { $0.id == previouslyInterrupted.id }.count == 1,
                "in-place retry leaves no duplicate entry in jobs"
            )
            check(
                (try? String(contentsOf: previouslyInterruptedDest, encoding: .utf8)) == "retry content",
                "in-place retry preserves expected content"
            )
        }

        manager.clearHistory()
        check(manager.historyJobs.isEmpty, "очистка истории удаляет завершённые записи")
        check(FileManager.default.fileExists(atPath: localDestination.path), "очистка истории не удаляет скачанный файл")
        check(manager.jobs.isEmpty, "после очистки заданий не осталось")

        // MARK: - Summary

        print("Временный каталог теста: \(testRoot.path)")
        if failures == 0 {
            print("ИТОГ: все проверки пройдены")
        } else {
            print("ИТОГ: ошибок — \(failures)")
        }
        exit(failures == 0 ? 0 : 1)
    }
}

private final class ConfigObservation: @unchecked Sendable {
    var configURL: URL?
    var directoryURL: URL?
    var fileMode: Int?
    var directoryMode: Int?
    var contents = ""

    func capture(configURL: URL) {
        self.configURL = configURL
        self.directoryURL = configURL.deletingLastPathComponent()
        self.fileMode = (try? FileManager.default.attributesOfItem(atPath: configURL.path)[.posixPermissions] as? NSNumber)?.intValue
        self.directoryMode = (try? FileManager.default.attributesOfItem(
            atPath: configURL.deletingLastPathComponent().path
        )[.posixPermissions] as? NSNumber)?.intValue
        self.contents = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
    }
}

private final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: String] = [:]

    func saveToken(_ token: String, for accountID: UUID) throws {
        lock.lock()
        tokens[accountID] = token
        lock.unlock()
    }

    func readToken(for accountID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[accountID]
    }

    func deleteToken(for accountID: UUID) throws {
        lock.lock()
        tokens.removeValue(forKey: accountID)
        lock.unlock()
    }

    func token(for accountID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[accountID]
    }
}
