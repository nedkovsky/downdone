import Foundation

/// Классификация отказа preflight-refresh (этап 7A.3). Каждая причина
/// имеет понятное пользовательское сообщение; «повторить позже» —
/// временные сбои, «переподключить» — невосстановимая авторизация.
enum PreflightFailure: Sendable, Equatable {
    case network
    case timeout
    case rateLimit
    case invalidGrant
    case cooldownRetry

    var userMessage: String {
        switch self {
        case .network:
            L10n.t("Could not refresh authorization: no connection to the provider's server. Check your internet connection and try again.")
        case .timeout:
            L10n.t("Could not refresh authorization: the provider's server did not respond in time. Please try again.")
        case .rateLimit:
            L10n.t("Provider API rate limit exceeded. Please wait a moment and retry.")
        case .invalidGrant:
            L10n.t("Authorization is no longer valid (refresh token expired or revoked). Reconnect your account in Settings.")
        case .cooldownRetry:
            L10n.t("The previous authorization refresh failed. Try again in a minute; if the issue persists, reconnect your account.")
        }
    }
}

/// Результат preflight-refresh от провайдера (инжектируется AccountManager).
enum PreflightOutcome: Sendable {
    case refreshed(String)
    case unchanged
    case failed(PreflightFailure)
}

/// Ошибка выдачи credentials: fail-closed (этап 7A.3). Истёкший access-токен
/// не выдаётся операциям после неудачного или отклонённого обновления.
struct CloudCredentialUnavailableError: LocalizedError {
    let failure: PreflightFailure

    var errorDescription: String? {
        failure.userMessage
    }
}

