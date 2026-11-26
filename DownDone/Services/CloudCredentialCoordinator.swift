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

/// Состояние активного exponential backoff после неудачной preflight-попытки
/// обновления OAuth-токена. Используется для fail-closed задержки и индикации в UI.
struct CloudPreflightBackoffState: Sendable, Equatable {
    let appAccountID: UUID
    let lastFailure: PreflightFailure
    let consecutiveFailures: Int
    let nextRetryAt: Date
    let backoffDuration: TimeInterval

    func remainingSeconds(at now: Date = Date()) -> Int {
        max(0, Int(ceil(nextRetryAt.timeIntervalSince(now))))
    }

    func isActive(at now: Date = Date()) -> Bool {
        nextRetryAt > now
    }
}

/// Ошибка выдачи credentials: fail-closed (этап 7A.3 + B-3). Истёкший access-токен
/// не выдаётся операциям после неудачного или отклонённого обновления.
struct CloudCredentialUnavailableError: LocalizedError, Equatable {
    let failure: PreflightFailure
    let retryAfter: TimeInterval?
    let nextRetryAt: Date?
    let consecutiveFailures: Int
    let underlyingFailure: PreflightFailure?

    init(
        failure: PreflightFailure,
        retryAfter: TimeInterval? = nil,
        nextRetryAt: Date? = nil,
        consecutiveFailures: Int = 0,
        underlyingFailure: PreflightFailure? = nil
    ) {
        self.failure = failure
        self.retryAfter = retryAfter
        self.nextRetryAt = nextRetryAt
        self.consecutiveFailures = consecutiveFailures
        self.underlyingFailure = underlyingFailure
    }

    var errorDescription: String? {
        if failure == .cooldownRetry, let retryAfter, retryAfter > 0 {
            let formatted = Self.formattedRetryInterval(retryAfter)
            return L10n.f(
                "The previous authorization refresh failed. Try again in %@; if the issue persists, reconnect your account.",
                formatted
            )
        }
        return failure.userMessage
    }

