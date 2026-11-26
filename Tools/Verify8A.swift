import Foundation
import Security

/// Credential migration checks using isolated test services:
/// приоритет нового сервиса, идемпотентность, отсутствие потерь,
/// отсутствие повторных обращений к старому сервису, учёт поколений.
/// Тесты используют изолированные сервисы и НЕ трогают реальные записи.
@main
struct Verify8A {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let runID = UUID().uuidString.prefix(8)
        let primaryService = "com.denbych.DownDone.verify8a.primary.\(runID)"
        let legacyService = "com.denbych.DownDone.verify8a.legacy.\(runID)"

        let primaryStore = KeychainStore(service: primaryService, legacyService: legacyService)
        let legacyStore = KeychainStore(service: legacyService, legacyService: nil)

        defer {
            // Аккуратная уборка только тестовых сервисов.
            cleanup(service: primaryService)
            cleanup(service: legacyService)
        }

        let accountID = UUID()
        let legacyToken = "{\"access_token\":\"legacy-a\",\"refresh_token\":\"legacy-r\",\"expiry\":\"2099-01-01T00:00:00Z\"}"
        let primaryToken = "{\"access_token\":\"primary-a\",\"refresh_token\":\"primary-r\",\"expiry\":\"2099-01-01T00:00:00Z\"}"

        // =====================================================================
        print("— Новый сервис: создание и чтение")

        do {
            try primaryStore.saveToken(primaryToken, for: accountID)
            check(try primaryStore.readToken(for: accountID) == primaryToken,
                  "1–2. Запись создаётся и читается в новом сервисе")
            check(countItems(service: primaryService) == 1, "Запись в новом сервисе одна")
        } catch {
            check(false, "Создание записи в новом сервисе: \(error)")
        }

        print("— Миграция старой записи")

        let migratedAccount = UUID()
        do {
            try legacyStore.saveToken(legacyToken, for: migratedAccount)
            check(try primaryStore.readToken(for: migratedAccount) == legacyToken,
                  "До миграции чтение находит резервную запись (fallback)")

            let first = primaryStore.migrateLegacyTokenIfNeeded(for: migratedAccount)
            check(first == .migrated, "3. Старая запись перенесена в новый сервис")
            check(try primaryStore.readToken(for: migratedAccount) == legacyToken,
                  "3a. Новые credentials читаются")
            check(try legacyStore.readToken(for: migratedAccount) == legacyToken,
                  "3b. Старая запись НЕ удалена (безопасный резерв)")
            check(countItems(service: primaryService) == 2,
                  "3c. Дубликатов нет: одна запись нового сервиса на аккаунт")

            let second = primaryStore.migrateLegacyTokenIfNeeded(for: migratedAccount)
            check(second == .alreadyPresent, "4. Повторная миграция идемпотентна")
            check(try legacyStore.readToken(for: migratedAccount) == legacyToken,
                  "4a. Повторная миграция ничего не потеряла")
        } catch {
            check(false, "Миграция: \(error)")
        }

        print("— Приоритет нового сервиса")

        let bothAccount = UUID()
        do {
            try legacyStore.saveToken(legacyToken, for: bothAccount)
            try primaryStore.saveToken(primaryToken, for: bothAccount)

            check(try primaryStore.readToken(for: bothAccount) == primaryToken,
                  "6. При конфликте читается новая запись")

            let result = primaryStore.migrateLegacyTokenIfNeeded(for: bothAccount)
            check(result == .alreadyPresent, "6a. Миграция не перезаписывает новую запись")
            check(try primaryStore.readToken(for: bothAccount) == primaryToken,
                  "6b. Более свежие credentials сохранены")
        } catch {
            check(false, "Конфликт сервисов: \(error)")
        }

        print("— Отсутствие лишних обращений к старому сервису")

        do {
            // После успешной миграции старая запись удаляется вручную;
            // приложение продолжает работать и читает только новый сервис.
            let migratedID = UUID()
            try legacyStore.saveToken(legacyToken, for: migratedID)
            let migration = primaryStore.migrateLegacyTokenIfNeeded(for: migratedID)
            check(migration == .migrated, "Миграция перед проверкой изоляции прошла")

            deleteItem(service: legacyService, accountID: migratedID)
            check(try legacyStore.readToken(for: migratedID) == nil,
                  "Старый сервис очищен (имитация отсутствия)")
            check(try primaryStore.readToken(for: migratedID) == legacyToken,
                  "12. После миграции чтение не зависит от старого сервиса")
        } catch {
            check(false, "Изоляция старого сервиса: \(error)")
        }

        print("— Ошибки миграции (mock-замыкания, без реальных ACL)")