/// Координатор OAuth-credentials облачных подключений
/// (этапы 7A.1 + 7A.2 + 7A.3).
///
/// Защита от гонок обновления OAuth-токенов одного аккаунта:
///
/// **Поколения (generation)** — инкрементируются при переподключении и
/// удалении: результаты старых OAuth-сессий не могут перезаписать новые
/// credentials и не восстанавливают секреты удалённого аккаунта.
///
/// **Версии (version) внутри поколения** — коммит принимается только при
/// совпадении поколения и версии снимка; операция со снимком V не
/// перезаписывает credentials V+1.
///
/// **Single-flight preflight refresh** — истёкший/истекающий access-токен
/// не выдаётся операциям: ровно один лёгкий rclone-процесс (`about`)
/// обновляет токен; операции ждут его результат. Действующий токен выдаётся
/// немедленно — параллельные операции не блокируются.
///
/// **Fail-closed (этап 7A.3)** — если preflight завершился ошибкой,
/// операции не получают истёкшие credentials: `beginOperation` возвращает
/// `CloudCredentialUnavailableError` (временная ошибка → повторить,
/// invalid_grant → переподключить аккаунт, cooldown → повторить позже).
/// Keychain при этом не изменяется. Отмена ждущей операции прерывается
/// `CancellationError` без лишних сообщений и не отменяет общий flight.
actor CloudCredentialCoordinator {
    struct Lease: Sendable {
        let appAccountID: UUID
        let generation: UInt64
        let version: UInt64
        let credentials: CloudAccountCredentials
    }

    /// Выполняет лёгкий rclone-процесс, который обновляет истёкший
    /// OAuth-токен при необходимости и возвращает классифицированный
    /// результат (обновлённый токен / без изменений / отказ с причиной).
    typealias RefreshProvider = @Sendable (UUID, CloudAccountCredentials) async -> PreflightOutcome

    private struct ConnectionState {
        var generation: UInt64 = 1
        var version: UInt64 = 1
        var credentials: CloudAccountCredentials
        var preflight: Task<Void, Never>?
        var lastPreflightFailure: PreflightFailure?
        var lastPreflightAttempt: Date?
    }

    private let store: any SecretStore
    private let refreshProvider: RefreshProvider?
    private var states: [UUID: ConnectionState] = [:]

    /// Запас до истечения access-токена, при котором уже требуется preflight.
    private static let tokenValidityMargin: TimeInterval = 90
    /// Пауза между preflight-попытками после отказа: fail-closed не
    /// превращается в разрешение использовать истёкший токен — просто
    /// просим повторить позже.
    private static let preflightCooldown: TimeInterval = 10

    init(store: any SecretStore, refreshProvider: RefreshProvider? = nil) {
        self.store = store
        self.refreshProvider = refreshProvider
    }

    // MARK: - Операции

    /// Начало операции, в которой rclone может обновить токен.
    ///
    /// Действующий токен выдаётся сразу. Истёкший/истекающий — только после
    /// успешного single-flight preflight refresh. Если preflight не удался
    /// (сеть/timeout/лимит/invalid_grant) или попытка отклонена cooldown,
    /// операция не запускается с истёкшим токеном: выбрасывается
    /// `CloudCredentialUnavailableError` (fail-closed). Отмена ждущей
    /// операции возвращается как `CancellationError`.
    ///
    /// Без refreshProvider координатор не может обновить токен и выдаёт
    /// снимок как есть (юнит-режим для тестов механики поколений/версий;
    /// в реальном приложении провайдер присутствует всегда).
    func beginOperation(appAccountID: UUID, initial: CloudAccountCredentials) async throws -> Lease {
        if states[appAccountID] == nil {
            states[appAccountID] = ConnectionState(credentials: initial)
        }

        if let state = states[appAccountID],
           !Self.accessTokenValid(state.credentials, margin: Self.tokenValidityMargin) {
            try await runPreflightIfNeeded(appAccountID)
        }

        guard let state = states[appAccountID] else {
            // Подключение удалено, пока шёл preflight: lease с нулевым
            // поколением — коммит будет отброшен (состояния нет).
            return Lease(
                appAccountID: appAccountID,
                generation: 0,
                version: 0,
                credentials: initial
            )
        }

        return Lease(
            appAccountID: appAccountID,
            generation: state.generation,
            version: state.version,
            credentials: state.credentials
        )
    }

    /// Commit обновлённого токена после операции (успех, ошибка или отмена).
    /// См. CloudCredentialUnavailableError/endOperation-семантику версий:
    /// коммит применяется только при совпадении поколения и версии и
    /// поднимает версию. Устаревший коммит не перезаписывает V+1.
    func endOperation(_ lease: Lease, refreshedToken: String?) async {
        guard let refreshedToken, !refreshedToken.isEmpty else { return }
        guard Self.containsAccessToken(refreshedToken) else { return }

        guard var state = states[lease.appAccountID],
              state.generation == lease.generation,
              state.version == lease.version else {
            return
        }
        guard refreshedToken != state.credentials.tokenJSON else { return }

        var updated = lease.credentials
        updated.tokenJSON = refreshedToken

        guard let serialized = try? updated.serialized() else { return }
        do {
            try store.saveToken(serialized, for: lease.appAccountID)
        } catch {
            // Отказ записи: сохранённые credentials остаются прежними.
            return
        }
        state.credentials = updated
        state.version += 1
        states[lease.appAccountID] = state
    }

    /// Текущий снимок credentials (для проверки подключения и UI).
    func currentCredentials(appAccountID: UUID) -> CloudAccountCredentials? {
        states[appAccountID]?.credentials
    }

    // MARK: - Single-flight preflight refresh (fail-closed)

    /// Одна попытка обновления на аккаунт; ждущие присоединяются к flight.
    /// После завершения решается судьба begin: commit → lease; отказ →
    /// throw; unchanged → lease (rclone сам решил, что токен жив).
    private func runPreflightIfNeeded(_ appAccountID: UUID) async throws {
        guard let refreshProvider else { return }
        guard let state = states[appAccountID] else { return }

        // Single-flight: ждём уже идущий preflight (в другом begin).
        if let preflight = state.preflight {
            await preflight.value
            try Task.checkCancellation()
            try evaluatePreflightOutcome(appAccountID: appAccountID)
            return
        }

        // Cooldown после недавней попытки: НЕ выдаём истёкший токен —
        // fail-closed с просьбой повторить позже. Cooldown не обходит
        // fail-closed: lease не выдаётся вовсе.
        if let lastAttempt = state.lastPreflightAttempt,
           Date().timeIntervalSince(lastAttempt) < Self.preflightCooldown {
            throw CloudCredentialUnavailableError(failure: .cooldownRetry)
        }

        states[appAccountID]?.lastPreflightAttempt = Date()
        states[appAccountID]?.lastPreflightFailure = nil

        let generation = state.generation
        let snapshot = state.credentials
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            let outcome = await refreshProvider(appAccountID, snapshot)
            await self.preflightFinished(
                appAccountID: appAccountID,
                generation: generation,
                outcome: outcome
            )
        }

        states[appAccountID]?.preflight = task
        await task.value
        if states[appAccountID]?.preflight != nil {
            states[appAccountID]?.preflight = nil
        }
        try Task.checkCancellation()
        try evaluatePreflightOutcome(appAccountID: appAccountID)
    }

    /// Обработывает результат preflight: обновляет credentials (с проверкой
    /// поколения) либо запоминает причину отказа для ждущих begin'ов.
    private func preflightFinished(
        appAccountID: UUID,
        generation: UInt64,
        outcome: PreflightOutcome
    ) async {
        defer {
            if states[appAccountID]?.preflight != nil {
                states[appAccountID]?.preflight = nil
            }
        }

        switch outcome {
        case .refreshed(let token):
            await applyPreflightRefresh(
                appAccountID: appAccountID,
                generation: generation,
                refreshedToken: token
            )

        case .unchanged:
            // rclone счёл токен действующим (окно обновления rclone меньше
            // нашего): credentials остаются как есть, отказ не запоминается.
            states[appAccountID]?.lastPreflightFailure = nil

        case .failed(let failure):
            // Fail-closed: запоминаем причину, но Keychain не трогаем.
            states[appAccountID]?.lastPreflightFailure = failure
        }
    }

    /// Итог preflight для ждущего begin: обновление credentials → lease;
    /// отказ → понятная ошибка; поколения разошлись (reconnect/delete) →
    /// lease по актуальному состоянию.
    private func evaluatePreflightOutcome(appAccountID: UUID) throws {
        guard let state = states[appAccountID] else {
            // Подключение удалено во время preflight.
            return
        }
        if !Self.accessTokenValid(state.credentials, margin: Self.tokenValidityMargin),
           let failure = state.lastPreflightFailure {
            throw CloudCredentialUnavailableError(failure: failure)
        }
    }

    private func applyPreflightRefresh(
        appAccountID: UUID,
        generation: UInt64,
        refreshedToken: String
    ) async {
        guard Self.containsAccessToken(refreshedToken) else { return }

        guard var state = states[appAccountID],
              state.generation == generation,
              refreshedToken != state.credentials.tokenJSON else {
            return
        }

        var updated = state.credentials
        updated.tokenJSON = refreshedToken

        guard let serialized = try? updated.serialized() else { return }
        do {
            try store.saveToken(serialized, for: appAccountID)
        } catch {
            // Отказ записи: предыдущая цепочка остаётся в Keychain;
            // ждущие получат fail-closed по запомненной причине.
            states[appAccountID]?.lastPreflightFailure = .network
            return
        }
        state.credentials = updated
        state.version += 1
        state.lastPreflightFailure = nil
        states[appAccountID] = state
    }

    // MARK: - Переподключение и удаление

    /// Переподключение: атомарная замена credentials с инкрементом
    /// поколения. Все невыполненные leases и идущий preflight
    /// аннулируются: старые операции не смогут перезаписать новые
    /// credentials, их коммиты будут отброшены по поколению.
    func reconnect(appAccountID: UUID, credentials: CloudAccountCredentials) throws {
        let existing = states[appAccountID]
        let nextGeneration = (existing?.generation ?? 0) + 1

        guard let serialized = try? credentials.serialized() else {
            throw AccountError.invalidToken
        }
        try store.saveToken(serialized, for: appAccountID)

        var newState = ConnectionState(credentials: credentials)
        newState.generation = nextGeneration
        states[appAccountID] = newState
    }

    /// Удаление подключения: секреты стираются из Keychain, состояние
    /// отбрасывается. Отложенные коммиты и завершающийся preflight не
    /// восстанавливают секреты удалённого аккаунта.
    func delete(appAccountID: UUID) throws {
        states.removeValue(forKey: appAccountID)
        try store.deleteToken(for: appAccountID)
    }

    // MARK: - Токены

    /// Есть ли в JSON-строке токена непустой access_token.
    static func containsAccessToken(_ tokenJSON: String) -> Bool {
        guard let data = tokenJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = object["access_token"] as? String else {
            return false
        }
        return !accessToken.isEmpty
    }

    /// Действителен ли access-токен ещё минимум `margin` секунд.
    /// rclone хранит expiry в RFC3339 (Go time.Time, дробные секунды,
    /// смещение зоны). Отсутствие expiry трактуется консервативно:
    /// требуется preflight.
    static func accessTokenValid(_ credentials: CloudAccountCredentials, margin: TimeInterval) -> Bool {
        guard let data = credentials.tokenJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let expiry = object["expiry"] as? String else {
            return false
        }
        guard let date = parseRFC3339(expiry) else { return false }
        return date.timeIntervalSinceNow > margin
    }

    static func parseRFC3339(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) {
            return date
        }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) {
            return date
        }
        return nil
    }
}
