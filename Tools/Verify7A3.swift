import Foundation

/// Проверки этапа 7A.3: fail-closed OAuth — истёкший токен не выдаётся
/// операциям после неудачного preflight; классификация ошибок refresh,
/// cooldown, отмена, длительные операции и версии коммитов.
@main
struct Verify7A3 {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let expiredToken = "{\"access_token\":\"expired\",\"refresh_token\":\"r-old\",\"expiry\":\"2020-01-01T00:00:00Z\"}"
        let refreshedToken = "{\"access_token\":\"fresh\",\"refresh_token\":\"r-new\",\"expiry\":\"2099-01-01T00:00:00Z\"}"
        let chainB = "{\"access_token\":\"b\",\"refresh_token\":\"rt-b\",\"expiry\":\"2099-01-01T00:00:00Z\"}"
        let chainC = "{\"access_token\":\"c\",\"refresh_token\":\"rt-c\",\"expiry\":\"2099-01-01T00:00:00Z\"}"

        func credentials(_ token: String) -> CloudAccountCredentials {
            CloudAccountCredentials(tokenJSON: token, clientID: "id", clientSecret: "secret", options: [:])
        }

        /// Провайдер-мок: считает вызовы, ждёт, возвращает фиксированный исход.
        func make(
            outcome: PreflightOutcome,
            delayNanos: UInt64 = 120_000_000,
            calls: InMemoryCounter? = nil
        ) -> @Sendable (UUID, CloudAccountCredentials) async -> PreflightOutcome {
            { _, _ in
                calls?.bump()
                try? await Task.sleep(nanoseconds: delayNanos)
                return outcome
            }
        }

        final class InMemoryCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0