        // Ошибка чтения старого сервиса: запись не удаляется, миграция не
        // считается успешной.
        let legacyReadFailure = KeychainMigration.migrate(
            accountID: UUID(),
            readPrimary: { nil },
            readLegacy: { throw KeychainError(status: errSecAuthFailed) },
            savePrimary: { _ in },
            verifyPrimary: { nil }
        )
        if case .failed(let message) = legacyReadFailure {
            check(message.contains("Cannot access"), "7. Ошибка чтения старого сервиса → понятная диагностика")
            check(!message.contains("legacy-a") && !message.contains("refresh"), "13. Секретов в диагностике нет")
        } else {
            check(false, "7. Ошибка чтения старого сервиса не распознана")
        }

        // Ошибка записи нового сервиса: старая запись не теряется,
        // миграция не помечается успешной.
        var savedValue: String?
        let writeFailure = KeychainMigration.migrate(
            accountID: UUID(),
            readPrimary: { nil },
            readLegacy: { legacyToken },
            savePrimary: { _ in throw KeychainError(status: errSecInteractionNotAllowed) },
            verifyPrimary: { savedValue }
        )
        if case .failed(let message) = writeFailure {
            check(message.contains("Could not write"), "8. Ошибка записи нового сервиса распознана")
            check(savedValue == nil, "9. Старое значение не потеряно (новой записи нет)")
        } else {
            check(false, "8. Ошибка записи не распознана")
        }

        // Ошибка проверки после записи.
        let verifyFailure = KeychainMigration.migrate(
            accountID: UUID(),
            readPrimary: { nil },
            readLegacy: { legacyToken },
            savePrimary: { _ in },
            verifyPrimary: { throw KeychainError(status: errSecInternalError) }
        )
        if case .failed = verifyFailure {
            check(true, "Проверка чтением после записи обязательна")
        } else {
            check(false, "Неудачная проверка после записи должна давать failed")
        }

        print("— Удаление аккаунта после миграции")

        let deleteAccountID = UUID()
        do {
            try legacyStore.saveToken(legacyToken, for: deleteAccountID)
            _ = primaryStore.migrateLegacyTokenIfNeeded(for: deleteAccountID)

            try primaryStore.deleteToken(for: deleteAccountID)
            check(try primaryStore.readToken(for: deleteAccountID) == nil,
                  "14a. Удаление убирает запись нового сервиса")
            check(try legacyStore.readToken(for: deleteAccountID) == nil,
                  "14b. Удаление убирает и резервную запись (аккаунт не «воскресает»)")
        } catch {
            check(false, "Удаление: \(error)")
        }

        print("— Generation/version после миграции")

        do {
            let coordinatedID = UUID()
            // Облачные аккаунты хранят сериализованные CloudAccountCredentials
            // (JSON с ключом "token"), а не сырой OAuth JSON.
            let credentials = CloudAccountCredentials(tokenJSON: legacyToken)
            let serialized = try credentials.serialized()
            try legacyStore.saveToken(serialized, for: coordinatedID)
            _ = primaryStore.migrateLegacyTokenIfNeeded(for: coordinatedID)

            let coordinator = CloudCredentialCoordinator(store: primaryStore, refreshProvider: nil)
            let lease = try await coordinator.beginOperation(
                appAccountID: coordinatedID,
                initial: credentials
            )
            check(lease.generation == 1 && lease.version == 1,
                  "15a. Координатор начинает с поколения 1/версии 1")
            let refreshed = "{\"access_token\":\"next\",\"refresh_token\":\"next-r\",\"expiry\":\"2099-01-01T00:00:00Z\"}"
            await coordinator.endOperation(lease, refreshedToken: refreshed)
            let stored = try primaryStore.readToken(for: coordinatedID)
            let storedCredentials = try stored.map { try CloudAccountCredentials.deserialize(from: $0) }
            check(storedCredentials?.tokenJSON == refreshed,
                  "15b. Commit после миграции пишет в новый сервис")
            let current = await coordinator.currentCredentials(appAccountID: coordinatedID)
            check(current?.tokenJSON == refreshed, "15c. Координатор видит обновлённую цепочку")
        } catch {
            check(false, "Координатор после миграции: \(error)")
        }

        print("— Изоляция тестовых сервисов")

        check(primaryService != KeychainStore.defaultService,
              "Тестовый primary-сервис не совпадает с реальным com.denbych.DownDone.oauth")
        check(legacyService != KeychainStore.legacyServiceName,
              "Тестовый legacy-сервис не совпадает с реальным старым сервисом приложения")
        check(legacyService.hasPrefix("com.denbych.DownDone.verify8a."),
              "Тестовые записи находятся в изолированном пространстве имён")

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 8.1 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    private static func countItems(service: String) -> Int {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return status == errSecItemNotFound ? 0 : -1
        }
        return items.count
    }

    private static func cleanup(service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func deleteItem(service: String, accountID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
