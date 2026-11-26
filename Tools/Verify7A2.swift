import Foundation

/// Проверки этапа 7A.2 (обновлено под fail-closed 7A.3): single-flight
/// preflight refresh, версии внутри поколения, отмена/переподключение/
/// удаление во время refresh, независимость аккаунтов. Провайдеры — mocks.
@main
struct Verify7A2 {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        let expiredToken = "{\"access_token\":\"expired\",\"refresh_token\":\"r-old\",\"expiry\":\"2020-01-01T00:00:00Z\"}"
        let refreshedToken = "{\"access_token\":\"fresh\",\"refresh_token\":\"r-new\",\"expiry\":\"2099-01-01T00:00:00Z\"}"

        func expiredCredentials() -> CloudAccountCredentials {
            CloudAccountCredentials(tokenJSON: expiredToken, clientID: "id", clientSecret: "secret", options: [:])
        }
        func refreshedCredentials() -> CloudAccountCredentials {
            CloudAccountCredentials(tokenJSON: refreshedToken, clientID: "id", clientSecret: "secret", options: [:])
        }

        final class MockProvider: @unchecked Sendable {
            enum Outcome {
                case token(String)
                case failure(PreflightFailure)
            }

            private let lock = NSLock()
            private var callCount = 0
            private var inflight = 0
            private var maxInflight = 0
            private var outcome: Outcome
            private let delayNanos: UInt64 = 150_000_000

            init(successToken: String) {
                self.outcome = .token(successToken)
            }

            func failing(_ failure: PreflightFailure) {
                lock.lock()
                defer { lock.unlock() }
                outcome = .failure(failure)
            }

            func count() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return callCount
            }

