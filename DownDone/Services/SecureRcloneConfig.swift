import Foundation

enum SecureRcloneConfigError: LocalizedError {
    case invalidRemoteName
    case invalidToken
    case cannotCreateConfig

    var errorDescription: String? {
        switch self {
        case .invalidRemoteName:
            L10n.t("Invalid remote name for temporary rclone configuration.")
        case .invalidToken:
            L10n.t("OAuth token is empty or has an invalid format.")
        case .cannotCreateConfig:
            L10n.t("Could not create a secure temporary rclone configuration.")
        }
    }
}

/// Создаёт временный rclone.conf в приватном каталоге 0700 с файлом 0600
/// и удаляет его сразу после завершения команды.
enum SecureRcloneConfig {
    static func withConfig<T: Sendable>(
        remoteName: String,
        userToken: String,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let sessionDirectory = try RcloneRuntimeSession.configDirectory()

        let configURL = sessionDirectory.appendingPathComponent("rclone.conf")
        let contents = try configContents(remoteName: remoteName, userToken: userToken)
        try SecureFiles.createPrivateFile(at: configURL, contents: Data(contents.utf8))

        defer {
            try? FileManager.default.removeItem(at: sessionDirectory)
        }

        return try await operation(configURL)
    }

    static func configContents(remoteName: String, userToken: String) throws -> String {
        let remote = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty,
              !remote.contains("["),
              !remote.contains("]"),
              !remote.contains(":"),
              !remote.contains("\n"),
              !remote.contains("\r") else {
            throw SecureRcloneConfigError.invalidRemoteName
        }

        let tokenJSON = try normalizedTokenJSON(userToken)
        return """
        [\(remote)]
        type = yandex
        token = \(tokenJSON)

        """
    }

    /// Временный rclone.conf для облачного провайдера (Google Drive, Dropbox,
    /// OneDrive). Во время длительной операции и после её завершения rclone
    /// может обновить OAuth-токен в `--config` файле. При заданном
    /// `tokenSyncInterval` фоновый watcher периодически читает конфиг и
    /// передаёт новый валидный токен в `tokenSynchronizer` (in-flight
    /// checkpointing, B-2); перед удалением каталога выполняется финальная
    /// синхронизация (включая ветку ошибки и отмены).
    static func withRemoteConfig<T: Sendable>(
        _ config: RcloneRemoteConfig,
        tokenSynchronizer: (@Sendable (String) async -> Void)? = nil,
        tokenSyncInterval: TimeInterval? = 15,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let sessionDirectory = try RcloneRuntimeSession.configDirectory()
        let configURL = sessionDirectory.appendingPathComponent("rclone.conf")
        let contents = try config.configContents()
        try SecureFiles.createPrivateFile(
            at: configURL,
            contents: Data(contents.utf8)
        )

        let lastSynced = SyncedTokenBox(config.tokenJSON)
        let watcherTask: Task<Void, Never>?
        if let synchronizer = tokenSynchronizer,
           let interval = tokenSyncInterval,
           interval > 0 {
            let sleepNanos = UInt64(max(0.01, interval) * 1_000_000_000)
            let remoteName = config.remoteName
            watcherTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: sleepNanos)
                    guard !Task.isCancelled else { break }
                    guard let updatedToken = Self.readUpdatedValidToken(
                        from: configURL,
                        remoteName: remoteName,
                        lastSyncedToken: lastSynced.get()
                    ) else {
                        continue
                    }
                    await synchronizer(updatedToken)
                    lastSynced.set(updatedToken)
                }
            }
        } else {
            watcherTask = nil
        }

        do {
            let result = try await operation(configURL)
            watcherTask?.cancel()
            await watcherTask?.value
            await synchronizeToken(
                config: config,
                configURL: configURL,
                lastSynced: lastSynced,
                synchronizer: tokenSynchronizer
            )
            try? FileManager.default.removeItem(at: sessionDirectory)
            return result
        } catch {
            // Токен мог быть обновлён до того, как операция упала или была отменена:
            // дожидаемся остановки watcher'а, синхронизируем, затем пробрасываем ошибку.
            watcherTask?.cancel()
            await watcherTask?.value
            await synchronizeToken(
                config: config,
                configURL: configURL,
                lastSynced: lastSynced,
                synchronizer: tokenSynchronizer
            )
            try? FileManager.default.removeItem(at: sessionDirectory)
            throw error
        }
    }

    private static func readUpdatedValidToken(
        from configURL: URL,
        remoteName: String,
        lastSyncedToken: String
    ) -> String? {
        guard let contents = try? String(contentsOf: configURL, encoding: .utf8),
              let updatedToken = RcloneRemoteConfig.tokenJSON(
                fromConfigContents: contents,
                remoteName: remoteName
              ),
              updatedToken != lastSyncedToken,
              CloudCredentialCoordinator.containsAccessToken(updatedToken) else {
            return nil
        }
        return updatedToken
    }

    private static func synchronizeToken(
        config: RcloneRemoteConfig,
        configURL: URL,
        lastSynced: SyncedTokenBox,
        synchronizer: (@Sendable (String) async -> Void)?
    ) async {
        guard let synchronizer,
              let updatedToken = readUpdatedValidToken(
                from: configURL,
                remoteName: config.remoteName,
                lastSyncedToken: lastSynced.get()
              ) else {
            return
        }
        await synchronizer(updatedToken)
        lastSynced.set(updatedToken)
    }

    static func normalizedTokenJSON(_ userToken: String) throws -> String {
        var token = userToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw SecureRcloneConfigError.invalidToken
        }

        if token.lowercased().hasPrefix("bearer ") {
            token = String(token.dropFirst("bearer ".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !token.isEmpty else {
            throw SecureRcloneConfigError.invalidToken
        }

        var object: [String: Any]
        if token.hasPrefix("{"),
           let data = token.data(using: .utf8),
           let rawObject = try? JSONSerialization.jsonObject(with: data),
           let parsed = rawObject as? [String: Any] {
            guard let accessToken = parsed["access_token"] as? String, !accessToken.isEmpty else {
                throw SecureRcloneConfigError.invalidToken
            }
            object = parsed
            if object["token_type"] == nil {
                object["token_type"] = "OAuth"
            }
        } else {
            // rclone yandex требует непустой refresh_token, даже если используется
            // готовый access token. Placeholder не является секретом и не даёт доступа;
            // автопродление для такого токена не выполняется.
            object = [
                "access_token": token,
                "token_type": "OAuth",
                "refresh_token": "unavailable"
            ]
        }

        if let refreshToken = object["refresh_token"] as? String, refreshToken.isEmpty {
            object["refresh_token"] = "unavailable"
        } else if object["refresh_token"] == nil {
            object["refresh_token"] = "unavailable"
        }

        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            throw SecureRcloneConfigError.invalidToken
        }
        return json
    }

    static func cleanupStaleConfigs() {
        RcloneRuntimeSession.prepare()
    }
}

private final class SyncedTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: String

    init(_ initial: String) {
        self.token = initial
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    func set(_ newToken: String) {
        lock.lock()
        defer { lock.unlock() }
        token = newToken
    }
}