            func bump() {
                lock.lock()
                defer { lock.unlock() }
                value += 1
            }

            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        // =====================================================================
        print("— 1. Истёкший токен + успешный preflight")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: make(outcome: .refreshed(refreshedToken)))
            let appID = UUID()
            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(lease.credentials.tokenJSON == refreshedToken, "Успешный preflight: выдан обновлённый токен")
            check((try? store.readToken(for: appID))?.contains("r-new") == true, "Keychain обновлён")
        } catch {
            check(false, "Сценарий 1: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 2–5. Классификация отказов preflight (fail-closed)")
        let failureMatrix: [(PreflightOutcome, PreflightFailure, String)] = [
            (.failed(.network), .network, "сеть"),
            (.failed(.timeout), .timeout, "timeout"),
            (.failed(.invalidGrant), .invalidGrant, "invalid_grant"),
            (.failed(.rateLimit), .rateLimit, "лимит API")
        ]
        for (outcome, expected, name) in failureMatrix {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: make(outcome: outcome, delayNanos: 10_000_000, calls: counter)
            )
            let appID = UUID()
            do {
                _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
                check(false, "\(name): операция не должна запускаться с истёкшим токеном")
            } catch let error as CloudCredentialUnavailableError {
                check(error.failure == expected, "\(name): ошибка классифицирована как \(expected)")
                if expected == .invalidGrant {
                    check(error.errorDescription?.contains("Reconnect your account") == true,
                          "\(name): сообщение предлагает переподключить аккаунт")
                } else {
                    check(error.errorDescription?.lowercased().contains("try again") == true || error.errorDescription?.lowercased().contains("retry") == true,
                          "\(name): сообщение предлагает повторить попытку")
                }
            } catch is CancellationError {
                check(false, "\(name): пришла отмена вместо отказа авторизации")
            } catch {
                check(false, "\(name): неожиданный тип ошибки \(error)")
            }
            check(counter.count == 1, "\(name): ровно одна попытка preflight (без бесконечных повторов)")
            check((try? store.readToken(for: appID)) == nil, "\(name): Keychain не тронут отказом")
        }

        print("— 4а. Классификация текстов rclone (oauthutil 1.76.0)")
        check(
            AccountManager.classifyPreflightFailure(.commandFailed(message: "couldn't fetch token: invalid_grant: maybe token expired? - try refreshing with \"rclone config reconnect OD:\" (код 1)", exitCode: 1)) == .invalidGrant,
            "invalid_grant → переподключение"
        )
        check(
            AccountManager.classifyPreflightFailure(.commandFailed(message: "couldn't fetch token: 429 Too Many Requests: rate limit", exitCode: 1)) == .rateLimit,
            "429/rate limit → лимит API"
        )
        check(
            AccountManager.classifyPreflightFailure(.commandFailed(message: "couldn't fetch token: Post \"https://oauth2.googleapis.com/token\": context deadline exceeded (Client.Timeout exceeded while awaiting headers)", exitCode: 1)) == .timeout,
            "context deadline exceeded → timeout"
        )
        check(
            AccountManager.classifyPreflightFailure(.commandFailed(message: "couldn't fetch token: dial tcp: lookup oauth2.googleapis.com: no such host", exitCode: 1)) == .network,
            "сетевой диагноз Go → временная ошибка сети"
        )
        check(
            AccountManager.classifyPreflightFailure(RcloneError.timedOut(seconds: 30)) == .timeout,
            "Таймаут процесса rclone → timeout"
        )

        print("— 6. Шесть параллельных операций + ошибка preflight")
        do {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: make(outcome: .failed(.network), calls: counter)
            )
            let appID = UUID()
            var rejected = 0
            try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<6 {
                    group.addTask {
                        do {
                            _ = try await coordinator.beginOperation(
                                appAccountID: appID,
                                initial: credentials(expiredToken)
                            )
                            return false
                        } catch is CloudCredentialUnavailableError {
                            return true
                        }
                    }
                }
                for try await rejectedOperation in group where rejectedOperation {
                    rejected += 1
                }
            }
            check(rejected == 6, "Все шесть операций отклонены понятной ошибкой fail-closed")
            check(counter.count == 1, "Выполнен один общий preflight (single-flight)")
            check((try? store.readToken(for: appID)) == nil, "Keychain не повреждён общим отказом")
        } catch {
            check(false, "Сценарий 6: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 7. Повторная операция во время cooldown")
        do {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: make(outcome: .failed(.network), delayNanos: 10_000_000, calls: counter)
            )
            let appID = UUID()

            do {
                _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
                check(false, "Первая операция должна была быть отклонена")
            } catch let error as CloudCredentialUnavailableError {
                check(error.failure == .network, "Первый отказ классифицирован")
            }

            do {
                _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
                check(false, "Операция в cooldown должна быть отклонена")
            } catch let error as CloudCredentialUnavailableError {
                check(error.failure == .cooldownRetry, "Cooldown не обходит fail-closed: операция отклонена (retry later)")
                check(error.errorDescription?.lowercased().contains("try again") == true,
                      "Cooldown-сообщение просит повторить попытку позже")
            }
            check(counter.count == 1, "Второй preflight не запускался во время cooldown")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 8. Отмена ожидающей операции")
        do {
            let store = InMemorySecretStore()
            let counter = InMemoryCounter()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: make(outcome: .refreshed(refreshedToken), calls: counter)
            )
            let appID = UUID()

            let waiter = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
            waiter.cancel()

            do {
                _ = try await waiter.result.get()
                check(false, "Отменённая задача не должна успешно вернуть lease...")
            } catch is CancellationError {
                check(true, "Отмена пользователя → CancellationError без лишнего сообщения")
            } catch {
                check(false, "После отмены пришла неожиданная ошибка: \(error)")
            }

            // Общий refresh не отменён: следующая операция получает обновлённый токен.
            let next = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(next.credentials.tokenJSON == refreshedToken, "Flight завершился для других операций, несмотря на отмену")
            check(counter.count == 1, "Refresh не повторялся после отмены")
        } catch {
            check(false, "Сценарий 8: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 9. Переподключение во время preflight")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: make(outcome: .refreshed(refreshedToken))
            )
            let appID = UUID()

            let waiter = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
            try? await coordinator.reconnect(appAccountID: appID, credentials: credentials(chainB))

            let lease = try await waiter.result.get()
            check(lease.credentials.tokenJSON == chainB, "Операция работает с credentials переподключения")
            check(lease.generation == 2, "Lease нового поколения")
            check((try? store.readToken(for: appID))?.contains("rt-b") == true,
                  "Keychain: переподключение не перезаписано preflight-результатом")
        } catch {
            check(false, "Сценарий 9: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 10. Удаление аккаунта во время preflight")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(
                store: store,
                refreshProvider: make(outcome: .refreshed(refreshedToken))
            )
            let appID = UUID()

            let waiter = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
            try? await coordinator.delete(appAccountID: appID)

            let lease = try await waiter.result.get()
            check(lease.generation == 0, "Ждущая операция получила недействительный lease")
            check((try? store.readToken(for: appID)) == nil, "Секреты удалённого аккаунта не восстановлены")
        } catch {
            check(false, "Сценарий 10: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 11. Длительная операция, пережившая expiry")
        do {
            // Операция стартовала с действующим токеном (rclone тогда не
            // делает refresh). Токен протух; во время операции rclone
            // обновил его — коммит после завершения должен примениться
            // (версия не разошлась).
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: nil)
            let appID = UUID()
            let startValid = "{\"access_token\":\"v1\",\"refresh_token\":\"rt1\",\"expiry\":\"2099-01-01T00:00:00Z\"}"

            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(startValid))
            check(CloudCredentialCoordinator.accessTokenValid(lease.credentials, margin: 90),
                  "Операция стартовала с действующим access-токеном")

            // «Токен истёк во время операции»: rclone в глубине процесса
            // выполнил refresh и перезаписал конфиг.
            await coordinator.endOperation(lease, refreshedToken: chainB)
            check((try? store.readToken(for: appID))?.contains("rt-b") == true,
                  "Refresh внутри длительной операции закоммичен (версия поднята)")
            let current = await coordinator.currentCredentials(appAccountID: appID)
            check(current?.tokenJSON == chainB, "Следующая операция получит обновлённую цепь")
        } catch {
            check(false, "Сценарий 11: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 12. Конкурентный refresh двух длительных операций")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: nil)
            let appID = UUID()

            let lease1 = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            let lease2 = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            check(lease1.version == lease2.version && lease1.generation == lease2.generation,
                  "Обе операции стартовали с одной версией credentials")

            // Оба процесса rclone независимо обновили токен; коммиты
            // приходят в произвольном порядке.
            await coordinator.endOperation(lease2, refreshedToken: chainC)
            await coordinator.endOperation(lease1, refreshedToken: chainB)

            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("rt-c"), "Первый пришедший коммит применён (rt-c); второй отброшен")
            check(!stored.contains("rt-b"), "Устаревший второй коммит не перезаписал живую цепь")
        } catch {
            check(false, "Сценарий 12: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 13. Устаревший commit не перезаписывает актуальный токен")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: nil)
            let appID = UUID()

            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
            await coordinator.endOperation(lease, refreshedToken: chainB)

            // «Операция закончилась позднее»: её версия уже отстала.
            await coordinator.endOperation(lease, refreshedToken: expiredToken)
            check((try? store.readToken(for: appID))?.contains("rt-b") == true,
                  "Commit со старой версией отброшен: актуальный токен цел")

            // Коммит старого ПОКОЛЕНИЯ (после переподключения).
            try? await coordinator.reconnect(appAccountID: appID, credentials: credentials(chainC))
            await coordinator.endOperation(lease, refreshedToken: refreshedToken)
            check((try? store.readToken(for: appID))?.contains("rt-c") == true,
                  "Commit старого поколения не затёр credentials переподключения")
        } catch {
            check(false, "Сценарий 13: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 14. Разные аккаунты работают независимо")
        do {
            let store = InMemorySecretStore()
            let coordinatorA = CloudCredentialCoordinator(store: store, refreshProvider: make(outcome: .failed(.invalidGrant), delayNanos: 10_000_000))
            let coordinatorB = CloudCredentialCoordinator(store: store, refreshProvider: make(outcome: .refreshed(refreshedToken), delayNanos: 10_000_000))
            let a = UUID()
            let b = UUID()

            do {
                _ = try await coordinatorA.beginOperation(appAccountID: a, initial: credentials(expiredToken))
                check(false, "Аккаунт A: ждалась ошибка fail-closed")
            } catch let error as CloudCredentialUnavailableError {
                check(error.failure == .invalidGrant, "Аккаунт A: корректная классификация своего отказа")
            }

            let leaseB = try await coordinatorB.beginOperation(appAccountID: b, initial: credentials(expiredToken))
            check(leaseB.credentials.tokenJSON == refreshedToken,
                  "Аккаунт B работает независимо от отказа аккаунта A")
            check((try? store.readToken(for: b))?.contains("r-new") == true, "Keychain B обновлён")
        } catch {
            check(false, "Сценарий 14: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 15. Ошибка Keychain не приводит к повреждению credentials")
        do {
            let failing = FailingSaveStore(seed: (try? credentials(expiredToken).serialized()) ?? "")
            let coordinator = CloudCredentialCoordinator(
                store: failing,
                refreshProvider: make(outcome: .refreshed(refreshedToken), delayNanos: 10_000_000)
            )
            let appID = UUID()

            do {
                _ = try await coordinator.beginOperation(appAccountID: appID, initial: credentials(expiredToken))
                check(false, "Отказ записи должен приводить к fail-closed, а не к выдаче lease")
            } catch let error as CloudCredentialUnavailableError {
                check(error.errorDescription?.isEmpty == false,
                      "Понятная ошибка при отказе записи Keychain")
            }

            // Прежняя (seed) цепь не повреждена.
            let survived = (try? failing.readToken(for: appID)) ?? ""
            check(survived.contains("r-old"), "Действующие credentials пережили отказ записи")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        // =====================================================================
        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 7A.3 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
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

/// Keychain, запись в который всегда падает: прежняя цепь возвращается как seed.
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
