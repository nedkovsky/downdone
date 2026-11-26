import Foundation
import Security

/// Требования протокола дублируют платформенную абстракцию `SecretStore`:
/// macOS-реализация — KeychainStore, для будущей Windows-версии допускается
/// Credential Manager / DPAPI без изменения AccountManager.
protocol CredentialStoring: SecretStore {}

/// Результат одноразовой миграции старых Keychain-записей (этап 8.1).
enum KeychainMigrationResult: Equatable, Sendable {
    /// Запись нового сервиса уже существует — старые не трогаем.
    case alreadyPresent
    /// Записи старого сервиса нет.
    case noLegacyRecord
    /// Запись перенесена и проверена чтением.
    case migrated
    /// Перенос не выполнен; старая запись сохранена.
    case failed(String)
}

/// Одноразовый флаг миграции: после успешного прохода повторные запуски
/// не читают legacy-сервис и не инициируют лишние запросы Keychain.
struct KeychainMigrationGate {
    static let completedKey = "DownDone.keychainMigration.v1.completed"

    let defaults: UserDefaults

    func shouldAttempt() -> Bool {
        !defaults.bool(forKey: Self.completedKey)
    }

    func markCompleted() {
        defaults.set(true, forKey: Self.completedKey)
    }
}

/// Переносит конкретную запись из старого сервиса в новый.
/// Выделено из KeychainStore, чтобы тестировать ошибочные сценарии
/// (чтение старого/запись нового) без реальных ACL и без потери данных.
enum KeychainMigration {
    static func migrate(
        accountID: UUID,
        readPrimary: () throws -> String?,
        readLegacy: () throws -> String?,
        savePrimary: (String) throws -> Void,
        verifyPrimary: () throws -> String?
    ) -> KeychainMigrationResult {
        // 1. Новый сервис — приоритет. Старую запись даже не читаем.
        let primary: String?
        do {
            primary = try readPrimary()
        } catch {
            // Не удалось проверить новый сервис: не рискуем и не мигрируем.
            return .failed(L10n.f("Could not check the new Keychain: %@", error.localizedDescription))
        }
        if let primary, !primary.isEmpty {
            return .alreadyPresent
        }

        // 2. Читаем старую запись. Ошибка чтения — НЕ удаляем и не переносим.
        let legacy: String?
        do {
            legacy = try readLegacy()
        } catch {
            return .failed(L10n.f("Cannot access the old Keychain entry: %@", error.localizedDescription))
        }
        guard let legacy, !legacy.isEmpty else {
            return .noLegacyRecord
        }

        // 3. Записываем в новый сервис; ошибка записи не теряет старую запись.
        do {
            try savePrimary(legacy)
        } catch {
            return .failed(L10n.f("Could not write to the new Keychain: %@", error.localizedDescription))
        }

        // 4. Проверяем запись и чтение.
        do {
            guard let verified = try verifyPrimary(), verified == legacy else {
                return .failed(L10n.t("New Keychain entry could not be verified on read."))
            }
        } catch {
            return .failed(L10n.f("Could not read the new entry: %@", error.localizedDescription))
        }

        // 5. Старую запись НЕ удаляем (безопасный резерв).
        return .migrated
    }
}

/// One-time migration of compatible credential entries to the primary service.
protocol CredentialMigrating: Sendable {
    func migrateLegacyTokenIfNeeded(for accountID: UUID) -> KeychainMigrationResult
}

extension KeychainStore: CredentialMigrating {}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return L10n.f("Keychain: %@ (code %lld).", message, Int(status))
        }
        return L10n.f("Keychain error (code %lld).", Int(status))
    }
}

/// Токены аккаунтов приложения хранятся только в macOS Keychain.
/// В коде нет токенов, а содержимое Keychain никогда не выводится в интерфейс.
///
/// Credentials from a compatible service are read as a fallback and migrated
/// once at startup; original entries remain available for recovery.
struct KeychainStore: CredentialStoring {
    static let defaultService = "com.denbych.DownDone.oauth"
    // Compatibility identifier for existing credentials; keep this value unchanged.
    static let legacyServiceName = "com.denbych.YandexDownloader.oauth"

