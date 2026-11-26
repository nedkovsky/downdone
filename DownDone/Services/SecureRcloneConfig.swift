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
    /// OneDrive). После операции rclone мог обновить OAuth-токен —
    /// rclone записывает обновлённый токен в `--config` файл. Поэтому перед
    /// удалением временного каталога обновлённый токен передается в
    /// `tokenSynchronizer`, который сохраняет его в Keychain через
    /// CloudCredentialCoordinator (проверка поколения и принадлежности
    /// подключению). Это защищает refresh-токены Microsoft (ротируются
    /// при каждом обновлении) и Google от потери при следующем запуске.
    /// Синхронизация выполняется и при ошибке, и при отмене операции:
    /// refresh мог произойти до падения процесса.
    static func withRemoteConfig<T: Sendable>(
        _ config: RcloneRemoteConfig,
        tokenSynchronizer: (@Sendable (String) async -> Void)? = nil,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let sessionDirectory = try RcloneRuntimeSession.configDirectory()
        let configURL = sessionDirectory.appendingPathComponent("rclone.conf")
        let contents = try config.configContents()
        try SecureFiles.createPrivateFile(
            at: configURL,
            contents: Data(contents.utf8)
        )

        do {
            let result = try await operation(configURL)
            await synchronizeToken(
                config: config,
                configURL: configURL,
                synchronizer: tokenSynchronizer
            )
            try? FileManager.default.removeItem(at: sessionDirectory)
            return result
        } catch {
            // Токен мог быть обновлён до того, как операция упала:
            // сохраняем его и в этом случае, затем пробрасываем ошибку.
            await synchronizeToken(
                config: config,
                configURL: configURL,
                synchronizer: tokenSynchronizer
            )
            try? FileManager.default.removeItem(at: sessionDirectory)
            throw error
        }
    }

    private static func synchronizeToken(
        config: RcloneRemoteConfig,
        configURL: URL,
        synchronizer: (@Sendable (String) async -> Void)?
    ) async {
        guard let synchronizer,
              let contents = try? String(contentsOf: configURL, encoding: .utf8),
              let updatedToken = RcloneRemoteConfig.tokenJSON(
                fromConfigContents: contents,
                remoteName: config.remoteName
              ),
              updatedToken != config.tokenJSON else {
            return
        }
        await synchronizer(updatedToken)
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