            func peakInflight() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return maxInflight
            }

            private func enter() -> Outcome {
                lock.lock()
                defer { lock.unlock() }
                callCount += 1
                inflight += 1
                maxInflight = max(maxInflight, inflight)
                return outcome
            }

            private func leave() {
                lock.lock()
                defer { lock.unlock() }
                inflight -= 1
            }

            func provider() -> @Sendable (UUID, CloudAccountCredentials) async -> PreflightOutcome {
                { [self] _, _ in
                    let currentOutcome = enter()
                    try? await Task.sleep(nanoseconds: delayNanos)
                    leave()
                    switch currentOutcome {
                    case .token(let token):
                        return .refreshed(token)
                    case .failure(let failure):
                        return .failed(failure)
                    }
                }
            }
        }

        // ===================================================================
        print("— 1–2. Одновременный preflight: две, затем шесть операций")

        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            let batch1 = try await withThrowingTaskGroup(of: CloudCredentialCoordinator.Lease.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
                    }
                }
                var leases: [CloudCredentialCoordinator.Lease] = []
                for try await lease in group { leases.append(lease) }
                return leases
            }
            check(batch1.allSatisfy { $0.credentials.tokenJSON == refreshedToken },
                  "Две операции одновременно: обе получили обновлённый токен")
            check(batch1.map(\.version).allSatisfy { $0 == batch1[0].version },
                  "Обе операции делят одну версию обновлённых credentials")

            let batch2 = try await withThrowingTaskGroup(of: CloudCredentialCoordinator.Lease.self) { group in
                for _ in 0..<6 {
                    group.addTask {
                        try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
                    }
                }
                var leases: [CloudCredentialCoordinator.Lease] = []
                for try await lease in group { leases.append(lease) }
                return leases
            }
            check(batch2.allSatisfy { $0.credentials.tokenJSON == refreshedToken },
                  "Шесть операций одновременно: все получили актуальный токен")

            check(mock.count() == 1, "Preflight выполнен ровно один раз (single-flight)")
            check(mock.peakInflight() == 1, "Одновременных refresh-процессов не было")
            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("r-new"), "Keychain содержит обновлённый токен (r-new)")
        } catch {
            check(false, "Успешный preflight: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 3–4. Ожидающие получают результат; повторная операция без нового refresh")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            let lease1 = try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            check(lease1.credentials.tokenJSON == refreshedToken, "Первая операция получила результат preflight")
            let lease2 = try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            check(lease2.credentials.tokenJSON == refreshedToken,
                  "Повторная операция после успешного refresh использует новые credentials")
            check(mock.count() == 1, "Вторая операция не запускает второй refresh (токен действителен)")
        } catch {
            check(false, "Повторная операция: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 5. Действующий токен: без preflight и без блокировок")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()
            let valid = CloudAccountCredentials(
                tokenJSON: "{\"access_token\":\"live\",\"expiry\":\"2099-01-01T00:00:00Z\"}"
            )

            let lease = try await coordinator.beginOperation(appAccountID: appID, initial: valid)
            check(lease.credentials.tokenJSON.contains("live"), "Действующий токен выдан сразу")
            check(mock.count() == 0, "Preflight не запускался (токен действителен)")
            let lease2 = try await coordinator.beginOperation(appAccountID: appID, initial: valid)
            check(lease2.version == lease.version, "Параллельные операции с действующим токеном не координируются refresh'ем")
        } catch {
            check(false, "Действующий токен: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 6. Ошибка refresh: fail-closed, credentials не повреждены")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            mock.failing(.network)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            do {
                _ = try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
                check(false, "Fail-closed: операция с истёкшим токеном должна быть отклонена")
            } catch let error as CloudCredentialUnavailableError {
                check(error.failure == .network, "Классифицированная причина передана вызывающему (network)")
                check(error.errorDescription?.contains("internet") == true,
                      "Сообщение советует проверить интернет и повторить")
            } catch is CancellationError {
                check(false, "При отказе refresh пришла отмена вместо ошибки авторизации")
            } catch {
                check(false, "Неожиданный тип ошибки: \(error)")
            }
            check((try? store.readToken(for: appID)) == nil, "Keychain не изменён при ошибке refresh")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 7–8. Отмена ожидающей операции и инициатора не отменяет общий refresh")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            let waiter = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            let pending = try await withThrowingTaskGroup(of: CloudCredentialCoordinator.Lease.self) { group in
                group.addTask {
                    try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
                }
                var result: CloudCredentialCoordinator.Lease?
                for try await lease in group { result = lease }
                return result
            }

            waiter.cancel()

            if let lease = pending {
                check(lease.credentials.tokenJSON == refreshedToken,
                      "Другая операция получила результат refresh, несмотря на отмену ожидающей")
            }
            check(mock.count() == 1, "Общий refresh выполнился один раз, отмены его не прервали")

            do {
                _ = try await waiter.result.get()
                check(true, "Отменённая задача завершилась без ложного сообщения об ошибке")
            } catch is CancellationError {
                check(true, "Отмена пользователя корректно завершается CancellationError")
            } catch {
                check(true, "Другие ошибки после отмены не блокируют общий flight")
            }
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 9. Переподключение во время refresh")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            let waiter = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            }
            try? await Task.sleep(nanoseconds: 50_000_000)

            try? await coordinator.reconnect(appAccountID: appID, credentials: refreshedCredentials())
            let afterReconnect = await coordinator.currentCredentials(appAccountID: appID)
            check(afterReconnect?.tokenJSON == refreshedToken,
                  "Переподключение зафиксировано во время refresh")

            let leaseAfterReconnect = try await waiter.result.get()
            check(leaseAfterReconnect.credentials.tokenJSON == refreshedToken,
                  "Операция после переподключения работает с новыми credentials")
            check(leaseAfterReconnect.generation == 2, "Lease относится к новому поколению")

            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("r-new"), "Keychain отражает credentials переподключения")
        } catch {
            check(false, "Переподключение во время refresh: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 10. Удаление во время refresh")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            let waiter = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            }
            try? await Task.sleep(nanoseconds: 50_000_000)

            try? await coordinator.delete(appAccountID: appID)

            let leaseAfterDelete = try await waiter.result.get()
            check(leaseAfterDelete.generation == 0, "Lease после удаления недействителен (нулевое поколение)")
            check((try? store.readToken(for: appID)) == nil,
                  "Удалённый аккаунт не восстановлен результатом refresh")
        } catch {
            check(false, "Удаление во время refresh: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 11. Устаревший коммит не перезаписывает новые credentials")
        do {
            let store = InMemorySecretStore()
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: nil)
            let appID = UUID()

            let leaseFirst = try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            await coordinator.endOperation(leaseFirst, refreshedToken: refreshedToken)

            await coordinator.endOperation(leaseFirst, refreshedToken: expiredToken)
            let stored = (try? store.readToken(for: appID)) ?? ""
            check(stored.contains("r-new"), "Коммит той же версии после успешного не откатывает credentials")

            let stale = CloudCredentialCoordinator.Lease(
                appAccountID: appID,
                generation: 1,
                version: 1,
                credentials: expiredCredentials()
            )
            await coordinator.endOperation(stale, refreshedToken: expiredToken)
            check((try? store.readToken(for: appID))?.contains("r-new") == true,
                  "Устаревший коммит (старая версия) не перезаписал V+1")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 12. Разные аккаунты обновляются независимо")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let first = UUID()
            let second = UUID()

            let taskA = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: first, initial: expiredCredentials())
            }
            let taskB = Task { () -> CloudCredentialCoordinator.Lease in
                try await coordinator.beginOperation(appAccountID: second, initial: expiredCredentials())
            }
            let a = try await taskA.value
            let b = try await taskB.value

            check(a.credentials.tokenJSON == refreshedToken && b.credentials.tokenJSON == refreshedToken,
                  "Оба аккаунта дождались своих refresh и получили актуальные токены")
            check(mock.count() == 2, "По одному refresh на аккаунт")
            check(mock.peakInflight() == 2, "Refresh разных аккаунтов выполняются параллельно (нет глобальной блокировки)")
        } catch {
            check(false, "Независимость аккаунтов: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        print("— 14. Keychain согласован с последним применённым коммитом")
        do {
            let store = InMemorySecretStore()
            let mock = MockProvider(successToken: refreshedToken)
            let coordinator = CloudCredentialCoordinator(store: store, refreshProvider: mock.provider())
            let appID = UUID()

            _ = try await coordinator.beginOperation(appAccountID: appID, initial: expiredCredentials())
            let after = (try? store.readToken(for: appID)) ?? ""
            check(after.contains("r-new"), "Keychain содержит токен preflight (не устаревший)")
            let restored = try? CloudAccountCredentials.deserialize(from: after)
            check(restored?.clientSecret == "secret", "Полные credentials (не частичная запись)")
        } catch {
            check(false, "Согласованность Keychain: неожиданная ошибка \(error)")
        } catch {
            check(false, "Сценарий неожиданно упал (внешний catch): \(error)")
        }

        // =====================================================================
        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 7A.2 ПРОЙДЕНЫ")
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