    let service: String
    let legacyService: String?

    init(service: String = KeychainStore.defaultService, legacyService: String? = nil) {
        self.service = service
        // Legacy-сервис по умолчанию подключается только для основного
        // сервиса приложения; тестовые изолированные сервисы его не видят.
        if let legacyService {
            self.legacyService = legacyService
        } else if service == KeychainStore.defaultService {
            self.legacyService = KeychainStore.legacyServiceName
        } else {
            self.legacyService = nil
        }
    }

    private func baseQuery(accountID: UUID, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }

    func saveToken(_ token: String, for accountID: UUID) throws {
        try saveToken(token, for: accountID, service: service)
    }

    private func saveToken(_ token: String, for accountID: UUID, service: String) throws {
        guard let data = token.data(using: .utf8) else {
            throw KeychainError(status: errSecParam)
        }

        var addQuery = baseQuery(accountID: accountID, service: service)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return }
        guard addStatus == errSecDuplicateItem else {
            // Ошибка доступа/Keychain не означает отсутствие записи:
            // ничего не создаём и не удаляем.
            throw KeychainError(status: addStatus)
        }

        // Штатное обновление существующей записи: только данные.
        // kSecAttrAccessible при обновлении не передаём — ACL и параметры
        // шифрования существующей записи не пересоздаются.
        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(
            baseQuery(accountID: accountID, service: service) as CFDictionary,
            updateAttributes as CFDictionary
        )
        if updateStatus == errSecSuccess { return }

        if updateStatus == errSecItemNotFound {
            // Запись исчезла между Add и Update (например, параллельное
            // удаление). Создаём один раз; при новой гонке — ещё один Update.
            let retryStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if retryStatus == errSecSuccess { return }
            guard retryStatus == errSecDuplicateItem else {
                throw KeychainError(status: retryStatus)
            }
            let finalStatus = SecItemUpdate(
                baseQuery(accountID: accountID, service: service) as CFDictionary,
                updateAttributes as CFDictionary
            )
            guard finalStatus == errSecSuccess else {
                throw KeychainError(status: finalStatus)
            }
            return
        }

        throw KeychainError(status: updateStatus)
    }

    func readToken(for accountID: UUID) throws -> String? {
        if let token = try readToken(for: accountID, service: service) {
            return token
        }
        // Ленивый резерв: старая запись читается, только если новой нет.
        // В обычном состоянии (после миграции) старый сервис не читается.
        guard let legacyService else { return nil }
        return try readToken(for: accountID, service: legacyService)
    }

    private func readToken(for accountID: UUID, service: String) throws -> String? {
        var query = baseQuery(accountID: accountID, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
        guard let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else {
            throw KeychainError(status: errSecDataNotAvailable)
        }
        return token
    }

    func deleteToken(for accountID: UUID) throws {
        let status = SecItemDelete(baseQuery(accountID: accountID, service: service) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError(status: status)
        }
        // После осознанного удаления подключения убираем и резервную запись,
        // чтобы она не «воскресила» аккаунт при ленивом чтении.
        if let legacyService {
            _ = SecItemDelete(baseQuery(accountID: accountID, service: legacyService) as CFDictionary)
        }
    }

    // MARK: - Миграция (этап 8.1)

    func migrateLegacyTokenIfNeeded(for accountID: UUID) -> KeychainMigrationResult {
        guard let legacyService else { return .noLegacyRecord }

        let primaryService = service
        let readPrimary: () throws -> String? = {
            try readToken(for: accountID, service: primaryService)
        }
        let readLegacyRecord: () throws -> String? = {
            try readToken(for: accountID, service: legacyService)
        }
        let savePrimary: (String) throws -> Void = { token in
            try saveToken(token, for: accountID, service: primaryService)
        }
        let verifyPrimary: () throws -> String? = {
            try readToken(for: accountID, service: primaryService)
        }

        return KeychainMigration.migrate(
            accountID: accountID,
            readPrimary: readPrimary,
            readLegacy: readLegacyRecord,
            savePrimary: savePrimary,
            verifyPrimary: verifyPrimary
        )
    }
}