    static func formattedRetryInterval(_ interval: TimeInterval) -> String {
        let totalSeconds = max(1, Int(ceil(interval)))
        if totalSeconds < 60 {
            return L10n.f("%lld s", totalSeconds)
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if seconds == 0 {
            return L10n.f("%lld min", minutes)
        }
        return L10n.f("%lld min %lld s", minutes, seconds)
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
        var consecutivePreflightFailures: Int = 0
        var nextPreflightRetryAt: Date?
        var lastBackoffDuration: TimeInterval = 0
    }

    private let store: any SecretStore
    private let refreshProvider: RefreshProvider?
    private let backoffBaseDelay: TimeInterval
    private let backoffMaxDelay: TimeInterval
    private let now: @Sendable () -> Date
    private let onBackoffStateChanged: (@Sendable (UUID, CloudPreflightBackoffState?) -> Void)?
    private var states: [UUID: ConnectionState] = [:]

    /// Запас до истечения access-токена, при котором уже требуется preflight.
    private static let tokenValidityMargin: TimeInterval = 90

    init(
        store: any SecretStore,
        refreshProvider: RefreshProvider? = nil,
        backoffBaseDelay: TimeInterval = 10,
        backoffMaxDelay: TimeInterval = 300,
        now: @escaping @Sendable () -> Date = Date.init,
        onBackoffStateChanged: (@Sendable (UUID, CloudPreflightBackoffState?) -> Void)? = nil
    ) {
        self.store = store
        self.refreshProvider = refreshProvider
        let normalizedBase = max(0, backoffBaseDelay)
        self.backoffBaseDelay = normalizedBase
        self.backoffMaxDelay = max(normalizedBase, backoffMaxDelay)
        self.now = now
        self.onBackoffStateChanged = onBackoffStateChanged
    }

    // MARK: - Операции

    /// Начало операции, в которой rclone может обновить токен.
    ///
    /// Действующий токен выдаётся сразу. Истёкший/истекающий — только после
    /// успешного single-flight preflight refresh. Если передан
    /// `forceRefreshIfVersion` и текущая версия credentials совпадает с ним,
    /// запускается принудительный single-flight preflight (например, после
    /// 401/auth-ошибки); если версия уже продвинулась другим обновлением или
    /// checkpoint'ом, сразу выдаётся свежий lease.
    ///
    /// Если preflight не удался (сеть/timeout/лимит/invalid_grant) или попытка
    /// отклонена backoff-окном, операция не запускается с устаревшим токеном:
    /// выбрасывается `CloudCredentialUnavailableError` (fail-closed). Отмена
    /// ждущей операции возвращается как `CancellationError`.
    ///
    /// Без refreshProvider координатор не может обновить токен и выдаёт
    /// снимок как есть (юнит-режим для тестов механики поколений/версий;
    /// в реальном приложении провайдер присутствует всегда).
    func beginOperation(
        appAccountID: UUID,
        initial: CloudAccountCredentials,
        forceRefreshIfVersion: UInt64? = nil
    ) async throws -> Lease {
        if states[appAccountID] == nil {
            states[appAccountID] = ConnectionState(credentials: initial)
        }

        if let state = states[appAccountID] {
            let tokenValid = Self.accessTokenValid(
                state.credentials,
                margin: Self.tokenValidityMargin,
                now: now()
            )
            let forcedForVersion: Bool
            if let failedVersion = forceRefreshIfVersion {
                forcedForVersion = (state.version == failedVersion)
            } else {
                forcedForVersion = false
            }

            if !tokenValid || forcedForVersion {
                try await runPreflightIfNeeded(
                    appAccountID,
                    force: forcedForVersion,
                    startingGeneration: state.generation,
                    startingVersion: state.version
                )
            }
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

    /// Промежуточный (in-flight) или финальный commit обновлённого токена.
    /// Коммит применяется только при совпадении поколения и версии и
    /// поднимает версию, возвращая обновлённый Lease для последующих
    /// checkpoint'ов длительной операции. Устаревший коммит отбрасывается.
    @discardableResult
    func checkpointOperation(_ lease: Lease, refreshedToken: String) async -> Lease? {
        guard !refreshedToken.isEmpty else { return nil }
        guard Self.containsAccessToken(refreshedToken) else { return nil }

        guard var state = states[lease.appAccountID],
              state.generation == lease.generation,
              state.version == lease.version else {
            return nil
        }
        guard refreshedToken != state.credentials.tokenJSON else { return nil }

        var updated = lease.credentials
        updated.tokenJSON = refreshedToken

        guard let serialized = try? updated.serialized() else { return nil }
        do {
            try store.saveToken(serialized, for: lease.appAccountID)
        } catch {
            // Отказ записи: сохранённые credentials остаются прежними.
            return nil
        }
        state.credentials = updated
        state.version += 1
        state.lastPreflightFailure = nil
        state.consecutivePreflightFailures = 0
        state.nextPreflightRetryAt = nil
        state.lastBackoffDuration = 0
        states[lease.appAccountID] = state
        onBackoffStateChanged?(lease.appAccountID, nil)

        return Lease(
            appAccountID: lease.appAccountID,
            generation: state.generation,
            version: state.version,
            credentials: updated
        )
    }

    /// Commit обновлённого токена после операции (успех, ошибка или отмена).
    /// См. CloudCredentialUnavailableError/endOperation-семантику версий:
    /// коммит применяется только при совпадении поколения и версии и
    /// поднимает версию. Устаревший коммит не перезаписывает V+1.
    func endOperation(_ lease: Lease, refreshedToken: String?) async {
        guard let refreshedToken else { return }
        _ = await checkpointOperation(lease, refreshedToken: refreshedToken)
    }

    /// Текущий снимок credentials (для проверки подключения и UI).
    func currentCredentials(appAccountID: UUID) -> CloudAccountCredentials? {
        states[appAccountID]?.credentials
    }

    /// Активное состояние backoff для аккаунта (nil, если окно истекло или не активно).
    func backoffState(appAccountID: UUID) -> CloudPreflightBackoffState? {
        guard let state = states[appAccountID],
              let backoff = makeBackoffState(appAccountID: appAccountID, state: state),
              backoff.isActive(at: now()) else {
            return nil
        }
        return backoff
    }

    /// Все активные состояния backoff на текущий момент.
    func allBackoffStates() -> [UUID: CloudPreflightBackoffState] {
        let currentTime = now()
        var result: [UUID: CloudPreflightBackoffState] = [:]
        for (id, state) in states {
            if let backoff = makeBackoffState(appAccountID: id, state: state),
               backoff.isActive(at: currentTime) {
                result[id] = backoff
            }
        }
        return result
    }

    // MARK: - Single-flight preflight refresh (fail-closed)

    /// Одна попытка обновления на аккаунт; ждущие присоединяются к flight.
    /// После завершения решается судьба begin: commit → lease; отказ →
    /// throw; unchanged → lease (rclone сам решил, что токен жив).
    private func runPreflightIfNeeded(
        _ appAccountID: UUID,
        force: Bool,
        startingGeneration: UInt64,
        startingVersion: UInt64
    ) async throws {
        guard let refreshProvider else { return }
        guard let state = states[appAccountID] else { return }

        // Single-flight: ждём уже идущий preflight (в другом begin).
        if let preflight = state.preflight {
            await preflight.value
            try Task.checkCancellation()
            try evaluatePreflightOutcome(
                appAccountID: appAccountID,
                force: force,
                startingGeneration: startingGeneration,
                startingVersion: startingVersion
            )
            return
        }

        // Backoff после предыдущего отказа: НЕ выдаём устаревший токен —
        // fail-closed с оставшимся временем ожидания. Backoff не обходит
        // fail-closed: lease не выдаётся вовсе.
        if let nextRetryAt = state.nextPreflightRetryAt {
            let remaining = nextRetryAt.timeIntervalSince(now())
            if remaining > 0 {
                throw CloudCredentialUnavailableError(
                    failure: .cooldownRetry,
                    retryAfter: remaining,
                    nextRetryAt: nextRetryAt,
                    consecutiveFailures: state.consecutivePreflightFailures,
                    underlyingFailure: state.lastPreflightFailure
                )
            }
        }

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
        if states[appAccountID]?.generation == generation,
           states[appAccountID]?.preflight != nil {
            states[appAccountID]?.preflight = nil
        }
        try Task.checkCancellation()
        try evaluatePreflightOutcome(
            appAccountID: appAccountID,
            force: force,
            startingGeneration: startingGeneration,
            startingVersion: startingVersion
        )
    }

    /// Обрабатывает результат preflight: обновляет credentials (с проверкой
    /// поколения) либо запоминает причину отказа и обновляет exponential backoff.
    private func preflightFinished(
        appAccountID: UUID,
        generation: UInt64,
        outcome: PreflightOutcome
    ) async {
        defer {
            if states[appAccountID]?.generation == generation,
               states[appAccountID]?.preflight != nil {
                states[appAccountID]?.preflight = nil
            }
        }

        guard let current = states[appAccountID], current.generation == generation else {
            return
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
            // нашего): credentials остаются как есть, backoff сбрасывается.
            clearBackoffState(appAccountID: appAccountID)

        case .failed(let failure):
            // Fail-closed: запоминаем причину и наращиваем backoff, Keychain не трогаем.
            recordPreflightFailure(appAccountID: appAccountID, failure: failure)
        }
    }

    /// Итог preflight для ждущего begin: обновление credentials → lease;
    /// отказ → понятная ошибка; поколения разошлись (reconnect/delete) →
    /// lease по актуальному состоянию.
    private func evaluatePreflightOutcome(
        appAccountID: UUID,
        force: Bool,
        startingGeneration: UInt64,
        startingVersion: UInt64
    ) throws {
        guard let state = states[appAccountID] else {
            // Подключение удалено во время preflight.
            return
        }
        let versionAdvanced = state.generation != startingGeneration || state.version != startingVersion
        let tokenInvalid = !Self.accessTokenValid(
            state.credentials,
            margin: Self.tokenValidityMargin,
            now: now()
        )

        if let failure = state.lastPreflightFailure,
           tokenInvalid || (force && !versionAdvanced) {
            let remaining = state.nextPreflightRetryAt.map { max(0, $0.timeIntervalSince(now())) }
            throw CloudCredentialUnavailableError(
                failure: failure,
                retryAfter: remaining,
                nextRetryAt: state.nextPreflightRetryAt,
                consecutiveFailures: state.consecutivePreflightFailures,
                underlyingFailure: failure
            )
        }
    }

    private func applyPreflightRefresh(
        appAccountID: UUID,
        generation: UInt64,
        refreshedToken: String
    ) async {
        guard var state = states[appAccountID],
              state.generation == generation else {
            return
        }
        guard Self.containsAccessToken(refreshedToken) else {
            recordPreflightFailure(appAccountID: appAccountID, failure: .network)
            return
        }
        if refreshedToken == state.credentials.tokenJSON {
            clearBackoffState(appAccountID: appAccountID)
            return
        }

        var updated = state.credentials
        updated.tokenJSON = refreshedToken

        guard let serialized = try? updated.serialized() else {
            recordPreflightFailure(appAccountID: appAccountID, failure: .network)
            return
        }
        do {
            try store.saveToken(serialized, for: appAccountID)
        } catch {
            // Отказ записи: предыдущая цепочка остаётся в Keychain;
            // ждущие получат fail-closed по запомненной причине и backoff.
            recordPreflightFailure(appAccountID: appAccountID, failure: .network)
            return
        }
        state.credentials = updated
        state.version += 1
        state.lastPreflightFailure = nil
        state.consecutivePreflightFailures = 0
        state.nextPreflightRetryAt = nil
        state.lastBackoffDuration = 0
        states[appAccountID] = state
        onBackoffStateChanged?(appAccountID, nil)
    }

    private func recordPreflightFailure(appAccountID: UUID, failure: PreflightFailure) {
        guard var state = states[appAccountID] else { return }
        state.consecutivePreflightFailures += 1
        let exponent = Double(min(30, max(0, state.consecutivePreflightFailures - 1)))
        let delay = min(backoffMaxDelay, backoffBaseDelay * pow(2.0, exponent))
        state.lastBackoffDuration = delay
        state.nextPreflightRetryAt = now().addingTimeInterval(delay)
        state.lastPreflightFailure = failure
        states[appAccountID] = state
        onBackoffStateChanged?(appAccountID, makeBackoffState(appAccountID: appAccountID, state: state))
    }

    private func clearBackoffState(appAccountID: UUID) {
        guard var state = states[appAccountID] else { return }
        state.lastPreflightFailure = nil
        state.consecutivePreflightFailures = 0
        state.nextPreflightRetryAt = nil
        state.lastBackoffDuration = 0
        states[appAccountID] = state
        onBackoffStateChanged?(appAccountID, nil)
    }

    private func makeBackoffState(
        appAccountID: UUID,
        state: ConnectionState
    ) -> CloudPreflightBackoffState? {
        guard let nextRetryAt = state.nextPreflightRetryAt,
              let failure = state.lastPreflightFailure,
              state.consecutivePreflightFailures > 0 else {
            return nil
        }
        return CloudPreflightBackoffState(
            appAccountID: appAccountID,
            lastFailure: failure,
            consecutiveFailures: state.consecutivePreflightFailures,
            nextRetryAt: nextRetryAt,
            backoffDuration: state.lastBackoffDuration
        )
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
        onBackoffStateChanged?(appAccountID, nil)
    }

    /// Удаление подключения: секреты стираются из Keychain, состояние
    /// отбрасывается. Отложенные коммиты и завершающийся preflight не
    /// восстанавливают секреты удалённого аккаунта.
    func delete(appAccountID: UUID) throws {
        states.removeValue(forKey: appAccountID)
        onBackoffStateChanged?(appAccountID, nil)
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
    static func accessTokenValid(
        _ credentials: CloudAccountCredentials,
        margin: TimeInterval,
        now: Date = Date()
    ) -> Bool {
        guard let data = credentials.tokenJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let expiry = object["expiry"] as? String else {
            return false
        }
        guard let date = parseRFC3339(expiry) else { return false }
        return date.timeIntervalSince(now) > margin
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
